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
    var links: [DeviceLink] = []
    var selected: DeviceLink?
    var details: [String: DeviceInfo] = [:]
    var page = BrowserPage.overview
    var apps: [DeviceApp] = []
    var icons: [String: NSImage] = [:]
    var scanning = true
    var loadingApps = false
    var fileOperationActive = false
    var connectionError: String?
    var appsError: String?
    private var loadTask: Task<Void, Never>?

    var info: DeviceInfo? { selected.flatMap { details[$0.id] } }
    var availableApps: [DeviceApp] { apps.filter { $0.access != .restricted } }

    /// 前台只检测连接变化，退到后台停止探测，恢复时立即核对。
    func monitor() async {
        repeat {
            await scan()
            try? await Task.sleep(for: .seconds(4))
        } while !Task.isCancelled
    }

    /// 手动刷新会重试失败的会话，自动探测不反复打扰未解锁设备。
    func scan(force: Bool = false) async {
        guard !fileOperationActive else { return }
        defer { scanning = false }
        do {
            let current = try await service.links()
            try Task.checkCancellation()
            guard !fileOperationActive else { return }
            guard force || current != links || (current.isEmpty && connectionError != nil) else { return }
            let previous = selected
            links = current
            details = details.filter { key, _ in current.contains { $0.id == key } }
            let next = current.first { $0.id == previous?.id } ?? current.first
            if force || previous != next || next == nil {
                select(next, reload: force)
            } else {
                await loadOtherNames()
            }
        } catch is CancellationError {
        } catch {
            links = []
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
        }
        selected = link
        connectionError = nil
        appsError = nil
        loadingApps = link != nil
        guard let link else { return }
        loadTask = Task {
            do {
                let snapshot = try await service.info(link)
                try Task.checkCancellation()
                details[link.id] = snapshot
            } catch {
                guard !Task.isCancelled else { return }
                details[link.id] = nil
                apps = []
                icons = [:]
                page = .overview
                connectionError = error.localizedDescription
                loadingApps = false
                return
            }
            do {
                let result = try await service.apps(link)
                try Task.checkCancellation()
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
            await loadIcons(for: link)
        }
    }

    /// 先显示选中设备，其他设备的名称迟到时只更新侧栏。
    private func loadOtherNames() async {
        for link in links where link != selected && details[link.id] == nil {
            guard !Task.isCancelled else { return }
            let value = try? await service.info(link)
            guard links.contains(link), link != selected, !Task.isCancelled else { continue }
            details[link.id] = value
        }
    }

    /// 优先加载能打开的应用。图标服务不可用时保留原生占位图形。
    private func loadIcons(for link: DeviceLink) async {
        let ordered = availableApps + apps.filter { $0.access == .restricted }
        let ids = ordered.map(\.id).filter { icons[$0] == nil }
        for start in stride(from: 0, to: ids.count, by: 12) {
            let batch = Array(ids[start...].prefix(12))
            guard !Task.isCancelled, let data = try? await service.icons(batch, on: link), !Task.isCancelled else { return }
            for (id, value) in data { icons[id] = NSImage(data: value) }
        }
    }
}
