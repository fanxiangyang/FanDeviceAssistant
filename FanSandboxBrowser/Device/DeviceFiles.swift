import Foundation

/// 浏览和安装共用 AFC 连接与元数据读取，授权来源仍由各自的调用方限定。
nonisolated final class AFCConnection {
    typealias Handle = MobileDevice.Handle
    typealias Open = @convention(c) (Handle, UnsafePointer<CChar>, MobileDevice.Output) -> Int32
    typealias TextOutput = UnsafeMutablePointer<UnsafePointer<CChar>?>
    typealias FileOpen = @convention(c) (Handle, UnsafePointer<CChar>, UInt64, UnsafeMutablePointer<UInt64>) -> Int32
    typealias FileClose = @convention(c) (Handle, UInt64) -> Int32
    typealias PathAction = @convention(c) (Handle, UnsafePointer<CChar>) -> Int32

    /// 保留设备返回的原始身份字段，清理临时安装包时可识别同名替换。
    struct Attributes: Equatable {
        let file: DeviceFile
        let birthTime: String?
        let inode: String?
    }

    let connection: Handle
    private let service: MobileService
    private let stop: MobileDevice.Action

    /// 持有安全上下文，所有操作均在设备 actor 内串行执行。
    init(service: MobileService) throws {
        let socket = try MobileDevice.function("AMDServiceConnectionGetSocket", MobileDevice.Action.self)(service.handle)
        let context = try MobileDevice.function("AMDServiceConnectionGetSecureIOContext", (@convention(c) (Handle) -> Handle?).self)(service.handle)
        let start = try MobileDevice.function("AFCConnectionOpen", (@convention(c) (Int32, UInt32, MobileDevice.Output) -> Int32).self)
        let stop = try MobileDevice.function("AFCConnectionClose", MobileDevice.Action.self)
        // AFC 负责关闭自己的描述符，原始 socket 和安全上下文仍归系统服务所有。
        let fd = dup(socket)
        guard fd >= 0 else { throw BrowserError("设备文件连接已断开。") }
        var result: Handle?
        guard start(fd, 30, &result) == 0, let afc = result else {
            close(fd)
            throw BrowserError("无法打开设备文件连接。")
        }
        self.connection = afc
        self.stop = stop
        self.service = service
        if let context {
            let ownership = try MobileDevice.function("AFCConnectionSetDisposeSecureContextOnInvalidate", (@convention(c) (Handle, Bool) -> Void).self)
            try MobileDevice.function("AFCConnectionSetSecureContext", (@convention(c) (Handle, Handle) -> Void).self)(afc, context)
            ownership(afc, false)
        }
    }

    deinit {
        // 先关闭 AFC，再由属性析构释放底层服务及安全上下文。
        _ = stop(connection)
    }

    /// AFC 的修改日期为 Unix 纳秒，目录的 st_size 并非目录内容大小。
    func attributes(_ path: String) throws -> Attributes {
        let open = try MobileDevice.function("AFCFileInfoOpen", Open.self)
        let read = try MobileDevice.function("AFCKeyValueRead", (@convention(c) (Handle, TextOutput, TextOutput) -> Int32).self)
        let close = try MobileDevice.function("AFCKeyValueClose", MobileDevice.Action.self)
        var result: Handle?
        let status = open(connection, path, &result)
        if status == 8 { throw CocoaError(.fileNoSuchFile) }
        guard status == 0, let info = result else {
            throw BrowserError("无法读取文件属性，文件可能已移动。请刷新后重试。")
        }
        defer { _ = close(info) }
        var kind = DeviceFile.Kind.link
        var size: Int64?
        var modified: Date?
        var birthTime: String?
        var inode: String?
        while true {
            var key: UnsafePointer<CChar>?
            var value: UnsafePointer<CChar>?
            guard read(info, &key, &value) == 0 else { throw BrowserError("文件属性读取失败。") }
            guard let key, let value else { break }
            let text = String(cString: value)
            switch String(cString: key) {
            case "st_ifmt":
                if text == "S_IFDIR" { kind = .folder }
                if text == "S_IFREG" { kind = .file }
            case "st_birthtime": birthTime = text
            case "st_ino": inode = text
            case "st_size": size = Int64(text)
            case "st_mtime": modified = Double(text).map { Date(timeIntervalSince1970: $0 / 1_000_000_000) }
            default: break
            }
        }
        let file = DeviceFile(path: path, kind: kind, size: kind == .link ? nil : size, modified: modified)
        return Attributes(file: file, birthTime: birthTime, inode: inode)
    }
}

