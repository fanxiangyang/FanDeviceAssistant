import AppKit
import Testing
@testable import FanDeviceAssistant

/// 安装服务应按单个包名严格核对，所有回包和应用均为合成数据。
struct AppInstallationTests {
    private let id = "example.app"

    private func app(_ id: String, name: String = "应用", build: String = "1", size: Int = 0) throws -> DeviceApp {
        try #require(DeviceApp(id: id, attributes: ["ApplicationType": "User", "CFBundleDisplayName": name,
                                                    "CFBundleShortVersionString": "1.0", "CFBundleVersion": build,
                                                    "DynamicDiskUsage": size]))
    }

    /// 缺少结果、另一应用、系统应用和已卸载但保留数据的占位项均不能视作新装。
    @Test func lookupOnlyExpectedUserApp() throws {
        let values = ["ApplicationType": "User", "CFBundleIdentifier": id]
        let result = try MobileDevice.lookupResult(["LookupResult": [id: values]], id: id)
        #expect(result?.id == id)
        #expect(try MobileDevice.lookupResult(["LookupResult": [:]], id: id) == nil)
        let rejected: [[String: Any]] = [
            [:], ["LookupResult": ["other": values]], ["LookupResult": [id: values, "other": values]],
            ["LookupResult": [id: ["ApplicationType": "User", "CFBundleIdentifier": "other"]]],
            ["LookupResult": [id: ["ApplicationType": "System", "CFBundleIdentifier": id]]],
            ["LookupResult": [id: ["ApplicationType": "User", "CFBundleIdentifier": id, "IsPlaceholder": true]]]
        ]
        for response in rejected {
            #expect(throws: BrowserError.self) { try MobileDevice.lookupResult(response, id: id) }
        }
    }

    /// 即使百分比到达 100，也必须等到单独的完成回包。混合错误和完成时错误优先。
    @Test func completionRequiresExplicitSuccess() throws {
        var values: [Double] = []
        for percent in [-1, 0, 39, 100, 101] {
            let complete = try MobileDevice.isComplete(["Status": "Installing", "PercentComplete": percent]) {
                values.append($0)
            }
            #expect(!complete)
        }
        #expect(values == [0, 0.39, 1])
        #expect(try MobileDevice.isComplete(["Status": "Complete"]) { _ in })
        #expect(throws: BrowserError.self) { try MobileDevice.isComplete([:]) { _ in } }
        do {
            _ = try MobileDevice.isComplete(["Status": "Complete", "Error": "ApplicationVerificationFailed",
                                              "ErrorDescription": "private-details"]) { _ in }
            Issue.record("错误回包不应被认定成功")
        } catch {
            #expect(error.localizedDescription.contains("签名"))
            #expect(!error.localizedDescription.contains("private-details"))
        }
    }

    /// 允许文档大小在确认时变化，拒绝其他构建、同名应用或已不存在的应用。
    @Test func checkUninstallTarget() throws {
        let change = AppChange.uninstall(try app(id))
        try change.validate(app(id, size: 12))
        #expect(throws: BrowserError.self) { try change.validate(nil) }
        #expect(throws: BrowserError.self) { try change.validate(app("other")) }
        #expect(throws: BrowserError.self) { try change.validate(app(id, build: "2")) }
    }

    /// 确认窗口只能从已就绪的应用页进入，换机、初次读取或其他任务进行时都不应启动。
    @MainActor @Test func managementRequiresActiveDevice() async {
        let model = BrowserModel()
        let link = DeviceLink(id: "first", wired: true)
        model.selected = link
        model.page = .applications
        model.details[link.id] = DeviceInfo(name: "测试", model: "iPhone", productType: nil, version: nil,
                                           build: nil, serial: nil, modelNumber: nil, architecture: nil,
                                           battery: nil, charging: false, capacity: nil, available: nil)
        #expect(!model.canManageApps(on: link))
        await model.catalog.load { [] }
        #expect(model.canManageApps(on: link))
        #expect(!model.canManageApps(on: DeviceLink(id: "other", wired: true)))
        #expect(!model.canManageApps(on: DeviceLink(id: link.id, wired: false)))
        await model.catalog.load(force: true) {
            #expect(!model.canManageApps(on: link))
            return []
        }
        model.fileOperationActive = true
        #expect(!model.canManageApps(on: link))
        model.fileOperationActive = false
        model.page = .overview
        #expect(!model.canManageApps(on: link))
    }

    /// 即使两台设备都有相同包名，也只移除操作目标的图标和旧路径。
    @MainActor @Test func updateOnlyTarget() async throws {
        let model = BrowserModel()
        let link = DeviceLink(id: "test", wired: true), other = DeviceLink(id: "other", wired: true)
        let original = try app(id, name: "A"), second = try app("second", name: "B")
        let replacement = try app(id, name: "C", build: "2")
        let firstList = model.catalog(for: link), otherList = model.catalog(for: other)
        let image = NSImage(size: NSSize(width: 2, height: 2))
        for device in [link, other] {
            let catalog = model.catalog(for: device)
            await catalog.load { [original, second] }
            catalog.icons = [original.id: image, second.id: image]
            model.fileLocations[device, .application(original)] = .init(expanded: ["/tmp"])
        }
        firstList.update(id, with: replacement)
        #expect(firstList.items == [second, replacement])
        #expect(firstList.icons.count == 1 && firstList.icons[second.id] === image)
        model.didApply(.uninstall(replacement), on: link, installed: nil)
        #expect(firstList.items == [second])
        #expect(model.fileLocations[link, .application(original)].expanded.isEmpty)
        #expect(otherList.items == [original, second])
        #expect(otherList.icons.count == 2)
        #expect(model.fileLocations[other, .application(original)].expanded == ["/tmp"])
        await firstList.load { Issue.record("不应触发全量读取"); return [] }
    }
}
