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

/// 一台设备在本次运行中的应用快照。空列表也是成功结果，只有 nil 需要首次读取。
@MainActor @Observable
final class ApplicationCatalog {
    private(set) var items: [DeviceApp]?
    private(set) var error: String?
    private(set) var generation = 0
    var icons: [String: NSImage] = [:]
    private var request: Task<Void, Never>?
    var loading: Bool { request != nil }

    /// 设备已确认操作完成，只替换这个包并按默认名称顺序插回。同版本覆盖也可能更换图标。
    func update(_ id: String, with app: DeviceApp?) {
        guard var rows = items, !loading, app == nil || app?.id == id else { return }
        rows.removeAll { $0.id == id }
        if let app {
            let index = rows.firstIndex { $0.name.localizedStandardCompare(app.name) == .orderedDescending }
            rows.insert(app, at: index ?? rows.endIndex)
        }
        icons[id] = nil
        items = rows
        generation += 1
    }

    /// 查询属于设备而非页面。快速切换时复用进行中的请求，失败保留上一次成功的快照。
    func load(force: Bool = false, read: @escaping @MainActor () async throws -> [DeviceApp]) async {
        if let request { return await request.value }
        guard force || items == nil else { return }
        error = nil
        let task = Task {
            defer { request = nil }
            do {
                let result = try await read()
                let versions = Dictionary(uniqueKeysWithValues: (items ?? []).map { ($0.id, $0.version) })
                let unchanged = Set(result.filter { versions[$0.id] == $0.version }.map(\.id))
                icons = icons.filter { unchanged.contains($0.key) }
                items = result
                generation += 1
            } catch {
                self.error = error.localizedDescription
            }
        }
        request = task
        await task.value
    }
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
    // 断连只移除页面引用，重连通过会话校验后才重新显示。USB 和 Wi-Fi 共用同一份清单。
    @ObservationIgnored private var catalogs: [String: ApplicationCatalog] = [:]
    private(set) var catalog = ApplicationCatalog()
    var apps: [DeviceApp] { catalog.items ?? [] }
    var icons: [String: NSImage] { catalog.icons }
    var visibleRestrictedIDs: Set<String> = []
    var scanning = true
    var loadingApps: Bool { catalog.loading }
    var fileOperationActive = false
    var connectionError: String?
    var appsError: String? { catalog.error }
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

    /// 锁定已完成首次加载的目标，避免安装期间换机或让旧的全量刷新覆盖本次结果。
    func canManageApps(on link: DeviceLink) -> Bool {
        selected == link && info != nil && page == .applications && catalog.items != nil
            && !loadingApps && !fileOperationActive
    }

    /// 与确认时的设备绑定。已安装但回读失败时只显示 IPA 的基本信息，等待手动刷新恢复真实权限。
    func didApply(_ change: AppChange, on link: DeviceLink, installed: DeviceApp?) {
        let list = catalog(for: link)
        fileLocations.forget(change.id, on: link)
        switch change {
        case .install(let package, _):
            let app = installed ?? DeviceApp(id: package.id, attributes: [
                "ApplicationType": "User", "CFBundleDisplayName": package.name,
                "CFBundleShortVersionString": package.version, "CFBundleVersion": package.build ?? package.version
            ])
            list.update(change.id, with: app)
        case .uninstall:
            list.update(change.id, with: nil)
        }
    }

    /// 设备标识仅作内存键。同一台手机更换连接方式后继续复用已完成及进行中的查询。
    func catalog(for link: DeviceLink) -> ApplicationCatalog {
        if let existing = catalogs[link.id] { return existing }
        let list = ApplicationCatalog()
        catalogs[link.id] = list
        return list
    }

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
            let retrySelected = retryUnavailable && (connectionError != nil || (catalog.items == nil && appsError != nil))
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

    /// 切换设备时恢复已验证设备的清单。重连或上一次连接失败时，先重新校验设备会话。
    func select(_ link: DeviceLink?, reload: Bool = false) {
        if let link, selected == link, !reload, connectionError == nil, appsError == nil {
            page = .overview
            return
        }
        loadTask?.cancel()
        if link != selected || !reload {
            page = .overview
            visibleRestrictedIDs = []
        }
        selected = link
        connectionError = nil
        catalog = link.flatMap { details[$0.id] == nil ? nil : catalog(for: $0) } ?? ApplicationCatalog()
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
                catalog = ApplicationCatalog()
                page = .overview
                connectionError = error.localizedDescription
                // 当前设备可能仍未信任，其他已连接设备的名称仍应独立显示。
                await loadOtherNames()
                return
            }
            await loadApplications(on: link)
            guard !Task.isCancelled else { return }
            await loadOtherNames()
        }
    }

    /// 概览刷新、重新激活与重连仅填补首次读取；只有应用页的刷新按钮会强制查询。
    func loadApplications(on link: DeviceLink, force: Bool = false) async {
        guard selected == link, info != nil, !force || (page == .applications && !fileOperationActive) else { return }
        let list = catalog(for: link)
        catalog = list
        await list.load(force: force) { [service] in try await service.apps(link) }
        guard selected == link, list === catalog, !Task.isCancelled else { return }
        if case .sandbox(let id) = page, !availableApps.contains(where: { $0.id == id }) {
            page = .applications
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
        let list = catalog
        let generation = list.generation
        let ids = requested.filter { icons[$0] == nil }
        // 合并表格滚动过程中同一批出现、消失的行，避免短暂掠过就建立设备会话。
        guard !ids.isEmpty else { return }
        try? await Task.sleep(for: .milliseconds(80))
        for start in stride(from: 0, to: ids.count, by: 12) {
            let batch = Array(ids[start...].prefix(12))
            guard !Task.isCancelled, selected == link, list === catalog, generation == list.generation,
                  let data = try? await service.icons(batch, on: link),
                  !Task.isCancelled, generation == list.generation else { return }
            for (id, value) in data { list.icons[id] = NSImage(data: value) }
        }
    }
}
