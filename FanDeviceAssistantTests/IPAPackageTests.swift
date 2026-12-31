import XCTest
@testable import FanDeviceAssistant

/// 使用系统 zip 构造临时测试包，不读取真实应用或连接设备。
final class IPAPackageTests: XCTestCase {
    private let main = "Payload/示例 App.app/Info.plist"

    /// 每次生成独立的 ZIP，兼顾非 ASCII 路径以及真实的压缩、目录条目。
    private func archive(_ files: [String: Data]) throws -> URL {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appending(component: UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        for (path, data) in files {
            let file = folder.appending(path: path)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        let zip = Process()
        zip.currentDirectoryURL = folder
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-q", "-r", "Example.ipa", "Payload"]
        try zip.run()
        zip.waitUntilExit()
        XCTAssertEqual(zip.terminationStatus, 0)
        return folder.appending(component: "Example.ipa")
    }

    private func plist(_ values: [String: String], format: PropertyListSerialization.PropertyListFormat = .binary) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: values, format: format, options: 0)
    }

    /// 主应用的清单应优先于内嵌应用，覆盖原件不能改变待安装内容，释放时只清理临时副本。
    func testSnapshotAndLifetime() async throws {
        let info = try plist(["CFBundleIdentifier": "com.example.My-App", "CFBundlePackageType": "APPL",
                              "CFBundleDisplayName": "测试", "CFBundleName": "Fallback",
                              "CFBundleShortVersionString": "1.2.0", "CFBundleVersion": "45"])
        let source = try archive([main: info, "Payload/示例 App.app/Watch/小组件.app/Info.plist": Data([1])])
        let original = try Data(contentsOf: source)
        var package: IPAPackage? = try IPAPackage(source: source)
        let snapshot = try XCTUnwrap(package?.url)
        XCTAssertEqual(package?.id, "com.example.My-App")
        XCTAssertEqual(package?.name, "测试")
        XCTAssertEqual(package?.version, "1.2.0")
        XCTAssertEqual(package?.build, "45")
        XCTAssertEqual(package?.size, Int64(original.count))
        try Data([2]).write(to: source)
        XCTAssertEqual(try Data(contentsOf: snapshot), original)
        package = nil
        let directory = snapshot.deletingLastPathComponent().path
        let deadline = ContinuousClock.now + .seconds(2)
        while FileManager.default.fileExists(atPath: directory), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory))
        XCTAssertEqual(try Data(contentsOf: source), Data([2]))
    }

    /// 确认后即便换成相同长度的文件，也必须在写出第一块前失败。
    func testRejectSameLengthReplacement() throws {
        let package = try IPAPackage(source: archive([main: plist(["CFBundleIdentifier": "com.example.app"])]))
        try Data(repeating: 0, count: Int(package.size)).write(to: package.url, options: .atomic)
        var upload = IPAUpload(url: package.url, size: package.size)
        XCTAssertThrowsError(try upload.transfer(expected: package.identity, progress: { _ in }) { _ in
            XCTFail("不允许传输被替换的文件")
        })
        XCTAssertEqual(upload.written, 0)
    }

    /// XML 清单同样受支持，不把伪造的换行和文字方向带入确认框。
    func testXMLAndSafeLabels() throws {
        let info = try plist(["CFBundleIdentifier": "com.example.test", "CFBundleName": "Test",
                              "CFBundleDisplayName": "假标题\n包名", "CFBundleShortVersionString": "\u{202E}123",
                              "CFBundleVersion": "42"], format: .xml)
        let package = try IPAPackage(source: archive([main: info]))
        XCTAssertEqual(package.name, "Test")
        XCTAssertEqual(package.version, "42")
    }

    /// 新装时发现已有应用、升级时原应用丢失，都必须回到确认流程。回读失败不沿用旧权限。
    @MainActor
    func testConfirmAndReconcileInstall() async throws {
        let id = "com.example.app"
        let package = try IPAPackage(source: archive([main: plist(["CFBundleIdentifier": id, "CFBundleVersion": "2"])]))
        let original = try XCTUnwrap(DeviceApp(id: id, attributes: ["ApplicationType": "User", "UIFileSharingEnabled": true]))
        let install = AppChange.install(package, replacing: nil)
        try install.validate(nil)
        XCTAssertThrowsError(try install.validate(original))
        let upgrade = AppChange.install(package, replacing: original)
        try upgrade.validate(original)
        XCTAssertThrowsError(try upgrade.validate(nil))

        let model = BrowserModel()
        let link = DeviceLink(id: "test", wired: true)
        let list = model.catalog(for: link)
        await list.load { [original] }
        model.didApply(upgrade, on: link, installed: nil)
        XCTAssertEqual(list.items?.first?.version, "2")
        XCTAssertEqual(list.items?.first?.access, .restricted)
        let updated = try XCTUnwrap(DeviceApp(id: id, attributes: ["ApplicationType": "User", "CFBundleVersion": "2",
                                                                  "UIFileSharingEnabled": true]))
        model.didApply(install, on: link, installed: updated)
        XCTAssertEqual(list.items, [updated])
    }

    /// 不接受多个顶层应用、仅内嵌清单、无效包名或压缩后很小的超限元数据。
    func testRejectsInvalidManifests() throws {
        let valid = try plist(["CFBundleIdentifier": "com.example.test"])
        let invalid: [[String: Data]] = [
            [main: valid, "Payload/Other.app/Info.plist": valid],
            [main: valid, "Payload/Other.app/file": Data([1])],
            ["Payload/Example.app/PlugIns/Helper.appex/Info.plist": valid],
            [main: try plist(["CFBundleIdentifier": "com.example\nother.id"])],
            [main: try plist(["CFBundleIdentifier": "com..example"])],
            [main: Data([1, 2, 3])],
            [main: try plist(["CFBundleIdentifier": "com.example.test", "padding": String(repeating: "a", count: 4 * 1024 * 1024)])]
        ]
        for files in invalid {
            let source = try archive(files)
            XCTAssertThrowsError(try IPAPackage(source: source))
        }
    }

    /// ZIP 尾部损坏时，即便前面的本地文件头仍能解出 plist 也不应进入确认环节。
    func testRejectsDamagedArchiveAndLink() throws {
        let source = try archive([main: plist(["CFBundleIdentifier": "com.example.test"])])
        let link = source.deletingLastPathComponent().appending(component: "Link.ipa")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        XCTAssertThrowsError(try IPAPackage(source: link))
        let truncated = try Data(contentsOf: source).dropLast(20)
        try truncated.write(to: source)
        XCTAssertThrowsError(try IPAPackage(source: source))
    }
}
