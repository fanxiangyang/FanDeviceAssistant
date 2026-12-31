import Foundation

/// 同一台设备可能同时通过 USB 和 Wi-Fi 出现，以设备标识去重。
nonisolated struct DeviceLink: Identifiable, Hashable, Sendable {
    let id: String
    let wired: Bool

    var transport: String { wired ? "USB" : "Wi-Fi" }
    var symbol: String { wired ? "cable.connector" : "wifi" }
}

/// 设备快照仅在内存中使用。不可用的读数与零电量、零可用空间分开。
nonisolated struct DeviceInfo: Sendable {
    let name: String
    let model: String
    let productType: String?
    let version: String?
    let build: String?
    let serial: String?
    let modelNumber: String?
    let architecture: String?
    let battery: Int?
    let charging: Bool
    let capacity: Int64?
    let available: Int64?

    var isPad: Bool { model.hasPrefix("iPad") || productType?.hasPrefix("iPad") == true }
    var system: String { (isPad ? "iPadOS " : "iOS ") + (version ?? "—") }

    /// 仅表示当前空闲比例。缓存和预留空间仍占用磁盘，不能用差值推算设备「设置」中的已用容量。
    var freeFraction: Double? {
        guard let capacity, capacity > 0, let available, (0...capacity).contains(available) else { return nil }
        return Double(available) / Double(capacity)
    }
}

/// 仅请求描述应用和判断访问范围所需的字段，不保存完整签名信息。
nonisolated struct DeviceApp: Identifiable, Hashable, Sendable {
    /// 列表展示预期权限，最终以设备开启文件服务的响应为准。
    enum Access: String, Sendable {
        /// 允许请求开发应用的整个数据容器。
        case container = "应用沙盒"
        /// 仅允许访问显式开放的共享文档。
        case documents = "共享文档"
        /// 未声明共享，也未识别为开发应用。
        case restricted = "受限"
    }

    let id: String
    let name: String
    let version: String
    let build: String?
    let size: Int64?
    let documentSize: Int64?
    let access: Access

    /// 优先使用调试授权，旧版本系统可能只返回开发签名描述。
    init?(id: String, attributes: [String: Any]) {
        guard !id.isEmpty, attributes["ApplicationType"] as? String == "User" else { return nil }
        self.id = id
        name = attributes["CFBundleDisplayName"] as? String ?? attributes["CFBundleName"] as? String ?? id
        build = attributes["CFBundleVersion"] as? String
        version = attributes["CFBundleShortVersionString"] as? String ?? build ?? "—"
        size = (attributes["StaticDiskUsage"] as? NSNumber)?.int64Value
        documentSize = (attributes["DynamicDiskUsage"] as? NSNumber)?.int64Value
        let entitlement = (attributes["Entitlements"] as? [String: Any])?["get-task-allow"] as? Bool
        let signer = attributes["SignerIdentity"] as? String ?? ""
        let development = signer.contains("Apple Development") || signer.contains("iPhone Developer")
        if entitlement ?? development {
            access = .container
        } else if (attributes["UIFileSharingEnabled"] as? NSNumber)?.boolValue == true {
            access = .documents
        } else {
            access = .restricted
        }
    }
}

/// 一个文件会话只对应一个应用或设备的只读日志区。
nonisolated enum FileSource: Hashable, Sendable {
    /// 应用的可访问区域，由设备的文件共享策略决定。
    case application(DeviceApp)
    /// 仅读取现有报告，不触发日志移动或清理。
    case crashes

    var root: String {
        if case .application(let app) = self, app.access == .documents { return "/Documents" }
        return "/"
    }

    /// 不解析相对路径，避免上级跳转或名称前缀混淆跨越共享目录。
    func contains(_ path: String) -> Bool {
        if path == root { return true }
        guard path.hasPrefix(root == "/" ? "/" : root + "/") else { return false }
        return path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { $0 != "." && $0 != ".." && !$0.isEmpty && !$0.contains("\0") }
    }

    /// 禁止删除根、系统目录和符号链接。空目录由 AFC 在删除时再次判断。
    func canDelete(_ file: DeviceFile) -> Bool {
        guard case .application(let app) = self, app.access != .restricted,
              contains(file.path), file.path != root, file.kind != .link else { return false }
        return !["/Documents", "/Library", "/SystemData", "/tmp", "/.com.apple.mobile_container_manager.metadata.plist"].contains(file.path)
    }
}

/// AFC 以路径标识目录项。保留原始路径，用于重新校验用户确认的删除目标。
nonisolated struct DeviceFile: Identifiable, Hashable, Sendable {
    /// 只将已识别的文件与文件夹视为可操作项。
    enum Kind: Sendable {
        /// 可按层打开的真实目录。
        case folder
        /// 可以分块读取的普通文件。
        case file
        /// 链接和特殊文件只展示，不跟随。
        case link
    }

    let path: String
    let name: String
    let kind: Kind
    let size: Int64?
    let modified: Date?

    /// 构造目录项时仅截取一次文件名，避免表格排序的每次比较都拆分整条路径。
    init(path: String, kind: Kind, size: Int64?, modified: Date?) {
        self.path = path
        self.name = (path as NSString).lastPathComponent
        self.kind = kind
        self.size = size
        self.modified = modified
    }

    var id: String { path }
    var parent: String { (path as NSString).deletingLastPathComponent }
    var isFolder: Bool { kind == .folder }
    var sortSize: Int64 { size ?? -1 }
    var sortDate: Date { modified ?? .distantPast }
}

/// 设备错误只包含操作和错误码，不把原始回包或设备标识写入日志。
nonisolated struct BrowserError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) {
        errorDescription = message
    }
}
