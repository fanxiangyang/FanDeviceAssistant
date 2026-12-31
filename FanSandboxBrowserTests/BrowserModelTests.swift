import Foundation
import Testing
@testable import FanSandboxBrowser

/// 用临时偏好和合成应用验证本机固定顺序与图标请求范围，不建立设备会话。
@MainActor
struct BrowserModelTests {
    /// 构造有共享权限或受限的应用，覆盖同包名在不同设备上的权限差异。
    private func app(_ id: String, shared: Bool = true) throws -> DeviceApp {
        try #require(DeviceApp(id: id, attributes: ["ApplicationType": "User", "UIFileSharingEnabled": shared]))
    }

    /// 固定状态跨窗口保留，置顶不打乱组内排序，也不会赋予受限应用文件访问权限。
    @Test func localPins() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = BrowserModel(preferences: defaults)
        let first = try app("example.first")
        let second = try app("example.second")
        let third = try app("example.third")
        model.apps = [first, second, third]
        model.togglePin(third)
        model.togglePin(second)
        #expect(model.availableApps == [second, third, first])
        #expect(model.pinnedFirst([third, second, first]) == [third, second, first])

        let restored = BrowserModel(preferences: defaults)
        restored.apps = [first, try app(second.id, shared: false), third]
        #expect(restored.availableApps == [third, first])
        #expect(restored.pinnedIDs == [second.id, third.id])
        restored.togglePin(third)
        #expect(restored.availableApps == [first, third])
        let reopened = BrowserModel(preferences: defaults)
        #expect(reopened.pinnedIDs == [second.id])
    }

    /// 仅窗口激活且空闲时请求图标。列表外的受限应用、旧设备残留的标识都不应发起请求。
    @Test func iconDemand() throws {
        let model = BrowserModel()
        let shared = try app("example.shared")
        let visible = try app("example.visible", shared: false)
        let hidden = try app("example.hidden", shared: false)
        model.apps = [visible, hidden, shared]
        model.visibleRestrictedIDs = [visible.id, "example.missing"]
        #expect(model.iconRequests(active: true) == [shared.id])
        model.page = .applications
        #expect(model.iconRequests(active: true) == [shared.id, visible.id])
        #expect(model.iconRequests(active: false).isEmpty)
        model.fileOperationActive = true
        #expect(model.iconRequests(active: true).isEmpty)
        model.fileOperationActive = false
        model.loadingApps = true
        #expect(model.iconRequests(active: true).isEmpty)
        model.loadingApps = false
        #expect(model.iconRequests(active: true) == [shared.id, visible.id])
        model.visibleRestrictedIDs.removeAll()
        #expect(model.iconRequests(active: true) == [shared.id])
    }
}
