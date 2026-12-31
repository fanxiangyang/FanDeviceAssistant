import Foundation
import Testing
@testable import FanDeviceAssistant

/// 通过合成目录树验证展开与缓存，不依赖设备连接。
@MainActor
struct FileTreeTests {
    private func item(_ path: String, _ kind: DeviceFile.Kind = .folder) -> DeviceFile {
        DeviceFile(path: path, kind: kind, size: nil, modified: nil)
    }

    /// 折叠只隐藏当前分支，重新打开时保留后代的展开状态和已读内容。
    @Test func independentBranches() async {
        let a = item("/A"), b = item("/B"), child = item("/A/sub")
        let first = item("/A/sub/a.txt", .file), second = item("/B/b.txt", .file)
        let contents = ["/": [a, b], a.path: [child], child.path: [first], b.path: [second]]
        var reads: [String] = []
        let tree = FileTree(root: "/") { path in
            reads.append(path)
            return contents[path] ?? []
        }
        await tree.start()
        #expect(reads == ["/"])
        await tree.toggle(a)
        await tree.toggle(child)
        await tree.toggle(b)
        #expect(tree.visibleItems() == [a, child, first, b, second])
        await tree.toggle(a)
        #expect(tree.visibleItems() == [a, b, second])
        await tree.toggle(a)
        #expect(tree.visibleItems() == [a, child, first, b, second])
        #expect(reads == ["/", a.path, child.path, b.path])
    }

    /// 空目录也是有效缓存，不能与尚未读取混淆。
    @Test func emptyFolderIsCached() async {
        let folder = item("/Documents/empty")
        var reads = 0
        let tree = FileTree(root: "/Documents") { path in
            if path == "/Documents" { return [folder] }
            reads += 1
            return []
        }
        await tree.start()
        await tree.toggle(folder)
        await tree.toggle(folder)
        await tree.toggle(folder)
        #expect(reads == 1)
        #expect(tree.children(of: folder.path).isEmpty)
    }

    /// 读取失败后收起出错分支，再次点击应重新请求并清除错误。
    @Test func retryFailedBranch() async {
        let folder = item("/A"), file = item("/A/log", .file)
        var attempts = 0
        let tree = FileTree(root: "/") { path in
            if path == "/" { return [folder] }
            attempts += 1
            if attempts == 1 { throw BrowserError("读取中断") }
            return [file]
        }
        await tree.start()
        await tree.toggle(folder)
        #expect(!tree.expanded.contains(folder.path))
        #expect(tree.errors[folder.path] != nil)
        await tree.toggle(folder)
        #expect(attempts == 2)
        #expect(tree.errors[folder.path] == nil)
        #expect(tree.visibleItems() == [folder, file])
    }

    /// 刷新保留仍存在的展开分支，消失的目录及其子项不能继续出现在缓存中。
    @Test func refreshPrunesMissingBranch() async {
        let a = item("/A"), b = item("/B"), old = item("/A/old", .file), new = item("/B/new", .file)
        var contents = ["/": [a, b], a.path: [old], b.path: [item("/B/before", .file)]]
        let tree = FileTree(root: "/") { contents[$0] ?? [] }
        await tree.start()
        await tree.toggle(a)
        await tree.toggle(b)
        contents = ["/": [b], b.path: [new]]
        await tree.refresh()
        #expect(!tree.expanded.contains(a.path))
        #expect(tree.children(of: a.path).isEmpty)
        #expect(tree.visibleItems() == [b, new])
    }

    /// 删除从父目录缓存移除项目，不影响名称前缀相同的文件夹。
    @Test func removeInvalidatesCachedItems() async {
        let a = item("/A"), ab = item("/AB"), file = item("/A/data", .file)
        let contents = ["/": [a, ab], a.path: [file]]
        let tree = FileTree(root: "/") { contents[$0] ?? [] }
        await tree.start()
        await tree.toggle(a)
        tree.remove(file)
        #expect(tree.children(of: a.path).isEmpty)
        tree.remove(a)
        #expect(!tree.expanded.contains(a.path))
        #expect(tree.children(of: "/") == [ab])
        #expect(tree.visibleItems() == [ab])
    }

