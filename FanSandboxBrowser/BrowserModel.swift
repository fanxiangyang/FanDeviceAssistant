import AppKit
import Observation

/// 侧栏选择同时决定主区内容，文件路径与选中文件限定在各自页面内。
enum BrowserPage: Hashable {
    /// 硬件信息与实时读数快照。
    case overview
    /// 全部用户应用及访问权限。
    case applications
    /// 设备上已有的日志。
    case crashes
    /// 按包名定位应用，刷新后使用最新的权限。
    case sandbox(String)
}

/// 管理当前窗口设备状态，不持久化设备标识、应用清单或文件内容。
@MainActor @Observable
final class BrowserModel {
    let service = DeviceService()
    let fileLocations = FileLocations()
    var links: [DeviceLink] = []
    var selected: DeviceLink?
    var details: [String: DeviceInfo] = [:]
    private(set) var unavailable: Set<DeviceLink> = []
    var page = BrowserPage.overview
    var apps: [DeviceApp] = []
    var icons: [String: NSImage] = [:]
    var visibleRestrictedIDs: Set<String> = []
    var scanning = true
    var loadingApps = false
    var fileOperationActive = false
    var connectionError: String?
    var appsError: String?
    private var loadTask: Task<Void, Never>?
    private let preferences: UserDefaults
    private static let pinsKey = "pinnedApplicationIDs"
    private(set) var pinnedIDs: Set<String>

    /// 只在本机保存用户主动固定的包名，同一应用在不同设备上沿用相同偏好。
    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        pinnedIDs = Set(preferences.stringArray(forKey: Self.pinsKey) ?? [])
    }

    var info: DeviceInfo? { selected.flatMap { details[$0.id] } }
    var availableApps: [DeviceApp] { pinnedFirst(apps.filter { $0.access != .restricted }) }

    /// 分组后保留组内原有顺序，使置顶与表格的列排序可以同时生效。
    func pinnedFirst(_ ordered: [DeviceApp]) -> [DeviceApp] {
        guard !pinnedIDs.isEmpty else { return ordered }
        return ordered.filter { pinnedIDs.contains($0.id) } + ordered.filter { !pinnedIDs.contains($0.id) }
    }

    /// 应用清单及设备标识都不写入偏好。
    func togglePin(_ app: DeviceApp) {
        if !pinnedIDs.insert(app.id).inserted { pinnedIDs.remove(app.id) }
        preferences.set(pinnedIDs.sorted(), forKey: Self.pinsKey)
    }

    /// 前台只检测连接变化，退到后台停止探测，恢复时立即核对。
    func monitor() async {
        // 允许用户在访达完成信任后直接切回。只在重新激活时重试失败项。
        await scan(retryUnavailable: true)
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            await scan()
        }
    }

    /// 手动刷新会重试失败的会话，自动探测不反复打扰未解锁设备。
    func scan(force: Bool = false, retryUnavailable: Bool = false) async {
        guard !fileOperationActive else { return }
        defer { scanning = false }
        do {
            let current = try await service.links()
            try Task.checkCancellation()
            guard !fileOperationActive else { return }
            let retrySelected = retryUnavailable && (connectionError != nil || appsError != nil)
            guard force || current != links || (current.isEmpty && connectionError != nil)
                    || retrySelected || (retryUnavailable && !unavailable.isEmpty) else { return }
            let previous = selected
            links = current
            fileLocations.keepConnected(current)
            unavailable.formIntersection(current)
            details = details.filter { key, _ in current.contains { $0.id == key } }
            let next = current.first { $0.id == previous?.id } ?? current.first
            if force || retrySelected || previous != next || next == nil {
                select(next, reload: force || retrySelected)
            } else {
                await loadOtherNames()
            }
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, !fileOperationActive else { return }
            links = []
            fileLocations.keepConnected([])
            unavailable = []
            details = [:]
            select(nil)
            connectionError = error.localizedDescription
        }
    }

    /// 切换时立即清空应用与选择。旧请求即使在断开前完成也不能回填新设备。
    func select(_ link: DeviceLink?, reload: Bool = false) {
        loadTask?.cancel()
        if link != selected || !reload {
            page = .overview
            apps = []
            icons = [:]
            visibleRestrictedIDs = []
        }
        selected = link
        connectionError = nil
        appsError = nil
        loadingApps = link != nil
        guard let link else { return }
        unavailable.remove(link)
        loadTask = Task {
            do {
                let snapshot = try await service.info(link)
                try Task.checkCancellation()
                details[link.id] = snapshot
            } catch {
                guard !Task.isCancelled else { return }
                details[link.id] = nil
                unavailable.insert(link)
                apps = []
                icons = [:]
                page = .overview
                connectionError = error.localizedDescription
                loadingApps = false
                // 当前设备可能仍未信任，其他已连接设备的名称仍应独立显示。
                await loadOtherNames()
                return
            }
            do {
                let result = try await service.apps(link)
                try Task.checkCancellation()
                // 同包名升级时刷新图标，已卸载的应用不继续保留图片。
                let versions = Dictionary(uniqueKeysWithValues: apps.map { ($0.id, $0.version) })
                let unchanged = Set(result.filter { versions[$0.id] == $0.version }.map(\.id))
                icons = icons.filter { unchanged.contains($0.key) }
                apps = result
                if case .sandbox(let id) = page, !availableApps.contains(where: { $0.id == id }) {
                    page = .applications
                }
            } catch {
                guard !Task.isCancelled else { return }
                apps = []
                if case .sandbox = page { page = .applications }
                appsError = error.localizedDescription
            }
            loadingApps = false
            await loadOtherNames()
        }
    }

    /// 先显示选中设备，其他设备的名称迟到时只更新侧栏。
    private func loadOtherNames() async {
        for link in links where link != selected && details[link.id] == nil {
            guard !Task.isCancelled else { return }
            let value = try? await service.info(link)
            guard links.contains(link), link != selected, !Task.isCancelled else { continue }
            details[link.id] = value
            if value == nil { unavailable.insert(link) } else { unavailable.remove(link) }
        }
    }

    /// 可浏览应用用于侧栏，受限应用仅在「全部」列表中对应的行出现后才需要图标。
    func iconRequests(active: Bool) -> [String] {
        guard active, !loadingApps, !fileOperationActive else { return [] }
        let first = availableApps.map(\.id)
        guard page == .applications, !visibleRestrictedIDs.isEmpty else { return first }
        return first + apps.filter { $0.access == .restricted && visibleRestrictedIDs.contains($0.id) }.map(\.id)
    }

    /// 由窗口的可见请求驱动，失活后取消剩余批次，恢复时保留已加载的图片。
    func loadIcons(_ requested: [String], for link: DeviceLink) async {
        guard !requested.isEmpty, selected == link else { return }
        let ids = requested.filter { icons[$0] == nil }
        // 合并表格滚动过程中同一批出现、消失的行，避免短暂掠过就建立设备会话。
        guard !ids.isEmpty else { return }
        try? await Task.sleep(for: .milliseconds(80))
        for start in stride(from: 0, to: ids.count, by: 12) {
            let batch = Array(ids[start...].prefix(12))
            guard !Task.isCancelled, selected == link, let data = try? await service.icons(batch, on: link),
                  !Task.isCancelled, selected == link else { return }
            for (id, value) in data { icons[id] = NSImage(data: value) }
        }
    }
}
