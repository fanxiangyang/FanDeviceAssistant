import Darwin
import Foundation

/// 整批导出的字节进度。正在枚举所选目录或缺少文件大小时，暂不计算百分比。
nonisolated struct ExportProgress: Sendable {
    let bytes: Int64
    let total: Int64?
    let bytesPerSecond: Double
}

/// 在设备工作线程内按需拉取文件，只在整批传输成功后向目标目录交付。
nonisolated enum FileExport {
    /// 在目标卷的私有临时目录内传输，断开设备或取消时连同尚未写完的内容一起清理。
    static func save(
        _ entries: [DeviceFile], to directory: URL,
        promisedURL: URL? = nil, progress: ((ExportProgress) -> Void)? = nil,
        list: (String) throws -> [DeviceFile],
        download: (DeviceFile, URL, (Int64) -> Void) throws -> Void
    ) throws -> [URL] {
        // 拖放目标由接收方指定，只能在给定目录内交付单个项目。
        if let promisedURL {
            guard entries.count == 1, promisedURL.isFileURL, directory.isFileURL,
                  promisedURL.deletingLastPathComponent().path == directory.path,
                  !["", ".", "..", "/"].contains(promisedURL.lastPathComponent),
                  !promisedURL.path.contains("\0") else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
        }
        guard !entries.isEmpty else { return [] }
        try Task.checkCancellation()
        let manager = FileManager.default
        let staging = directory.appending(component: ".FanDeviceAssistant-\(UUID())")
        try manager.createDirectory(at: staging, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }

        // 只遍历本批次选中的目录。保留目录清单供写入时复用，避免再次向设备请求。
        var directories: [String: [DeviceFile]] = [:]
        var total: Int64? = 0
        func prepare(_ item: DeviceFile) throws {
            try Task.checkCancellation()
            let path = item.path.hasPrefix("/") ? item.path.dropFirst() : item.path[...]
            let parts = path.components(separatedBy: "/")
            guard !path.contains("\0"), parts.last == item.name,
                  parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
                throw CocoaError(.fileReadInvalidFileName)
            }
            switch item.kind {
            case .file:
                // 目录大小不代表内容总量，无法确定整批大小时只显示已传输字节数。
                if let size = item.size, size >= 0, let sum = total, size <= Int64.max - sum {
                    total = sum + size
                } else {
                    total = nil
                }
            case .folder:
                let children = try list(item.path)
                directories[item.path] = children
                for child in children {
                    // 只允许当前目录的直接子项，避免设备返回父目录或无关路径。
                    guard child.path == "\(item.path)/\(child.name)" else {
                        throw CocoaError(.fileReadInvalidFileName)
                    }
                    try prepare(child)
                }
            case .link:
                throw CocoaError(.fileReadUnsupportedScheme, userInfo: [
                    NSLocalizedDescriptionKey: "无法导出符号链接“\(item.name)”，请选择普通文件或文件夹。"
                ])
            }
        }

        if entries.contains(where: \.isFolder) {
            progress?(ExportProgress(bytes: 0, total: nil, bytesPerSecond: 0))
        }
        try entries.forEach(prepare)
        try Task.checkCancellation()
        progress?(ExportProgress(bytes: 0, total: total, bytesPerSecond: 0))
        let started = ProcessInfo.processInfo.systemUptime
        var lastUpdate = started
        var bytes: Int64 = 0

        // 按实际写入的字节累计，平均速度排除清点时间。完成事件等所有文件交付后再发。
        func report(_ count: Int64) {
            guard let progress else { return }
            bytes += count
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastUpdate >= 0.125, bytes != total else { return }
            lastUpdate = now
            progress(ExportProgress(bytes: bytes, total: total, bytesPerSecond: Double(bytes) / (now - started)))
        }

        // 每个项目用独立临时名，避免设备上仅大小写不同的文件在 Mac 上互相覆盖。
        func stage(_ item: DeviceFile) throws -> URL {
            try Task.checkCancellation()
            let temporary = staging.appending(component: UUID().uuidString)
            if let children = directories.removeValue(forKey: item.path) {
                try manager.createDirectory(at: temporary, withIntermediateDirectories: false)
                for child in children {
                    _ = try move(stage(child), as: child, into: temporary)
                }
            } else {
                try download(item, temporary, report)
            }
            // 写入子项会改变父目录时间，必须在所有子项归位后再恢复时间。
            if let modified = item.modified {
                try manager.setAttributes([.modificationDate: modified], ofItemAtPath: temporary.path)
            }
            return temporary
        }

        let staged = try entries.map(stage)
        try Task.checkCancellation()
        var saved: [URL] = []
        for (file, entry) in zip(staged, entries) {
            do {
                saved.append(try move(file, as: entry, into: directory, promisedURL: promisedURL))
            } catch {
                // 已交付的文件属于用户，不尝试跨多个文件回滚或删除。
                guard !saved.isEmpty else { throw error }
                throw BrowserError("已导出前 \(saved.count) 项。“\(entry.name)”及后续项目未导出。\(error.localizedDescription)")
            }
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        progress?(ExportProgress(bytes: bytes, total: total ?? bytes,
                                 bytesPerSecond: elapsed > 0 ? Double(bytes) / elapsed : 0))
        return saved
    }

    /// 同卷排他移动可避免先判断再覆盖的竞态，也能保护指向不存在目标的本地符号链接。
    private static func move(_ source: URL, as item: DeviceFile, into directory: URL, promisedURL: URL? = nil) throws -> URL {
        let name = item.name as NSString
        let ext = item.kind == .file ? name.pathExtension : ""
        let base = ext.isEmpty ? item.name : name.deletingPathExtension
        var candidate = item.name
        var number = 2
        while true {
            try Task.checkCancellation()
            let destination = promisedURL ?? directory.appending(component: candidate)
            if renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 {
                return destination
            }
            guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            // 拖放必须兑现系统给定的确切 URL，不能改名后返回成功。
            guard promisedURL == nil else { throw CocoaError(.fileWriteFileExists) }
            candidate = "\(base) \(number)" + (ext.isEmpty ? "" : ".\(ext)")
            number += 1
        }
    }
}