    /// 父子同时选中只导出最高一级，折叠后不能再操作已隐藏的文件。
    @Test func selectionFollowsVisibility() async {
        let folder = item("/Documents/A"), nested = item("/Documents/A/sub")
        let child = item("/Documents/A/sub/data.bin", .file), other = item("/Documents/AB", .file)
        let contents = ["/Documents": [folder, other], folder.path: [nested], nested.path: [child]]
        let tree = FileTree(root: "/Documents") { contents[$0] ?? [] }
        await tree.start()
        await tree.toggle(folder)
        await tree.toggle(nested)
        tree.selection = [folder.path, child.path, other.path]
        #expect(tree.exportRoots([folder, child, other]) == [folder, other])
        await tree.toggle(folder)
        #expect(tree.selection == [folder.path, other.path])
        tree.query = "bin"
        #expect(tree.selection.isEmpty)
        #expect(tree.visible.isEmpty)
        tree.query = ""
        await tree.toggle(folder)
        tree.query = "bin"
        #expect(tree.visible == [child])
    }

    /// 一个目录展开请求尚未完成时快速收起和重开，不能重复发送读取请求。
    @Test func mergePendingReads() async {
        let folder = item("/one"), file = item("/one/file", .file)
        var count = 0
        let tree = FileTree(root: "/") { path in
            if path == "/" { return [folder] }
            count += 1
            return [file]
        }
        await tree.start()
        tree.setExpanded(true, for: folder)
        tree.setExpanded(false, for: folder)
        await tree.toggle(folder)
        #expect(count == 1)
        #expect(tree.visible == [folder, file])
    }

