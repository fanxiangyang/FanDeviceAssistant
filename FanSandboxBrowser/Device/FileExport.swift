import Darwin
import Foundation

/// 在设备工作线程内按需拉取文件，只在整批传输成功后向目标目录交付。
nonisolated enum FileExport {
    /// 在目标卷的私有临时目录内传输，断开设备或取消时连同尚未写完的内容一起清理。
    static func save(
        _ entries: [DeviceFile], to directory: URL,
        list: (String) throws -> [DeviceFile],
        download: (DeviceFile, URL) throws -> Void
    ) throws -> [URL] {
        guard !entries.isEmpty else { return [] }
        let manager = FileManager.default
        let staging = directory.appending(component: ".FanSandboxBrowser-\(UUID())")
        try manager.createDirectory(at: staging, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }

        // 每个项目用独立临时名，避免设备上仅大小写不同的文件在 Mac 上互相覆盖。
        func stage(_ item: DeviceFile) throws -> URL {
            try Task.checkCancellation()
            let path = item.path.hasPrefix("/") ? item.path.dropFirst() : item.path[...]
            let parts = path.components(separatedBy: "/")
            guard !path.contains("\0"), parts.last == item.name,
                  parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
                throw CocoaError(.fileReadInvalidFileName)
            }
            let temporary = staging.appending(component: UUID().uuidString)
            switch item.kind {
            case .file:
                try download(item, temporary)
            case .folder:
                try manager.createDirectory(at: temporary, withIntermediateDirectories: false)
                for child in try list(item.path) {
                    // 只允许当前目录的直接子项，避免设备返回父目录或无关路径。
                    guard child.path == "\(item.path)/\(child.name)" else {
                        throw CocoaError(.fileReadInvalidFileName)
                    }
                    _ = try move(stage(child), as: child, into: temporary)
                }
            case .link:
                throw CocoaError(.fileReadUnsupportedScheme, userInfo: [
                    NSLocalizedDescriptionKey: "无法导出符号链接“\(item.name)”，请选择普通文件或文件夹。"
                ])
            }
            return temporary
        }

        let staged = try entries.map(stage)
        try Task.checkCancellation()
        var saved: [URL] = []
        for (file, entry) in zip(staged, entries) {
            do {
                saved.append(try move(file, as: entry, into: directory))
            } catch {
                // 已交付的文件属于用户，不尝试跨多个文件回滚或删除。
                guard !saved.isEmpty else { throw error }
                throw BrowserError("已导出前 \(saved.count) 项。“\(entry.name)”及后续项目未导出。\(error.localizedDescription)")
            }
        }
        return saved
    }

    /// 同卷排他移动可避免先判断再覆盖的竞态，也能保护指向不存在目标的本地符号链接。
    private static func move(_ source: URL, as item: DeviceFile, into directory: URL) throws -> URL {
        let name = item.name as NSString
        let ext = item.kind == .file ? name.pathExtension : ""
        let base = ext.isEmpty ? item.name : name.deletingPathExtension
        var candidate = item.name
        var number = 2
        while true {
            let destination = directory.appending(component: candidate)
            if renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 {
                return destination
            }
            guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            candidate = "\(base) \(number)" + (ext.isEmpty ? "" : ".\(ext)")
            number += 1
        }
    }
}