/// 单个设备文件来源仅允许在其已授权的范围内浏览、下载和删除。
nonisolated final class DeviceFiles {
    typealias Handle = MobileDevice.Handle
    private let source: FileSource
    private let afc: AFCConnection
    private var connection: Handle { afc.connection }

    /// 应用由 House Arrest 授权，崩溃日志由系统提供独立只读入口。
    init(on device: MobileDevice, source: FileSource) throws {
        let name = source == .crashes ? "com.apple.crashreportcopymobile" : "com.apple.mobile.house_arrest"
        let service = try device.openService(name)
        if case .application(let app) = source {
            guard app.access != .restricted else { throw BrowserError("此应用未开放文件访问。") }
            let command = app.access == .container ? "VendContainer" : "VendDocuments"
            let result = try device.request(["Command": command, "Identifier": app.id], on: service.handle)
            guard result["Status"] as? String == "Complete", result["Error"] == nil else {
                throw BrowserError("设备拒绝访问“\(app.name)”。请确认应用为开发版或已启用文件共享。")
            }
        }
        self.source = source
        self.afc = try AFCConnection(service: service)
    }

    private func metadata(_ path: String) throws -> DeviceFile {
        try afc.attributes(path).file
    }

    /// 每次读取都重新检查各级目录，避免沿着已被替换的链接进入其他路径。
    private func validateDirectory(_ path: String) throws {
        guard source.contains(path) else { throw BrowserError("目录超出可访问范围。") }
        var parent = ""
        for segment in path.split(separator: "/") {
            parent += "/" + segment
            guard try metadata(parent).isFolder else { throw BrowserError("目录已更改，请返回上级并刷新。") }
        }
    }

    /// 浏览时先交付首屏，再逐批交付新增行；导出和删除仍只使用完整结果。
    func list(_ path: String, browsing: Bool = false, batch: ([DeviceFile]) -> Void = { _ in }) throws -> [DeviceFile] {
        try validateDirectory(path)
        let open = try MobileDevice.function("AFCDirectoryOpen", AFCConnection.Open.self)
        let read = try MobileDevice.function("AFCDirectoryRead", (@convention(c) (Handle, Handle, AFCConnection.TextOutput) -> Int32).self)
        let close = try MobileDevice.function("AFCDirectoryClose", (@convention(c) (Handle, Handle) -> Int32).self)
        var result: Handle?
        let status = open(connection, path, &result)
        guard status == 0, let directory = result else {
            throw BrowserError("无法打开目录，请检查设备连接与访问权限（\(status)）。")
        }
        defer { _ = close(connection, directory) }
        var entries: [DeviceFile] = []
        var sent = 0
        var lastDelivery = ContinuousClock.now
        while true {
            try Task.checkCancellation()
            var pointer: UnsafePointer<CChar>?
            guard read(connection, directory, &pointer) == 0 else { throw BrowserError("读取目录时连接中断。") }
            guard let pointer else { break }
            guard let name = String(validatingCString: pointer), !name.contains("/"), !name.isEmpty else {
                throw BrowserError("无法识别设备返回的文件名。")
            }
            if [".", "..", ".com.apple.mobile_container_manager.metadata.plist"].contains(name) { continue }
            let entry = (path == "/" ? "" : path) + "/" + name
            do {
                entries.append(try metadata(entry))
            } catch let error as CocoaError where browsing && error.code == .fileNoSuchFile {
                // 目录枚举后临时文件可能已被应用清理。仅交互浏览忽略此情况，导出必须完整。
                continue
            }
            // 慢连接按时间交付，快连接逐步放大批次，避免每读一个属性就重绘表格。
            if browsing && (entries.count - sent >= (sent == 0 ? 32 : 256)
                            || lastDelivery.duration(to: .now) >= .milliseconds(150)) {
                batch(Array(entries[sent...]))
                sent = entries.count
                lastDelivery = .now
            }
        }
        return entries
    }

    /// 以只读模式分块传输，保持内存占用稳定。长度不符时丢弃临时文件。
    func download(_ item: DeviceFile, to url: URL, didWrite: (Int64) -> Void) throws {
        guard source.contains(item.path), item.kind == .file else { throw BrowserError("请选择普通文件。") }
        try validateDirectory((item.path as NSString).deletingLastPathComponent)
        let current = try metadata(item.path)
        guard current == item, let size = current.size, size >= 0 else { throw BrowserError("文件已变更，请刷新。") }
        let open = try MobileDevice.function("AFCFileRefOpen", AFCConnection.FileOpen.self)
        let read = try MobileDevice.function("AFCFileRefRead", (@convention(c) (Handle, UInt64, Handle, UnsafeMutablePointer<Int>) -> Int32).self)
        let close = try MobileDevice.function("AFCFileRefClose", AFCConnection.FileClose.self)
        var file: UInt64 = 0
        guard open(connection, item.path, 1, &file) == 0 else { throw BrowserError("设备拒绝打开“\(item.name)”。") }
        defer { _ = close(connection, file) }
        try Data().write(to: url, options: .withoutOverwriting)
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        var buffer = Data(count: 256 * 1024)
        var remaining = size
        while remaining > 0 {
            try Task.checkCancellation()
            let requested = min(buffer.count, Int(remaining))
            var count = requested
            let status = buffer.withUnsafeMutableBytes { read(connection, file, $0.baseAddress!, &count) }
            guard status == 0, count > 0, count <= requested else {
                throw BrowserError("“\(item.name)”传输中断，请刷新后重试（\(status)）。")
            }
            try output.write(contentsOf: buffer.prefix(count))
            remaining -= Int64(count)
            didWrite(Int64(count))
        }
        // 传输过程中日志可能被追加或轮换，不能把旧长度的片段作为完整文件交付。
        guard try metadata(item.path) == current else {
            throw BrowserError("“\(item.name)”在传输中发生变化，请刷新后重试。")
        }
        try output.synchronize()
    }

    /// 每次只删除确认过的单项。禁止递归删除，即使确认后目录内又出现文件也交给设备拒绝。
    func delete(_ entry: DeviceFile) throws {
        guard source.canDelete(entry) else { throw BrowserError("此项目受保护，无法删除。") }
        try validateDirectory((entry.path as NSString).deletingLastPathComponent)
        guard try metadata(entry.path) == entry else { throw BrowserError("项目已更改，请刷新后重新确认。") }
        if entry.isFolder, try !list(entry.path).isEmpty {
            throw BrowserError("只允许删除空文件夹。")
        }
        try Task.checkCancellation()
        let remove = try MobileDevice.function("AFCRemovePath", AFCConnection.PathAction.self)
        let status = remove(connection, entry.path)
        guard status == 0 else { throw BrowserError("设备拒绝删除，请检查权限或文件夹是否为空（\(status)）。") }
    }
}
