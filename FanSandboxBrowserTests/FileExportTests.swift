import XCTest
@testable import FanSandboxBrowser

/// 只使用临时目录和构造的设备条目，覆盖传输错误与本地文件保护。
final class FileExportTests: XCTestCase {
    /// 每次测试单独清理，避免断言失败后留下文件。
    private func destination() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func item(_ path: String, _ kind: DeviceFile.Kind = .file) -> DeviceFile {
        DeviceFile(path: path, kind: kind, size: nil, modified: nil)
    }

    /// 已存在的普通文件及失效链接都要保留，目录内的空目录也要导出。
    func testSelectionAndNameCollisions() throws {
        let output = try destination()
        let existing = output.appending(component: "日志.txt")
        let link = output.appending(component: "日志 2.txt")
        try Data([1]).write(to: existing)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "missing")

        let result = try FileExport.save([item("/日志.txt"), item("/数据", .folder)], to: output) {
            switch $0 {
            case "/数据": return [self.item("/数据/info"), self.item("/数据/empty", .folder)]
            case "/数据/empty": return []
            default: XCTFail("访问了未选目录"); return []
            }
        } download: { _, url in
            try Data([2]).write(to: url, options: .withoutOverwriting)
        }

        XCTAssertEqual(result.map(\.lastPathComponent), ["日志 3.txt", "数据"])
        XCTAssertEqual(try Data(contentsOf: existing), Data([1]))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), "missing")
        XCTAssertEqual(try Data(contentsOf: result[0]), Data([2]))
        XCTAssertEqual(try Data(contentsOf: result[1].appending(component: "info")), Data([2]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: result[1].path + "/empty"), [])
    }

    /// 非法设备路径和链接不能触发实际下载。
    func testRejectsUnsafeEntries() throws {
        let output = try destination()
        let invalid = [item(""), item("/"), item("/.."), item("a/../b"), item("/a//b"),
                       item("a/./b"), item("a\0b"), item("/link", .link), item("/safe", .folder)]
        for entry in invalid {
            XCTAssertThrowsError(try FileExport.save([entry], to: output, list: { _ in
                [self.item("/other/file")]
            }, download: { _, _ in XCTFail("不应下载") }))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), [])
    }

    /// 后续文件传输中断时，前面的完整文件也要留在临时区统一回收。
    func testInterruptedBatchCleansUp() throws {
        let output = try destination()
        for error: Error in [CancellationError(), CocoaError(.fileReadUnknown)] {
            XCTAssertThrowsError(try FileExport.save([item("a"), item("b")], to: output, list: { _ in [] }) {
                entry, url in
                try Data([1]).write(to: url)
                if entry.name == "b" { throw error }
            })
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), [])
        }
    }
}
