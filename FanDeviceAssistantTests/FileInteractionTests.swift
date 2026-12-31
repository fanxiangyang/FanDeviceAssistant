import AppKit
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import FanDeviceAssistant

/// 验证在不同连接间切换与拖放请求的边界，不需要访达窗口或真机。
@MainActor
struct FileInteractionTests {
    /// 只在相同设备、包名和授权根下还原。断连清除路径，连接方式改变不丢失。
    @Test func locationsRespectAccess() throws {
        let locations = FileLocations()
        let phone = DeviceLink(id: "first", wired: true)
        let other = DeviceLink(id: "second", wired: true)
        let wireless = DeviceLink(id: phone.id, wired: false)
        let shared = try #require(DeviceApp(id: "app", attributes: [
            "ApplicationType": "User", "UIFileSharingEnabled": true
        ]))
        let debug = try #require(DeviceApp(id: shared.id, attributes: [
            "ApplicationType": "User", "Entitlements": ["get-task-allow": true]
        ]))
        let second = try #require(DeviceApp(id: "another", attributes: [
            "ApplicationType": "User", "UIFileSharingEnabled": true
        ]))
        let scope = FileSource.application(shared)
        locations[phone, scope] = .init(expanded: ["/Documents/log"], selection: ["/Documents/log/test"])
        #expect(locations[phone, .application(debug)].expanded.isEmpty)
        #expect(locations[phone, .application(second)].expanded.isEmpty)
        #expect(locations[phone, .crashes].expanded.isEmpty)
        #expect(locations[other, scope].selection.isEmpty)
        locations.keepConnected([wireless, other])
        #expect(locations[wireless, scope].selection == ["/Documents/log/test"])
        locations.keepConnected([other])
        #expect(locations[phone, scope].expanded.isEmpty)
    }

    /// 创建拖动与查询名称不应读取设备。接收方指定的实际文件名可能与原名不同。
    @Test func promisesWaitForDestination() async throws {
        for kind in [DeviceFile.Kind.file, .folder] {
            let file = DeviceFile(path: "/Documents/Example", kind: kind, size: 0, modified: nil)
            var received: PromisedFile?
            let provider = FilePromise(item: file) { received = $0 }.provider()
            let delegate = try #require(provider.delegate)
            #expect(delegate.filePromiseProvider(provider, fileNameForType: provider.fileType) == "Example")
            #expect(UTType(provider.fileType)?.conforms(to: file.isFolder ? .directory : .data) == true)
            #expect(received == nil)
            let url = URL.temporaryDirectory.appending(component: "Example 2")
            let finished = Mutex(false)
            delegate.filePromiseProvider(provider, writePromiseTo: url) { error in
                #expect(error == nil)
                finished.withLock { $0 = true }
            }
            let deadline = ContinuousClock.now + .seconds(1)
            while received == nil && ContinuousClock.now < deadline { await Task.yield() }
            #expect(received?.item == file)
            #expect(received?.destination == url)
            #expect(!finished.withLock { $0 })
            received?.finish(nil)
            #expect(finished.withLock { $0 })
        }
    }
}
