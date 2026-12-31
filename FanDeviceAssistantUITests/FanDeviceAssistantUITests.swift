import XCTest

/// 实际启动原生窗口，仅检查只读导航，允许机器没有连接设备。
final class FanDeviceAssistantUITests: XCTestCase {
    /// 不依赖设备连接。连续打开只应有一个关于窗口，关闭后仍可从菜单再次打开。
    @MainActor
    func testAboutWindow() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)"]
        app.launch()
        let main = app.windows["browser"]
        let about = app.windows["about"]
        XCTAssertTrue(main.waitForExistence(timeout: 8))
        XCTAssertFalse(about.exists)

        func openAbout() {
            // 由 XCTest 沿菜单层级展开并点击，避免分两次操作时菜单提前收起。
            app.menuBars.menuBarItems["超凡设备助手"].menuItems["关于超凡设备助手"].click()
            XCTAssertTrue(about.waitForExistence(timeout: 5))
        }
        openAbout()
        XCTAssertTrue(about.staticTexts["版本号"].exists)
        XCTAssertTrue(about.staticTexts["构建号"].exists)
        XCTAssertTrue(about.staticTexts["意见反馈"].exists)
        openAbout()
        XCTAssertEqual(app.windows.matching(identifier: "about").count, 1)
        about.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(about.waitForNonExistence(timeout: 3))
        XCTAssertTrue(main.exists)
        openAbout()
        app.terminate()
        app.launch()
        XCTAssertTrue(main.waitForExistence(timeout: 8))
        XCTAssertFalse(about.exists)
    }

    /// 连接成功时通过快捷键切换应用与概览，无设备时检查引导和刷新入口。
    @MainActor
    func testBrowserWindow() throws {
        let app = XCUIApplication()
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 8))
        XCTAssertTrue(window.buttons["刷新"].waitForExistence(timeout: 5))
        let ready = NSPredicate(format: "label == %@ OR label == %@ OR label == %@ OR value == %@ OR value == %@ OR value == %@",
                                "设备详情", "连接 iPhone 或 iPad", "无法连接设备",
                                "设备详情", "连接 iPhone 或 iPad", "无法连接设备")
        XCTAssertTrue(window.staticTexts.matching(ready).firstMatch.waitForExistence(timeout: 20))
        if window.staticTexts["设备详情"].exists {
            window.typeKey("2", modifierFlags: .command)
            XCTAssertTrue(window.searchFields.firstMatch.waitForExistence(timeout: 5))
            XCTAssertTrue(window.staticTexts["应用管理"].waitForExistence(timeout: 5))
            XCTAssertTrue(window.buttons["安装 IPA…"].waitForExistence(timeout: 5))
            window.typeKey("3", modifierFlags: .command)
            XCTAssertTrue(window.buttons["导出"].waitForExistence(timeout: 5))
            XCTAssertFalse(window.buttons["删除"].exists)
            window.typeKey("1", modifierFlags: .command)
            XCTAssertTrue(window.staticTexts["设备详情"].waitForExistence(timeout: 5))
        }
    }
}
