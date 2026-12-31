import Darwin
import Foundation

/// 确认和安装共用同一份独立快照，避免拖入的原件在确认期间变化。
nonisolated final class IPAPackage: Sendable {
    let url: URL
    let id: String
    let name: String
    let version: String
    let build: String?
    let size: Int64
    let identity: Identity

    /// 解析和上传之间可能隔着较长的确认时间，同样大小的替换文件也必须拒绝。
    struct Identity: Equatable, Sendable {
        private let inode: ino_t
        private let device: dev_t
        private let seconds: Int
        private let nanoseconds: Int

        init(_ info: stat) {
            inode = info.st_ino
            device = info.st_dev
            seconds = info.st_ctimespec.tv_sec
            nanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    /// 由后台任务准备文件。仅从副本解析确认信息，签名与安装资格交由设备校验。
    init(source: URL) throws {
        try Task.checkCancellation()
        guard source.isFileURL, source.pathExtension.lowercased() == "ipa",
              try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw BrowserError("请选择本机的 IPA 文件。")
        }
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appending(component: "FanDeviceAssistant-\(UUID())")
        try manager.createDirectory(at: folder, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        let copy = folder.appending(component: "Package.ipa")
        do {
            try manager.copyItem(at: source, to: copy)
            try Task.checkCancellation()
            var metadata = stat()
            guard lstat(copy.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_size > 0 else {
                throw BrowserError("IPA 文件为空或无法读取。")
            }
            let data = try Self.readManifest(copy)
            var format = PropertyListSerialization.PropertyListFormat.xml
            guard let info = try? PropertyListSerialization.propertyList(from: data, format: &format) as? [String: Any],
                  format == .binary || format == .xml,
                  info["CFBundlePackageType"] == nil || info["CFBundlePackageType"] as? String == "APPL",
                  let identifier = info["CFBundleIdentifier"] as? String, identifier.utf8.count <= 255,
                  identifier.wholeMatch(of: /[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*/) != nil else {
                throw BrowserError("IPA 主应用的 Info.plist 或包名无效。")
            }
            url = copy
            size = metadata.st_size
            identity = Identity(metadata)
            id = identifier
            name = Self.label(info["CFBundleDisplayName"]) ?? Self.label(info["CFBundleName"]) ?? identifier
            build = Self.label(info["CFBundleVersion"])
            version = Self.label(info["CFBundleShortVersionString"]) ?? build ?? "—"
        } catch {
            try? manager.removeItem(at: folder)
            throw error
        }
    }

    deinit {
        // 确认面板通常在主线程释放，较大的本地副本交由后台清理。
        let folder = url.deletingLastPathComponent()
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// 不允许包内文案通过换行、方向控制符或超长内容伪装确认框的其他字段。
    private static func label(_ value: Any?) -> String? {
        guard let text = value as? String, text.utf8.count <= 512,
              text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 系统 libarchive 支持随机访问 ZIP。只读文件头和唯一的主应用清单，跳过扩展、Watch 应用和其他资源。
    private static func readManifest(_ url: URL) throws -> Data {
        typealias Handle = OpaquePointer
        typealias Action = @convention(c) (Handle) -> Int32
        let unavailable = BrowserError("系统无法读取 ZIP 格式的 IPA 文件。")
        let invalid = BrowserError("IPA 内容损坏或无法确定唯一的主应用。")
        guard let library = dlopen("/usr/lib/libarchive.2.dylib", RTLD_LOCAL | RTLD_LAZY) else { throw unavailable }
        defer { dlclose(library) }
        // macOS SDK 提供 libarchive 系统库，但没有可直接导入的 Swift 模块。
        func symbol<T>(_ name: String, _ type: T.Type) throws -> T {
            guard let address = dlsym(library, name) else { throw unavailable }
            return unsafeBitCast(address, to: type)
        }
        let create = try symbol("archive_read_new", (@convention(c) () -> Handle?).self)
        let release = try symbol("archive_read_free", Action.self)
        let zip = try symbol("archive_read_support_format_zip_seekable", Action.self)
        let open = try symbol("archive_read_open_filename", (@convention(c) (Handle, UnsafePointer<CChar>, Int) -> Int32).self)
        let next = try symbol("archive_read_next_header", (@convention(c) (Handle, UnsafeMutablePointer<Handle?>) -> Int32).self)
        let path = try symbol("archive_entry_pathname", (@convention(c) (Handle) -> UnsafePointer<CChar>?).self)
        let kind = try symbol("archive_entry_filetype", (@convention(c) (Handle) -> mode_t).self)
        let length = try symbol("archive_entry_size", (@convention(c) (Handle) -> Int64).self)
        let read = try symbol("archive_read_data", (@convention(c) (Handle, UnsafeMutableRawPointer?, Int) -> Int).self)
        guard let archive = create() else { throw unavailable }
        defer { _ = release(archive) }
        guard zip(archive) == 0, open(archive, url.path, 64 * 1024) == 0 else { throw invalid }
        var application: Substring?
        var manifest: Data?
        while true {
            try Task.checkCancellation()
            var header: Handle?
            let status = next(archive, &header)
            if status == 1 { break } // ARCHIVE_EOF
            guard status == 0, let header, let pointer = path(header),
                  let entry = String(validatingCString: pointer) else { throw invalid }
            guard entry.hasPrefix("Payload/") else { continue }
            let parts = entry.split(separator: "/", omittingEmptySubsequences: false)
            guard !parts.contains(".."), !parts.contains("."), !entry.contains("\\"),
                  !entry.contains("//") else { throw invalid }
            guard parts.count >= 2, parts[1].hasSuffix(".app") else { continue }
            // 即使另一个顶层包没有清单，也不能让安装端与确认框选到不同应用。
            if let application, application != parts[1] { throw invalid }
            application = parts[1]
            guard parts.count == 3, parts[2].lowercased() == "info.plist" else { continue }
            guard manifest == nil, parts[1].count > 4, parts[2] == "Info.plist",
                  kind(header) == S_IFREG else { throw invalid }
            let size = length(header)
            guard (1...4 * 1024 * 1024).contains(size) else { throw BrowserError("IPA 主应用清单为空或超过 4 MiB。") }
            // 多请求一个字节以验证流已正常结束，拒绝实际长度与 ZIP 声明不一致的清单。
            var data = Data(count: Int(size) + 1)
            let count = data.withUnsafeMutableBytes { read(archive, $0.baseAddress, $0.count) }
            guard count == size else { throw invalid }
            data.removeLast()
            manifest = data
        }
        guard let manifest else { throw invalid }
        return manifest
    }
}
