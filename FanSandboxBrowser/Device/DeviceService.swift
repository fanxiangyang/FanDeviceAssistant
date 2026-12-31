import Foundation

/// 串行化同步设备 I/O，避免主线程阻塞和同一设备的多个会话互相断开。
actor DeviceService {
    /// 同一时间只有一个文件页。缓存限定到设备、连接方式和授权来源，导出与删除另行建立会话。
    private var browsing: (link: DeviceLink, source: FileSource, client: DeviceFiles)?

    /// 只探测设备标识与连接类型，不轮询文件或应用数据。
    func links() throws -> [DeviceLink] {
        let current = try MobileDevice.withDevices { $0.map(\.0) }
        if let browsing, !current.contains(browsing.link) { self.browsing = nil }
        return current
    }

    func info(_ link: DeviceLink) throws -> DeviceInfo {
        try MobileDevice.withSession(link) { try $0.info() }
    }

    func apps(_ link: DeviceLink) throws -> [DeviceApp] {
        try MobileDevice.withSession(link) { try $0.apps() }
    }

    /// 图标为可选信息，分批请求以便用户打开目录时能及时让出设备会话。
    func icons(_ ids: [String], on link: DeviceLink) throws -> [String: Data] {
        try MobileDevice.withSession(link) { device in
            let service = try device.openService("com.apple.springboardservices")
            return try withExtendedLifetime(service) {
                var icons: [String: Data] = [:]
                for id in ids {
                    try Task.checkCancellation()
                    let response = try device.request(["command": "getIconPNGData", "bundleId": id], on: service.handle)
                    icons[id] = response["pngData"] as? Data
                }
                return icons
            }
        }
    }

    /// 首次读取、导出和删除都需要按当前设备与应用重新建立授权上下文。
    private func files<T>(_ link: DeviceLink, _ source: FileSource, _ body: (DeviceFiles) throws -> T) throws -> T {
        try Task.checkCancellation()
        return try MobileDevice.withSession(link) { device in
            try body(DeviceFiles(on: device, source: source))
        }
    }

    /// 首次打开建立文件服务，后续展开复用。旧连接超时或被设备中断时只重试一次只读请求。
    func list(_ path: String, in source: FileSource, on link: DeviceLink,
              batch: @Sendable ([DeviceFile]) -> Void = { _ in }) throws -> [DeviceFile] {
        try Task.checkCancellation()
        var delivered = false
        if let current = browsing, current.link == link, current.source == source {
            do {
                return try current.client.list(path, browsing: true) { rows in
                    delivered = true
                    batch(rows)
                }
            } catch {
                try Task.checkCancellation()
            }
        }
        browsing = nil
        return try files(link, source) { client in
            // 旧连接已交付部分行时，重试只用最终快照替换，避免混合两次枚举的同名项目。
            let rows = try client.list(path, browsing: true) { if !delivered { batch($0) } }
            try Task.checkCancellation()
            browsing = (link, source, client)
            return rows
        }
    }

    /// 离开页面时只关闭自己的文件服务，避免旧页面误关下一台设备的连接。
    func endBrowsing(_ source: FileSource, on link: DeviceLink) {
        if browsing?.link == link, browsing?.source == source { browsing = nil }
    }

    /// 只在用户选中目录并点击导出时递归。
    func export(
        _ entries: [DeviceFile], in source: FileSource, on link: DeviceLink, to directory: URL,
        promisedURL: URL? = nil, progress: (@Sendable (ExportProgress) -> Void)? = nil
    ) throws -> [URL] {
        try files(link, source) { client in
            try FileExport.save(entries, to: directory, promisedURL: promisedURL, progress: progress,
                                list: { try client.list($0) }, download: client.download)
        }
    }

    func delete(_ entry: DeviceFile, in source: FileSource, on link: DeviceLink) throws {
        try files(link, source) { try $0.delete(entry) }
    }
}
