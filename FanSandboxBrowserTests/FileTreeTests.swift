import Testing
@testable import FanSandboxBrowser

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
}
