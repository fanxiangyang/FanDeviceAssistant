import XCTest

/// 实际启动原生窗口，仅检查只读导航，允许机器没有连接设备。
final class FanSandboxBrowserUITests: XCTestCase {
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
