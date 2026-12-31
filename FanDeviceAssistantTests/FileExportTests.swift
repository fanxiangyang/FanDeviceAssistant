import XCTest
@testable import FanDeviceAssistant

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
        } download: { _, url, _ in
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
            }, download: { _, _, _ in XCTFail("不应下载") }))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), [])
    }

    /// 后续文件传输中断时，前面的完整文件也要留在临时区统一回收。
    func testInterruptedBatchCleansUp() throws {
        let output = try destination()
        for error: Error in [CancellationError(), CocoaError(.fileReadUnknown)] {
            XCTAssertThrowsError(try FileExport.save([item("a"), item("b")], to: output, list: { _ in [] }) {
                entry, url, _ in
                try Data([1]).write(to: url)
                if entry.name == "b" { throw error }
            })
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), [])
        }
    }

    /// 所选子树只列一次，进度按文件内容累计，目录和文件在移动后仍保留各自的修改时间。
    func testBatchProgressAndModificationDates() throws {
        let output = try destination()
        let folder = DeviceFile(path: "/A", kind: .folder, size: 4096, modified: Date(timeIntervalSince1970: 1_700_000_000))
        let child = DeviceFile(path: "/A/log", kind: .file, size: 3, modified: Date(timeIntervalSince1970: 1_700_000_010))
        let other = DeviceFile(path: "/B", kind: .file, size: 2, modified: nil)
        var reads: [String] = []
        var events: [ExportProgress] = []
        let saved = try FileExport.save([folder, other], to: output, progress: { events.append($0) }) { path in
            reads.append(path)
            return [child]
        } download: { file, url, didWrite in
            let size = try XCTUnwrap(file.size)
            try Data(count: Int(size)).write(to: url)
            didWrite(1)
            didWrite(size - 1)
        }

        XCTAssertEqual(reads, [folder.path])
        XCTAssertNil(events.first?.total)
        XCTAssertTrue(events.contains { $0.bytes == 0 && $0.total == 5 })
        XCTAssertEqual(events.last?.bytes, 5)
        XCTAssertEqual(events.last?.total, 5)
        XCTAssertTrue(events.allSatisfy { $0.bytesPerSecond.isFinite && $0.bytesPerSecond >= 0 })
        let directory = try XCTUnwrap(saved.first)
        let file = directory.appending(component: child.name)
        XCTAssertEqual(try directory.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, folder.modified)
        XCTAssertEqual(try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, child.modified)
    }

    /// 即使字节已经全部写入，传输结束前的校验失败也不能报告交付完成。
    func testWriteFailureDoesNotReportCompletion() throws {
        let output = try destination()
        let file = DeviceFile(path: "/log", kind: .file, size: 2, modified: nil)
        var events: [ExportProgress] = []
        XCTAssertThrowsError(try FileExport.save([file], to: output, progress: { events.append($0) }, list: { _ in [] }) {
            _, url, didWrite in
            try Data([1, 2]).write(to: url)
            didWrite(2)
            throw CocoaError(.fileReadUnknown)
        })
        XCTAssertEqual(events.first?.total, 2)
        XCTAssertFalse(events.contains { $0.bytes == 2 })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), [])
    }

    /// 拖放按接收方指定的名称交付。再次写入同一路径不能覆盖或产生编号副本。
    func testPromisedURLIsExactAndExclusive() throws {
        let output = try destination()
        let promised = output.appending(component: "指定名称.txt")
        func save(_ byte: UInt8) throws -> [URL] {
            try FileExport.save([item("/source")], to: output, promisedURL: promised, list: { _ in [] }) {
                _, url, _ in try Data([byte]).write(to: url)
            }
        }
        XCTAssertEqual(try save(1), [promised])
        XCTAssertThrowsError(try save(2)) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteFileExists)
        }
        XCTAssertEqual(try Data(contentsOf: promised), Data([1]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), [promised.lastPathComponent])
    }

    /// 接收方给出的 URL 越过目标目录或对应多个项目时，在读取设备前拒绝。
    func testPromisedURLRequiresOneItemInDestination() throws {
        let output = try destination()
        let other = try destination()
        let file = item("/source")
        let requests = [([file], other.appending(component: "file")), ([file, item("/another")], output.appending(component: "file"))]
        for (entries, url) in requests {
            XCTAssertThrowsError(try FileExport.save(entries, to: output, promisedURL: url, list: { _ in [] }) {
                _, _, _ in XCTFail("目标不符合拖放约定时不应读取文件")
            })
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: other.path), [])
    }
}
