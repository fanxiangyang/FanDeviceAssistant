import AppKit
import Testing
@testable import FanDeviceAssistant

/// 用临时偏好和合成应用验证本机固定顺序与图标请求范围，不建立设备会话。
@MainActor
struct BrowserModelTests {
    /// 构造有共享权限或受限的应用，覆盖同包名在不同设备上的权限差异。
    private func app(_ id: String, shared: Bool = true, version: String = "1") throws -> DeviceApp {
        try #require(DeviceApp(id: id, attributes: ["ApplicationType": "User", "UIFileSharingEnabled": shared,
                                                    "CFBundleShortVersionString": version]))
    }

    /// 固定状态跨窗口保留，置顶不打乱组内排序，也不会赋予受限应用文件访问权限。
    @Test func localPins() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = BrowserModel(preferences: defaults)
        let first = try app("example.first")
        let second = try app("example.second")
        let third = try app("example.third")
        await model.catalog.load { [first, second, third] }
        model.togglePin(third)
        model.togglePin(second)
        #expect(model.availableApps == [second, third, first])
        #expect(model.pinnedFirst([third, second, first]) == [third, second, first])

        let restored = BrowserModel(preferences: defaults)
        await restored.catalog.load { [first, try app(second.id, shared: false), third] }
        #expect(restored.availableApps == [third, first])
        #expect(restored.pinnedIDs == [second.id, third.id])
        restored.togglePin(third)
        #expect(restored.availableApps == [first, third])
        let reopened = BrowserModel(preferences: defaults)
        #expect(reopened.pinnedIDs == [second.id])
    }

    /// 仅窗口激活且空闲时请求图标。列表外的受限应用、旧设备残留的标识都不应发起请求。
    @Test func iconDemand() async throws {
        let model = BrowserModel()
        let shared = try app("example.shared")
        let visible = try app("example.visible", shared: false)
        let hidden = try app("example.hidden", shared: false)
        await model.catalog.load { [visible, hidden, shared] }
        model.visibleRestrictedIDs = [visible.id, "example.missing"]
        #expect(model.iconRequests(active: true) == [shared.id])
        model.page = .applications
        #expect(model.iconRequests(active: true) == [shared.id, visible.id])
        #expect(model.iconRequests(active: false).isEmpty)
        model.fileOperationActive = true
        #expect(model.iconRequests(active: true).isEmpty)
        model.fileOperationActive = false
        await model.catalog.load(force: true) {
            #expect(model.iconRequests(active: true).isEmpty)
            return [visible, hidden, shared]
        }
        #expect(model.iconRequests(active: true) == [shared.id, visible.id])
        model.visibleRestrictedIDs.removeAll()
        #expect(model.iconRequests(active: true) == [shared.id])
    }

    /// 成功的空清单不能当成尚未读取。切换连接、断开再连都应复用，另一台设备和新进程独立。
    @Test func catalogsSurviveReconnect() async throws {
        let model = BrowserModel()
        let usb = DeviceLink(id: "first", wired: true)
        let wifi = DeviceLink(id: usb.id, wired: false)
        let other = DeviceLink(id: "second", wired: true)
        let entry = try app("example.one")
        var reads = 0
        await model.catalog(for: usb).load { reads += 1; return [] }
        await model.catalog(for: other).load { reads += 1; return [entry] }
        model.select(nil)
        await model.catalog(for: wifi).load { reads += 1; return [entry] }
        #expect(reads == 2)
        #expect(model.catalog(for: wifi).items == [])
        #expect(model.catalog(for: other).items == [entry])
        #expect(BrowserModel().catalog(for: usb).items == nil)
    }

    /// 失败时保留可用清单，普通访问不重试。显式刷新只淘汰已卸载、已升级应用的图标。
    @Test func manualRefreshKeepsPreviousSnapshot() async throws {
        let list = ApplicationCatalog()
        let stable = try app("stable")
        let removing = try app("remove")
        let old = try app("update")
        let new = try app(old.id, version: "2")
        let image = NSImage(size: NSSize(width: 1, height: 1))
        let initial = [stable, removing, old]
        await list.load { initial }
        for entry in initial { list.icons[entry.id] = image }
        await list.load(force: true) { throw BrowserError("暂时断开") }
        #expect(list.error != nil)
        #expect(list.items == initial)
        #expect(list.icons.count == 3)
        await list.load { Issue.record("缓存命中不应重新读取"); return [] }
        await list.load(force: true) {
            #expect(list.items == initial)
            return [stable, new]
        }
        #expect(list.items == [stable, new])
        #expect(list.error == nil)
        #expect(list.icons.count == 1)
        #expect(list.icons[stable.id] === image)
        #expect(list.generation == 2)
    }

    /// 首次失败不缓存为空数组。查询中再次请求只等待同一个任务。
    @Test func mergeConcurrentReads() async throws {
        let list = ApplicationCatalog()
        let entry = try app("example")
        await list.load { throw BrowserError("尚未信任") }
        #expect(list.items == nil)
        let gate = AsyncStream<Void>.makeStream()
        var reads = 0
        let first = Task {
            await list.load {
                reads += 1
                for await _ in gate.stream {}
                return [entry]
            }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while !list.loading && ContinuousClock.now < deadline { await Task.yield() }
        #expect(list.loading)
        let release = Task { gate.continuation.finish() }
        await list.load(force: true) { reads += 1; return [] }
        await first.value
        await release.value
        #expect(reads == 1)
        #expect(list.items == [entry])
        #expect(!list.loading)
    }
}
