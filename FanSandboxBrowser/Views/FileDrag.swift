import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 访达给出最终 URL 后才下载。每个拖拽项都有独立的完成回调。
@MainActor
struct PromisedFile {
    let item: DeviceFile
    let destination: URL
    let finish: @Sendable (Error?) -> Void
}

/// AppKit 的 delegate 是弱引用，由对应的 provider 持有，直到接收方完成请求。
@MainActor
final class FilePromise: NSObject, NSFilePromiseProviderDelegate {
    private let item: DeviceFile
    private let write: (PromisedFile) -> Void

    init(item: DeviceFile, write: @escaping (PromisedFile) -> Void) {
        self.item = item
        self.write = write
    }

    /// 对未知扩展名承诺普通数据，不让扩展名把普通文件误认成目录。
    func provider() -> NSFilePromiseProvider {
        let type = UTType(filenameExtension: (item.name as NSString).pathExtension)
        let fileType = item.isFolder ? UTType.folder : type.flatMap { $0.conforms(to: .data) ? $0 : nil } ?? .data
        let provider = NSFilePromiseProvider(fileType: fileType.identifier, delegate: self)
        provider.userInfo = self
        return provider
    }

    /// 接收方可在后台通过 XPC 询问名称。只读取起拖时捕获的不可变文件信息。
    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        item.name
    }

    /// 只把请求交给界面，耗时的设备读取和写入仍在 DeviceService 上执行。
    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                                         completionHandler: @escaping @Sendable (Error?) -> Void) {
        Task { @MainActor in
            write(PromisedFile(item: item, destination: url, finish: completionHandler))
        }
    }
}

/// 仅将名称列的拖动接到 AppKit 文件承诺，保留 SwiftUI 表格的选择、右键菜单和展开箭头。
struct FileDrag: NSViewRepresentable {
    let entries: () -> [DeviceFile]
    let open: () -> Void
    let write: (PromisedFile) -> Void

    func makeNSView(context: Context) -> Source { Source() }

    func updateNSView(_ view: Source, context: Context) {
        view.drag = self
    }

    /// 拖动来源只允许复制，绝不向手机回写或移动原件。
    final class Source: NSView, NSDraggingSource {
        var drag: FileDrag?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent, event.type == .leftMouseDown,
                  event.modifierFlags.intersection([.control, .command, .shift]).isEmpty else { return nil }
            return super.hitTest(point)
        }

        /// 留下普通点击的 mouseUp 供表格原生选择处理，超过起拖距离才接管。
        override func mouseDown(with event: NSEvent) {
            guard let window, let drag else { return super.mouseDown(with: event) }
            // 两次按下需由同一视图处理，否则原生表格无法识别名称列的双击。
            if event.clickCount == 2 {
                drag.open()
                return
            }
            let start = event.locationInWindow
            while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: .distantFuture,
                                              inMode: .eventTracking, dequeue: false) {
                if next.type == .leftMouseUp { break }
                let point = next.locationInWindow
                if hypot(point.x - start.x, point.y - start.y) >= 4 {
                    let entries = drag.entries()
                    guard !entries.isEmpty else { break }
                    let origin = convert(start, from: nil)
                    let items = entries.map { entry in
                        let provider = FilePromise(item: entry, write: drag.write).provider()
                        let item = NSDraggingItem(pasteboardWriter: provider)
                        let icon = NSWorkspace.shared.icon(for: UTType(provider.fileType) ?? .data)
                        item.setDraggingFrame(NSRect(x: origin.x - 16, y: origin.y - 16, width: 32, height: 32), contents: icon)
                        return item
                    }
                    beginDraggingSession(with: items, event: event, source: self).draggingFormation = .pile
                    return
                }
                _ = window.nextEvent(matching: .leftMouseDragged)
            }
            super.mouseDown(with: event)
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            .copy
        }
    }
}