    /// 以状态变化而非固定延时推进模拟的设备读取，超时时仍释放待完成的读取。
    private func waitUntil(_ ready: () -> Bool) async {
        let timeout = ContinuousClock.now + .seconds(3)
        while !ready() && .now < timeout { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(ready())
    }

    /// 首批可见，后续只追加；最终按最后一次表头选择排序，不遗漏回调未覆盖的尾部。
    @Test func progressiveRootAndOrderChanges() async {
        let first = DeviceFile(path: "/log12", kind: .file, size: 1, modified: nil)
        let second = DeviceFile(path: "/log2", kind: .file, size: 2, modified: nil)
        let folder = item("/tmp")
        let gate = AsyncStream<Void>.makeStream()
        let tree = FileTree(root: "/") { _, batch in
            batch([first])
            batch([second])
            for await _ in gate.stream {}
            return [first, second, folder]
        }
        let read = Task { await tree.start() }
        await waitUntil { tree.visible.count == 2 }
        #expect(tree.visible == [first, second])
        #expect(tree.isPartial("/"))
        tree.order = [KeyPathComparator(\.sortSize)]
        tree.order = [KeyPathComparator(\.sortSize, order: .reverse)]
        gate.continuation.finish()
        await read.value
        #expect(!tree.isPartial("/"))
        #expect(tree.visible == [second, first, folder])

        tree.order = [KeyPathComparator(\.sortDate)]
        tree.order = [KeyPathComparator(\.name, comparator: .localizedStandard)]
        await tree.sorting?.value
        #expect(tree.visible == [folder, second, first])
    }

    /// 收起后才收到首批时不能把隐藏子项插到父行后面；读取失败也不能缓存半个目录。
    @Test func collapseBeforeFirstBatchAndRetry() async {
        let folder = item("/A"), file = item("/A/log", .file)
        let gate = AsyncStream<Void>.makeStream()
        var attempt = 0
        let tree = FileTree(root: "/") { path, batch in
            if path == "/" { return [folder] }
            attempt += 1
            if attempt == 1 {
                batch([file])
                for await _ in gate.stream {}
                throw BrowserError("中断")
            }
            return []
        }
        await tree.start()
        let read = tree.setExpanded(true, for: folder)
        tree.setExpanded(false, for: folder)
        await waitUntil { tree.isPartial(folder.path) }
        #expect(tree.visible == [folder])
        tree.setExpanded(true, for: folder)
        #expect(tree.visible == [folder, file])
        gate.continuation.finish()
        await read?.value
        #expect(tree.visible == [folder])
        #expect(!tree.isPartial(folder.path))
        #expect(tree.errors[folder.path] != nil)
        await tree.toggle(folder)
        #expect(attempt == 2)
        #expect(tree.isEmpty(folder.path))
    }

    /// 再次打开时从根逐层核实。断线和子目录读取失败保留路径，不向设备请求已经消失的分支。
    @Test func restorePositionAndRetryFailedBranch() async {
        let folder = item("/A"), child = item("/A/sub"), file = item("/A/sub/log", .file)
        let contents = ["/": [folder], folder.path: [child], child.path: [file]]
        var failed: String? = "/"
        var reads: [String] = []
        let tree = FileTree(root: "/", expanded: [folder.path, child.path, "/AB"],
                            selection: [folder.path, file.path, "/AB/removed"]) { path, _ in
            reads.append(path)
            if path == failed { throw BrowserError("读取失败") }
            return contents[path] ?? []
        }
        await tree.start()
        #expect(tree.errors["/"] != nil)
        #expect(tree.selection.isEmpty)
        #expect(tree.rememberedSelection.contains(file.path))
        failed = folder.path
        await tree.refresh()
        #expect(tree.visible == [folder])
        #expect(tree.expanded == [folder.path, child.path])
        #expect(tree.selection == [folder.path])
        #expect(tree.rememberedSelection == [folder.path, file.path])
        #expect(tree.errors[folder.path] != nil)
        failed = nil
        await tree.toggle(folder)
        await tree.toggle(folder)
        #expect(tree.visible == [folder, child, file])
        #expect(tree.errors.isEmpty)
        #expect(tree.selection == [folder.path, file.path])
        #expect(!reads.contains("/AB"))
    }

    /// 刷新成功的分支独立更新，失败分支及其选择原样保留。恢复连接后只清理已消失的选择。
    @Test func failedRefreshPreservesOldTreeAndSelection() async {
        let a = item("/A"), child = item("/A/old", .file), keep = item("/keep", .file)
        let removed = item("/AB", .file)
        var contents = ["/": [a, removed, keep], a.path: [child]]
        var failed: String?
        let tree = FileTree(root: "/") { path in
            if path == failed { throw BrowserError("读取失败") }
            return contents[path] ?? []
        }
        await tree.start()
        await tree.toggle(a)
        tree.selection = [child.path, keep.path, removed.path]
        let before = tree.visible
        failed = "/"
        await tree.refresh()
        #expect(tree.visible == before)
        #expect(tree.errors["/"] != nil)
        #expect(tree.selection.count == 3)

        contents = ["/": [a, keep]]
        failed = a.path
        await tree.refresh()
        #expect(tree.visible == [a, child, keep])
        #expect(tree.selection == [child.path, keep.path])
        #expect(tree.errors[a.path] != nil)

        failed = nil
        await tree.refresh()
        #expect(tree.visible == [a, keep])
        #expect(tree.selection == [keep.path])
        #expect(tree.expanded == [a.path])
        #expect(tree.errors.isEmpty)
    }

    /// 页面退出后到达的回调与完整结果都不能覆盖后续请求。
    @Test func cancelledBatchesCannotReplaceNewRead() async {
        let stale = item("/old"), fresh = item("/new")
        let gate = AsyncStream<Void>.makeStream()
        var attempt = 0
        let tree = FileTree(root: "/") { _, batch in
            attempt += 1
            if attempt == 1 {
                batch([stale])
                for await _ in gate.stream {}
                batch([stale])
                return [stale]
            }
            return [fresh]
        }
        let read = Task { await tree.start() }
        await waitUntil { tree.isPartial("/") }
        tree.cancelRequests()
        await tree.start()
        gate.continuation.finish()
        await read.value
        #expect(tree.visible == [fresh])
        #expect(!tree.isLoading("/"))
        #expect(tree.errors.isEmpty)
    }
}
