import Foundation
import Testing
@testable import FanDeviceAssistant

/// 使用本地应用资源和合成属性，不连接或修改设备。
struct FanDeviceAssistantTests {
    /// 访达按原始包名识别应用，菜单和窗口应使用同一份本地化名称。
    @Test func localizedAppNames() {
        let bundle = Bundle.main
        #expect(bundle.infoDictionary?["CFBundleDisplayName"] as? String == bundle.bundleURL.deletingPathExtension().lastPathComponent)
        for (language, name) in [("zh-Hans", "超凡设备助手"), ("zh-Hant", "超凡设备助手"), ("en", "FanDevice")] {
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                let actual = bundle.localizedString(forKey: key, value: nil, table: "InfoPlist",
                                                    localizations: [Locale.Language(identifier: language)])
                #expect(actual == name)
            }
        }
    }

    /// 仅保留用户应用，缺少可验证授权的应用默认受限。
    @Test func applicationAccess() throws {
        let id = "example.test"
        #expect(DeviceApp(id: id, attributes: ["ApplicationType": "System"]) == nil)
        var attributes: [String: Any] = ["ApplicationType": "User"]
        #expect(DeviceApp(id: id, attributes: attributes)?.access == .restricted)
        attributes["SignerIdentity"] = "Apple Development: Example"
        #expect(DeviceApp(id: id, attributes: attributes)?.access == .container)
        attributes["Entitlements"] = ["get-task-allow": false]
        #expect(DeviceApp(id: id, attributes: attributes)?.access == .restricted)
        attributes["UIFileSharingEnabled"] = true
        #expect(DeviceApp(id: id, attributes: attributes)?.access == .documents)
        attributes["Entitlements"] = ["get-task-allow": true]
        #expect(DeviceApp(id: id, attributes: attributes)?.access == .container)
    }

    /// 共享访问不能通过相同路径前缀、相对目录或 C 字符串截断扩大范围。
    @Test func sharedPaths() throws {
        let app = try #require(DeviceApp(id: "example.shared", attributes: [
            "ApplicationType": "User", "UIFileSharingEnabled": true
        ]))
        let source = FileSource.application(app)
        #expect(source.root == "/Documents")
        #expect(source.contains("/Documents/普通 文件.txt"))
        for path in ["", "/", "/Library", "/Documents2", "Documents/a", "/Documents/..",
                     "/Documents/./a", "/Documents//b", "/Documents/a\0b", "/Documents/"] {
            #expect(!source.contains(path))
        }
    }

    /// 删除必须属于某个受支持的应用，且不能选中系统目录、链接或日志文件。
    @Test func deletionBoundaries() throws {
        let container = try #require(DeviceApp(id: "example.dev", attributes: [
            "ApplicationType": "User", "Entitlements": ["get-task-allow": true]
        ]))
        let shared = try #require(DeviceApp(id: "example.shared", attributes: [
            "ApplicationType": "User", "UIFileSharingEnabled": true
        ]))
        let restricted = try #require(DeviceApp(id: "example.restricted", attributes: ["ApplicationType": "User"]))
        let source = FileSource.application(container)
        for path in ["/", "/Documents", "/tmp", "/SystemData", "/Library", "/../outside"] {
            #expect(!source.canDelete(DeviceFile(path: path, kind: .folder, size: nil, modified: nil)))
        }
        let regular = DeviceFile(path: "/Library/file.txt", kind: .file, size: 17, modified: nil)
        #expect(source.canDelete(regular))
        #expect(!source.canDelete(DeviceFile(path: "/tmp/link", kind: .link, size: nil, modified: nil)))
        #expect(!FileSource.application(shared).canDelete(regular))
        #expect(!FileSource.application(restricted).canDelete(regular))
        #expect(!FileSource.crashes.canDelete(regular))
    }

    /// 区分已扣除预留的当前可用量与其他容量字段，防止误报和重复扣减。
    @Test func availableDiskSpace() {
        var disk: [String: Any] = [
            "TotalDiskCapacity": 128_000_000_000,
            "TotalDataAvailable": 97_000_000_000,
            "AmountDataAvailable": 19_250_000_000,
            "AmountDataReserved": 210_000_000
        ]
        #expect(MobileDevice.availableBytes(in: disk) == 19_250_000_000)
        disk["AmountDataAvailable"] = 0
        #expect(MobileDevice.availableBytes(in: disk) == 0)
        disk["AmountDataAvailable"] = nil
        #expect(MobileDevice.availableBytes(in: disk) == nil)
    }

    /// 对不一致的存储读数隐藏进度，避免显示负容量或越界比例。
    @Test func storageLimits() {
        func freeFraction(capacity: Int64?, available: Int64?) -> Double? {
            DeviceInfo(name: "Example", model: "iPad", productType: nil, version: nil, build: nil,
                       serial: nil, modelNumber: nil, architecture: nil, battery: nil, charging: false,
                       capacity: capacity, available: available).freeFraction
        }
        #expect(freeFraction(capacity: nil, available: 50) == nil)
        #expect(freeFraction(capacity: 0, available: 0) == nil)
        #expect(freeFraction(capacity: 128, available: nil) == nil)
        #expect(freeFraction(capacity: 128, available: -1) == nil)
        #expect(freeFraction(capacity: 128, available: 129) == nil)
        #expect(freeFraction(capacity: 128, available: 0) == 0)
        #expect(freeFraction(capacity: 128, available: 32) == 0.25)
        #expect(freeFraction(capacity: 128, available: 128) == 1)
    }
}
