import Foundation
import Observation

/// 一个设备文件页的目录快照。只读展开过的目录，收起时保留子树和下级的展开状态。
@MainActor @Observable
final class FileTree {
    private typealias Snapshot = [String: [DeviceFile]]
    private typealias Order = [KeyPathComparator<DeviceFile>]

    let root: String
    private let loadBatches: (String, @escaping @Sendable ([DeviceFile]) -> Void) async throws -> [DeviceFile]
    private var directories: Snapshot = [:] {
        didSet { revision &+= 1 }
    }
    private var partial: Snapshot = [:]
    private var requests: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private(set) var sorting: Task<Void, Never>?
    private(set) var expanded: Set<String>
    private(set) var errors: [String: String] = [:]
    private(set) var visible: [DeviceFile] = []
    var refreshing: Bool { requests[root] != nil }

    // 初次恢复失败时不让未核实的路径参与操作，保留到下次刷新再核实。
    private var pendingSelection: Set<String>
    var rememberedSelection: Set<String> { selection.union(pendingSelection) }
    var selection: Set<String> = [] {
        didSet {
            if !selection.isEmpty && !selection.isSubset(of: oldValue) { pendingSelection.removeAll() }
        }
    }
    var query = "" {
        didSet {
            pendingSelection.removeAll()
            selection.removeAll()
            updateVisible()
        }
    }
    var order: [KeyPathComparator<DeviceFile>] {
        didSet {
            if oldValue != order { reorder() }
        }
    }

    /// 不提供中途回调的读取端也使用同一套缓存、刷新和取消逻辑。
    convenience init(root: String, newestFirst: Bool = false, load: @escaping (String) async throws -> [DeviceFile]) {
        self.init(root: root, newestFirst: newestFirst) { path, _ in try await load(path) }
    }

    /// 由页面提供已绑定设备和应用的读取操作。记忆中的路径只有经父目录逐层确认才会被请求。
    init(root: String, newestFirst: Bool = false, expanded: Set<String> = [], selection: Set<String> = [],
         loadBatches: @escaping (String, @escaping @Sendable ([DeviceFile]) -> Void) async throws -> [DeviceFile]) {
        self.root = root
        self.loadBatches = loadBatches
        self.expanded = expanded
        self.pendingSelection = selection
        order = newestFirst ? [KeyPathComparator(\.sortDate, order: .reverse)]
                            : [KeyPathComparator(\.name, comparator: .localizedStandard)]
    }

    func children(of path: String) -> [DeviceFile] { partial[path] ?? directories[path] ?? [] }
    func isLoading(_ path: String) -> Bool { requests[path] != nil || isPartial(path) }
    func isPartial(_ path: String) -> Bool { partial[path] != nil }
    func isEmpty(_ path: String) -> Bool { directories[path]?.isEmpty == true }

    /// 目录独立排序。大目录在比较过程中响应取消，名称列仍优先展示文件夹。
    @concurrent private static func sorted(_ snapshot: Snapshot, by order: Order) async throws -> Snapshot {
        let foldersFirst = order.first?.keyPath == \DeviceFile.name
        var comparisons = 0
        return try snapshot.mapValues { entries in
            try Task.checkCancellation()
            return try entries.sorted { a, b in
                comparisons += 1
                if comparisons.isMultiple(of: 512) { try Task.checkCancellation() }
                if foldersFirst && a.isFolder != b.isFolder { return a.isFolder }
                return order.compare(a, b) == .orderedAscending
            }
        }
    }

    /// 读取中切换了表头时沿用刚读到的数据，按最新排序重算，不重复访问设备。
    private func sorted(_ snapshot: Snapshot) async throws -> Snapshot {
        while true {
            let requested = order
            let result = try await Self.sorted(snapshot, by: requested)
            try Task.checkCancellation()
            if requested == order { return result }
        }
    }

