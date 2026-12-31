import Foundation

/// 每次安装使用独立的随机文件名，设备路径不拼接用户选择的文件名或包名。
nonisolated struct IPAUpload {
    static let directory = "/PublicStaging"
    let path = directory + "/" + UUID().uuidString + ".ipa"
    var relativePath: String { String(path.dropFirst()) }
    let url: URL
    let size: Int64
    private(set) var written: Int64 = 0

    /// 文件描述符固定本次输入，避免中途替换路径。仅在设备确认写入后计入进度。
    mutating func transfer(expected: IPAPackage.Identity? = nil, progress: (Double) -> Void, write: (Data) throws -> Void) throws {
        try Task.checkCancellation()
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw BrowserError("无法打开安装包，请重新选择 IPA 文件。") }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var before = stat()
        guard size > 0, fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_size == size,
              expected == nil || expected == IPAPackage.Identity(before) else {
            throw BrowserError("安装包已变更，请重新选择 IPA 文件。")
        }
        progress(0)
        var last = ContinuousClock.now
        while written < size {
            try Task.checkCancellation()
            let count = Int(min(size - written, 256 * 1024))
            guard let chunk = try input.read(upToCount: count), !chunk.isEmpty else {
                throw BrowserError("安装包读取不完整，请重新选择 IPA 文件。")
            }
            try write(chunk)
            written += Int64(chunk.count)
            // 最终 100% 等待设备关闭文件并校验长度后再发送。
            if written < size, last.duration(to: .now) >= .milliseconds(100) {
                progress(Double(written) / Double(size))
                last = .now
            }
        }
        try Task.checkCancellation()
        var after = stat()
        guard fstat(fd, &after) == 0, after.st_size == size,
              IPAPackage.Identity(before) == IPAPackage.Identity(after) else {
            throw BrowserError("安装包在上传期间发生变化，请重新选择。")
        }
    }

    /// 已交付的文件还要比对完整快照；传输中断时，仅在能核实身份且字节数符合已写入量时清理。
    func canRemove(_ current: AFCConnection.Attributes, created: AFCConnection.Attributes,
                   completed: AFCConnection.Attributes?) -> Bool {
        guard created.file.path == path, created.file.kind == .file, created.file.size == 0,
              created.matches(current), current.file.size == written else { return false }
        let identified = created.inode != nil || created.birthTime != nil
        if let completed { return completed == current && (identified || current.file.modified != nil) }
        return identified || (created == current && current.file.modified != nil)
    }
}

private nonisolated extension AFCConnection.Attributes {
    /// 写入和创建子项会改变大小与修改时间，身份比较只使用路径、类型和设备提供的稳定字段。
    func matches(_ other: Self) -> Bool {
        file.path == other.file.path && file.kind == other.file.kind &&
        birthTime == other.birthTime && inode == other.inode
    }
}

private nonisolated extension AFCConnection {
    /// 仅当设备明确报告目录不存在时创建。拒绝同名链接和普通文件，也不清空已有目录。
    func stagingDirectory() throws -> Attributes {
        let path = IPAUpload.directory
        let directory: Attributes
        do {
            directory = try attributes(path)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            let create = try MobileDevice.function("AFCDirectoryCreate", PathAction.self)
            let status = create(connection, path)
            guard status == 0 else { throw BrowserError("无法创建安装暂存目录（\(status)）。") }
            directory = try attributes(path)
        }
        guard directory.file.isFolder else { throw BrowserError("设备安装暂存路径不是文件夹。") }
        return directory
    }
}

nonisolated extension MobileDevice {
    /// 使用当前配对会话暂存整包，安装服务接收相对路径。整个安装过程都持有 AFC 供结束时清理。
    func withStagedIPA<T>(_ package: IPAPackage, progress: (Double) -> Void,
                          perform: (String) throws -> T) throws -> T {
        try Task.checkCancellation()
        let open = try Self.function("AFCFileRefOpen", AFCConnection.FileOpen.self)
        let write = try Self.function("AFCFileRefWrite", (@convention(c) (Handle, UInt64, UnsafeRawPointer, Int) -> Int32).self)
        let close = try Self.function("AFCFileRefClose", AFCConnection.FileClose.self)
        let remove = try Self.function("AFCRemovePath", AFCConnection.PathAction.self)
        let afc = try AFCConnection(service: openService("com.apple.afc"))
        let parent = try afc.stagingDirectory()
        var upload = IPAUpload(url: package.url, size: package.size)
        let path = upload.path
        do {
            _ = try afc.attributes(path)
            throw BrowserError("设备上已有同名安装文件，请重试。")
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // 唯有明确报告不存在，才允许创建该随机路径。
        }

        try Task.checkCancellation()
        var ref: UInt64 = 0
        // AFC_FOPEN_APPEND 不截断已有数据。打开后再核对空文件，避免复用其他传输的文件。
        let status = open(afc.connection, path, 5, &ref)
        guard status == 0 else { throw BrowserError("无法创建设备安装文件（\(status)）。") }
        var closed = false
        var created: AFCConnection.Attributes?
        var completed: AFCConnection.Attributes?
        defer {
            if !closed { _ = close(afc.connection, ref) }
            // 安装服务可能已经移走文件。身份不符或无法核实时宁可留临时包，绝不尝试清理目录。
            if let created, let folder = try? afc.attributes(IPAUpload.directory), parent.matches(folder),
               let current = try? afc.attributes(path), upload.canRemove(current, created: created, completed: completed) {
                _ = remove(afc.connection, path)
            }
        }
        let initial = try afc.attributes(path)
        guard initial.file.kind == .file, initial.file.size == 0,
              try parent.matches(afc.attributes(IPAUpload.directory)) else {
            throw BrowserError("设备安装暂存路径已变更，请重试。")
        }
        created = initial
        try upload.transfer(expected: package.identity, progress: progress) { chunk in
            let status = chunk.withUnsafeBytes { write(afc.connection, ref, $0.baseAddress!, $0.count) }
            guard status == 0 else { throw BrowserError("安装包写入失败，请检查设备连接与可用空间（\(status)）。") }
        }
        let closeStatus = close(afc.connection, ref)
        closed = true
        guard closeStatus == 0 else { throw BrowserError("设备未能完成安装包写入（\(closeStatus)）。") }
        let actual = try afc.attributes(path)
        guard try parent.matches(afc.attributes(IPAUpload.directory)),
              initial.matches(actual), actual.file.size == package.size else {
            throw BrowserError("设备上的安装包不完整或已被替换，请重试。")
        }
        completed = actual
        progress(1)
        try Task.checkCancellation()
        return try perform(upload.relativePath)
    }
}
