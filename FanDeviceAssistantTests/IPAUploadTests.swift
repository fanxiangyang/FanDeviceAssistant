import Foundation
import Testing
@testable import FanDeviceAssistant

/// 只使用本地合成字节和设备属性，不连接手机或向安装服务提交命令。
struct IPAUploadTests {
    /// 每次生成独立路径，测试结束只清理自己创建的临时输入。
    private func withInput(_ data: Data, _ test: (URL) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString + ".ipa")
        try data.write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }
        try test(url)
    }

    /// 传输顺序和尾块长度必须与原包一致，设备校验前不发送 100%。
    @Test func uploadInChunks() throws {
        let bytes = Data(repeating: 19, count: 600_000) + Data([0, 17, 45])
        try withInput(bytes) { url in
            var upload = IPAUpload(url: url, size: Int64(bytes.count))
            var received = Data(), values: [Double] = []
            try upload.transfer(progress: { values.append($0) }) { chunk in
                #expect(chunk.count <= 256 * 1024)
                received.append(chunk)
            }
            #expect(received == bytes)
            #expect(upload.written == Int64(bytes.count))
            #expect(values.first == 0)
            #expect(values.allSatisfy { (0..<1).contains($0) })
            #expect(values == values.sorted())
            #expect(upload.relativePath.hasPrefix("PublicStaging/"))
            #expect(upload.relativePath.hasSuffix(".ipa"))
            #expect(upload.relativePath != IPAUpload(url: url, size: 1).relativePath)
        }
    }

    /// 预期长度错误不允许写入，写入失败的块不计入可清理字节数。
    @Test func inputLengthAndWriteFailure() throws {
        try withInput(Data([0, 1, 2])) { url in
            var upload = IPAUpload(url: url, size: 4)
            #expect(throws: BrowserError.self) {
                try upload.transfer(progress: { _ in }) { _ in Issue.record("长度异常仍然写入") }
            }
            upload = IPAUpload(url: url, size: 3)
            #expect(throws: BrowserError.self) {
                try upload.transfer(progress: { _ in }) { _ in throw BrowserError("设备写入失败") }
            }
            #expect(upload.written == 0)
        }
    }

    /// 如果最后一块写入时本地包仍在增长，不应继续提交安装。
    @Test func rejectChangedFile() throws {
        try withInput(Data([0, 1, 2])) { url in
            var upload = IPAUpload(url: url, size: 3)
            #expect(throws: BrowserError.self) {
                try upload.transfer(progress: { _ in }) { _ in
                    let handle = try FileHandle(forWritingTo: url)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: Data([3]))
                }
            }
        }
    }

    /// 后续块开始前检查取消，不能继续写入第二块。
    @Test func cancelAfterFirstChunk() async throws {
        try await Task {
            try withInput(Data(repeating: 7, count: 400_000)) { url in
                var upload = IPAUpload(url: url, size: 400_000)
                var count = 0
                #expect(throws: CancellationError.self) {
                    try upload.transfer(progress: { _ in }) { _ in
                        count += 1
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                }
                #expect(count == 1)
            }
        }.value
    }

    /// 设备同名替换、符号链接和其他传输的文件都不可清理。
    @Test func cleanupOnlyOwnedFile() throws {
        try withInput(Data([0, 1, 2])) { url in
            var upload = IPAUpload(url: url, size: 3)
            try upload.transfer(progress: { _ in }, write: { _ in })
            func attributes(_ length: Int64, _ kind: DeviceFile.Kind = .file, inode: String = "1",
                            path: String? = nil) -> AFCConnection.Attributes {
                let file = DeviceFile(path: path ?? upload.path, kind: kind, size: length, modified: nil)
                return .init(file: file, birthTime: nil, inode: inode)
            }
            let created = attributes(0), finished = attributes(3)
            #expect(upload.canRemove(finished, created: created, completed: finished))
            #expect(upload.canRemove(finished, created: created, completed: nil))
            #expect(!upload.canRemove(attributes(3, inode: "2"), created: created, completed: nil))
            #expect(!upload.canRemove(attributes(3, .link), created: created, completed: nil))
            #expect(!upload.canRemove(attributes(2), created: created, completed: nil))
            #expect(!upload.canRemove(attributes(3, path: "/PublicStaging/other.ipa"), created: created, completed: nil))
        }
    }
}
