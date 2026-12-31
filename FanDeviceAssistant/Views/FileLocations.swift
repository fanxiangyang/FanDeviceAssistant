/// 只保留本次连接内的路径。再次打开仍向设备核实目录和权限，不保留文件内容或旧连接。
@MainActor
final class FileLocations {
    /// 同一应用的完整容器与共享文档不能共用展开状态。
    private struct Key: Hashable {
        let device: String
        let bundle: String?
        let root: String

        init(_ link: DeviceLink, _ source: FileSource) {
            device = link.id
            root = source.root
            if case .application(let app) = source { bundle = app.id } else { bundle = nil }
        }
    }

    /// 不保存搜索词或设备返回的文件属性。
    struct Position {
        var expanded: Set<String> = []
        var selection: Set<String> = []
    }

    private var positions: [Key: Position] = [:]

    subscript(link: DeviceLink, source: FileSource) -> Position {
        get { positions[Key(link, source)] ?? Position() }
        set { positions[Key(link, source)] = newValue }
    }

    /// 重装后容器可能已经改变，清掉该设备上此应用的全部访问范围。
    func forget(_ bundle: String, on link: DeviceLink) {
        positions = positions.filter { $0.key.device != link.id || $0.key.bundle != bundle }
    }

    /// 检测到断开立即丢弃路径。仅切换 USB 和 Wi-Fi 时仍属于同一设备。
    func keepConnected(_ links: [DeviceLink]) {
        let ids = Set(links.map(\.id))
        positions = positions.filter { ids.contains($0.key.device) }
    }
}
