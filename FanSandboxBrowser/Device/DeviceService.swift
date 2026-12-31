import Foundation

/// 串行化同步设备 I/O，避免主线程阻塞和同一设备的多个会话互相断开。
actor DeviceService {
    /// 只探测设备标识与连接类型，不轮询文件或应用数据。
    func links() throws -> [DeviceLink] {
        try MobileDevice.withDevices { $0.map(\.0) }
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
            try device.withService("com.apple.springboardservices") { service in
                var icons: [String: Data] = [:]
                for id in ids {
                    try Task.checkCancellation()
                    let response = try device.request(["command": "getIconPNGData", "bundleId": id], on: service)
                    icons[id] = response["pngData"] as? Data
                }
                return icons
            }
        }
    }

    /// 不复用旧连接，热拔插后通过指定的设备与应用重新建立授权上下文。
    private func files<T>(_ link: DeviceLink, _ source: FileSource, _ body: (DeviceFiles) throws -> T) throws -> T {
        try Task.checkCancellation()
        return try MobileDevice.withSession(link) { device in
            try DeviceFiles.open(on: device, source: source, body)
        }
    }

    func list(_ path: String, in source: FileSource, on link: DeviceLink) throws -> [DeviceFile] {
        try files(link, source) { try $0.list(path, browsing: true) }
    }

    /// 只在用户选中目录并点击导出时递归。
    func export(_ entries: [DeviceFile], in source: FileSource, on link: DeviceLink, to directory: URL) throws -> [URL] {
        try files(link, source) { client in
            try FileExport.save(entries, to: directory, list: { try client.list($0) }, download: client.download)
        }
    }

    func delete(_ entry: DeviceFile, in source: FileSource, on link: DeviceLink) throws {
        try files(link, source) { try $0.delete(entry) }
    }
}