    /// 后台排序期间可能恰好完成展开或删除，禁止用过期快照覆盖新内容。
    private func reorder() {
        sorting?.cancel()
        guard !directories.isEmpty else { return }
        sorting = Task {
            while !Task.isCancelled {
                let before = revision
                guard let result = try? await sorted(directories) else { return }
                guard before == revision else { continue }
                directories = result
                updateVisible()
                return
            }
        }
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

    /// 回调只入队增量，保持设备交付顺序。分批展示与有效缓存分开，最后一批以完整返回值为准。
    private func read(_ path: String, progressively: Bool) async throws -> [DeviceFile] {
        guard progressively else { return try await loadBatches(path) { _ in } }
        let (stream, continuation) = AsyncStream<[DeviceFile]>.makeStream()
        let reader = Task {
            defer { continuation.finish() }
            try Task.checkCancellation()
            return try await loadBatches(path) { continuation.yield($0) }
        }
        return try await withTaskCancellationHandler {
            for await batch in stream where !batch.isEmpty {
                try Task.checkCancellation()
                let last = partial[path]?.last?.path ?? path
                partial[path, default: []].append(contentsOf: batch)
                guard path == root || expanded.contains(path) else { continue }
                if !query.isEmpty {
                    updateVisible()
                } else if path == root || visible.last?.path == last {
                    visible.append(contentsOf: batch)
                } else if let index = visible.firstIndex(where: { $0.path == last }) {
                    // 收起后锚点不再可见，只保留批次，重新展开时一起显示。
                    visible.insert(contentsOf: batch, at: index + 1)
                }
            }
            try Task.checkCancellation()
            return try await reader.value
        } onCancel: {
            reader.cancel()
        }
    }

    /// 展开状态同步反馈给原生表格。正在读取的分支反复开合也只发出一次请求。
    @discardableResult
    func setExpanded(_ value: Bool, for item: DeviceFile) -> Task<Void, Never>? {
        guard item.isFolder, !refreshing, !isLoading(item.parent) else { return nil }
        let path = item.path
        if !value {
            expanded.remove(path)
            updateVisible()
            return nil
        }
        expanded.insert(path)
        // 刷新失败的分支可能仍挂着多层旧内容或待恢复的路径，重试时一起核实。
        if errors[path] != nil && (directories[path] != nil || !pendingSelection.isEmpty
                                   || expanded.contains(where: { $0.hasPrefix(path + "/") })) {
            return beginRefresh()
        }
        if directories[path] != nil || requests[path] != nil {
            updateVisible()
            return requests[path]
        }
        errors[path] = nil
        let request = Task {
            do {
                let entries = try await read(path, progressively: true)
                directories[path] = try await sorted([path: entries])[path]
            } catch {
                // 若已由刷新或退出清理，不能再触碰相同路径的新请求。
                guard !Task.isCancelled || requests[path]?.isCancelled == true else { return }
                expanded.remove(path)
                if !Task.isCancelled { errors[path] = error.localizedDescription }
            }
            partial[path] = nil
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

    /// 外部任务取消时，同时停止正在执行的设备读取。
    func refresh() async {
        guard let request = beginRefresh() else { return }
        await withTaskCancellationHandler {
            await request.value
        } onCancel: {
            request.cancel()
        }
    }

    /// 同步登记刷新和手动重试，页面立即退出时也能取消，旧请求不能清理后续批次。
    private func beginRefresh() -> Task<Void, Never>? {
        guard !refreshing, !Task.isCancelled else { return nil }
        cancelRequests()
        let request = Task {
            await refreshSnapshot()
            guard !Task.isCancelled || requests[root]?.isCancelled == true else { return }
            requests[root] = nil
            partial.removeAll()
            updateVisible()
        }
        requests[root] = request
        return request
    }

    /// 首次逐层恢复，手动刷新只重读仍展开的分支。子目录读取失败只保留对应旧子树。
    private func refreshSnapshot() async {
        let first = directories[root] == nil
        var next: Snapshot = [:]
        var failures: [String: String] = [:]
        var queue = [root]
        var index = 0
        while index < queue.count {
            guard !Task.isCancelled else { return }
            let path = queue[index]
            index += 1
            do {
                let entries = try await read(path, progressively: first)
                try Task.checkCancellation()
                next[path] = entries
                for item in entries where item.isFolder && expanded.contains(item.path) {
                    queue.append(item.path)
                }
                if first && index < queue.count {
                    partial[path] = entries
                    updateVisible()
                }
            } catch {
                guard !Task.isCancelled else { return }
                partial[path] = nil
                failures[path] = error.localizedDescription
            }
        }

        // 按目录分隔符匹配，读取 /A 失败不能保留已经消失的 /AB。
        func unverified(_ path: String) -> Bool {
            failures.keys.contains { $0 == root || path.hasPrefix($0 + "/") }
        }
        for (path, entries) in directories where failures[path] != nil || unverified(path) { next[path] = entries }
        guard let result = try? await sorted(next) else { return }
        directories = result
        expanded = expanded.filter { next[$0] != nil || failures[$0] != nil || unverified($0) }
        errors = failures
        // 父目录已确认失败分支本身存在，仅其后代还未核实。
        let pending = pendingSelection
        selection.formUnion(pending.filter { !unverified($0) })
        pendingSelection = pending.filter(unverified)
    }

    /// 只在设备已确认删除后移除对应缓存。可删除的目录必须为空。
    func remove(_ item: DeviceFile) {
        directories[item.parent]?.removeAll { $0.path == item.path }
        directories[item.path] = nil
        requests.removeValue(forKey: item.path)?.cancel()
        partial[item.path] = nil
        errors[item.path] = nil
        expanded.remove(item.path)
        updateVisible()
    }

    /// 页面退出或手动刷新时，旧任务不能再回填新列表。
    func cancelRequests() {
        sorting?.cancel()
        requests.values.forEach { $0.cancel() }
        requests.removeAll()
        if !partial.isEmpty {
            partial.removeAll()
            updateVisible()
        }
    }
}
