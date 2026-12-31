import Foundation
import Observation

/// 一个设备文件页的目录快照。只读展开过的目录，收起时保留子树和下级的展开状态。
@MainActor @Observable
final class FileTree {
    let root: String
    private let load: (String) async throws -> [DeviceFile]
    private var directories: [String: [DeviceFile]] = [:]
    private var requests: [String: Task<Void, Never>] = [:]
    private(set) var expanded: Set<String> = []
    private(set) var errors: [String: String] = [:]
    private(set) var refreshing = false
    private(set) var visible: [DeviceFile] = []
    var selection: Set<String> = []
    var query = "" {
        didSet {
            selection.removeAll()
            updateVisible()
        }
    }
    var order: [KeyPathComparator<DeviceFile>] {
        didSet {
            for path in Array(directories.keys) { directories[path] = sorted(children(of: path)) }
            updateVisible()
        }
    }

    /// 由页面提供已绑定设备和应用的读取操作，避免跨来源复用目录。
    init(root: String, newestFirst: Bool = false, load: @escaping (String) async throws -> [DeviceFile]) {
        self.root = root
        self.load = load
        order = newestFirst ? [KeyPathComparator(\.sortDate, order: .reverse)]
                            : [KeyPathComparator(\.name, comparator: .localizedStandard)]
    }

    func children(of path: String) -> [DeviceFile] { directories[path] ?? [] }
    func isLoading(_ path: String) -> Bool { requests[path] != nil }
    func isEmpty(_ path: String) -> Bool { directories[path]?.isEmpty == true }

    /// 每个目录各自排序，不能把子项按日期或大小排到其他父项下。
    private func sorted(_ entries: [DeviceFile]) -> [DeviceFile] {
        let result = entries.sorted(using: order)
        guard order.first?.keyPath == \DeviceFile.name else { return result }
        return result.filter(\.isFolder) + result.filter { !$0.isFolder }
    }

    /// 让查找、计数和选中项只覆盖实际展开的目录，搜索不触发设备请求。
    func visibleItems() -> [DeviceFile] {
        var result: [DeviceFile] = []
        func append(_ path: String) {
            for item in children(of: path) {
                result.append(item)
                if item.isFolder && expanded.contains(item.path) { append(item.path) }
            }
        }
        append(root)
        return result
    }

    private func updateVisible() {
        let rows = visibleItems()
        visible = query.isEmpty ? rows : rows.filter { $0.name.localizedStandardContains(query) }
        if !selection.isEmpty { selection.formIntersection(visible.lazy.map(\.path)) }
    }

    /// 同时选中目录和它的子项时只导出一次，避免在目标目录额外生成一份副本。
    func exportRoots(_ entries: [DeviceFile]) -> [DeviceFile] {
        let folders = Set(entries.filter(\.isFolder).map(\.path))
        guard !folders.isEmpty else { return entries }
        return entries.filter { item in
            var parent = item.parent
            while parent != root && parent != "/" && !parent.isEmpty {
                if folders.contains(parent) { return false }
                parent = (parent as NSString).deletingLastPathComponent
            }
            return true
        }
    }

    func start() async {
        guard directories[root] == nil else { return }
        await refresh()
    }

    /// 展开状态同步反馈给原生表格。正在读取的分支反复开合也只发出一次请求。
    @discardableResult
    func setExpanded(_ value: Bool, for item: DeviceFile) -> Task<Void, Never>? {
        guard item.isFolder, !refreshing else { return nil }
        let path = item.path
        if !value {
            expanded.remove(path)
            updateVisible()
            return nil
        }
        expanded.insert(path)
        if directories[path] != nil {
            updateVisible()
            return nil
        }
        if let request = requests[path] { return request }
        errors[path] = nil
        let request = Task {
            do {
                let entries = try await load(path)
                try Task.checkCancellation()
                directories[path] = sorted(entries)
            } catch {
                guard !Task.isCancelled else { return }
                expanded.remove(path)
                errors[path] = error.localizedDescription
            }
            requests[path] = nil
            updateVisible()
        }
        requests[path] = request
        return request
    }

    /// 双击或空格与行首展开按钮共用同一份状态。
    func toggle(_ item: DeviceFile) async {
        await setExpanded(!expanded.contains(item.path), for: item)?.value
    }

    /// 刷新先构建新的快照，完成前保留原列表。只重读仍然展开且父目录仍存在的分支。
    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        cancelRequests()
        var next: [String: [DeviceFile]] = [:]
        var failures: [String: String] = [:]
        var queue = [root]
        var index = 0
        while index < queue.count {
            let path = queue[index]
            index += 1
            do {
                let entries = try await load(path)
                try Task.checkCancellation()
                next[path] = entries
                for item in entries where item.isFolder && expanded.contains(item.path) {
                    queue.append(item.path)
                }
            } catch {
                guard !Task.isCancelled else { return }
                failures[path] = error.localizedDescription
            }
        }
        directories = next.mapValues(sorted)
        expanded.formIntersection(next.keys)
        errors = failures
        selection.removeAll()
        updateVisible()
    }

    /// 只在设备已确认删除后移除对应缓存。可删除的目录必须为空。
    func remove(_ item: DeviceFile) {
        directories[item.parent]?.removeAll { $0.path == item.path }
        directories[item.path] = nil
        requests.removeValue(forKey: item.path)?.cancel()
        errors[item.path] = nil
        expanded.remove(item.path)
        updateVisible()
    }

    /// 页面退出或手动刷新时，旧任务不能再回填新列表。
    func cancelRequests() {
        requests.values.forEach { $0.cancel() }
        requests.removeAll()
    }
}
