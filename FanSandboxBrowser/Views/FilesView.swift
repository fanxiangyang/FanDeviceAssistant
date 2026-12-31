import QuickLook
import SwiftUI

/// 沙盒与崩溃日志共用文件表格。按需展开子目录，导出时才遍历用户选中的子树。
struct FilesView: View {
    let model: BrowserModel
    let link: DeviceLink
    let source: FileSource

    @State private var tree: FileTree
    @State private var refresh = 0
    @State private var pendingDelete: DeviceFile?
    @State private var actionError: String?
    @State private var operation: Task<Void, Never>?
    @State private var activity = ""
    @State private var preview: URL?
    @State private var previewFolder: URL?
    @State private var exported: [URL] = []
    @State private var progress: ExportProgress?
    @State private var transferID: UUID?
    @State private var promises: [PromisedFile] = []
    @State private var acceptingDrops = false
    @State private var showingFiles = false

    /// 共享文档从授权目录开始，日志优先显示最新报告。
    init(model: BrowserModel, link: DeviceLink, source: FileSource) {
        self.model = model
        self.link = link
        self.source = source
        let position = model.fileLocations[link, source]
        _tree = State(initialValue: FileTree(root: source.root, newestFirst: source == .crashes,
                                             expanded: position.expanded, selection: position.selection,
                                             loadBatches: { path, batch in
            try await model.service.list(path, in: source, on: link, batch: batch)
        }))
    }

    private var chosen: [DeviceFile] {
        tree.selection.isEmpty ? [] : tree.visible.filter { tree.selection.contains($0.path) }
    }

    private var single: DeviceFile? {
        tree.selection.count == 1 ? tree.visible.first { tree.selection.contains($0.path) } : nil
    }

    private var busy: Bool { tree.refreshing || operation != nil }
    private var path: String { single?.parent ?? source.root }

    var body: some View {
        @Bindable var tree = tree
        VStack(spacing: 0) {
            breadcrumbs
            table.overlay { stateView }
            Divider()
            statusBar
        }
        .navigationSubtitle(subtitle)
        .searchable(text: $tree.query, placement: .toolbar, prompt: "搜索已展开的项目")
        .toolbar { actions }
        .onAppear { showingFiles = true }
        .task(id: refresh) {
            if refresh == 0 { await tree.start() } else { await tree.refresh() }
        }
        .onDisappear {
            showingFiles = false
            // 断连时设备列表已清理旧路径，页面退出不能把旧状态写回。
            if model.links.contains(where: { $0.id == link.id }) {
                model.fileLocations[link, source] = .init(expanded: tree.expanded, selection: tree.rememberedSelection)
            }
            operation?.cancel()
            tree.cancelRequests()
            Task { await model.service.endBrowsing(source, on: link) }
            clearPreview()
        }
        .quickLookPreview($preview)
        .onChange(of: preview) { if preview == nil { clearPreview() } }
        .alert("从设备永久删除？", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
               presenting: pendingDelete) { item in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { delete(item) }
        } message: { item in
            Text("\(model.info?.name ?? link.transport) · \(subtitle)\n\(item.path)\n\n删除后无法撤销。文件夹必须为空。")
        }
        .alert("操作失败", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    private var subtitle: String {
        switch source {
        case .application(let app): app.id
        case .crashes: "只读"
        }
    }

    @ToolbarContentBuilder
    private var actions: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button("返回上级", systemImage: "chevron.left") {
                if path != source.root { selectAncestor(path) } else { model.page = .applications }
            }
            .help("返回上级（⌘↑）").keyboardShortcut(.upArrow)
            .disabled(operation != nil || (path == source.root && source == .crashes))
        }
        ToolbarItemGroup {
            Button("打开或预览", systemImage: "eye") {
                if let single { open(single) }
            }
            .help("打开或快速查看（空格）").keyboardShortcut(.space, modifiers: [])
            .disabled(busy || single == nil || single?.kind == .link)
            Button("导出", systemImage: "square.and.arrow.down") { chooseDirectory(chosen) }
                .help("导出到 Mac（⌘D）").keyboardShortcut("d")
                .disabled(busy || chosen.isEmpty || chosen.contains { $0.kind == .link })
            if source != .crashes {
                Button("删除", systemImage: "trash", role: .destructive) { pendingDelete = single }
                    .help("从设备删除（⌘⌫）").keyboardShortcut(.delete)
                    .disabled(busy || single.map(canDelete) != true)
            }
            Button("刷新", systemImage: "arrow.clockwise") { refresh += 1 }
                .help("刷新目录（⌘R）").keyboardShortcut("r").disabled(busy)
        }
    }

    /// 路径栏显示选中项所在目录，点击上级只改变选中项，不重新读取。
    private var breadcrumbs: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 9) {
                switch source {
                case .application(let app):
                    AppIcon(image: model.icons[app.id], size: 23)
                    Button(app.access == .documents ? "Documents" : app.name) { selectAncestor(source.root) }
                case .crashes:
                    Image(systemName: "waveform.path.ecg").foregroundStyle(.orange)
                    Button("崩溃日志") { selectAncestor(source.root) }
                }
                let parts = path.dropFirst(source.root.count).split(separator: "/")
                ForEach(parts.indices, id: \.self) { index in
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                    Button(String(parts[index])) {
                        let base = source.root == "/" ? "" : source.root
                        selectAncestor(base + "/" + parts[...index].joined(separator: "/"))
                    }
                }
            }
            .fontWeight(.medium)
            .buttonStyle(.plain)
            .disabled(operation != nil)
            .padding(.horizontal, 18).frame(height: 47)
        }
        .scrollIndicators(.hidden)
        .defaultScrollAnchor(.trailing, for: .sizeChanges)
    }

    private var table: some View {
        @Bindable var tree = tree
        return Table(of: DeviceFile.self, selection: $tree.selection, sortOrder: $tree.order) {
            TableColumn("名称", value: \.name) { item in
                HStack(spacing: 8) {
                    Image(systemName: symbol(item))
                        .font(.system(size: 15))
                        .foregroundStyle(item.isFolder ? Color.cyan : Color.secondary)
                        .frame(width: 20)
                    Text(item.name).lineLimit(1).truncationMode(.middle).help(item.path)
                    if tree.isLoading(item.path) {
                        ProgressView().controlSize(.mini)
                    } else if let error = tree.errors[item.path] {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            .help(error + " 点击展开可重试。")
                    } else if item.isFolder && tree.isEmpty(item.path) {
                        Text("空").font(.caption).foregroundStyle(.secondary)
                    }
                    if !tree.query.isEmpty && item.parent != source.root {
                        Text(item.parent).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay {
                    if !busy && item.kind != .link {
                        FileDrag(entries: { dragEntries(item) }, open: { open(item) }, write: receive)
                    }
                }
            }.width(min: 165, ideal: 330)
            TableColumn("修改日期", value: \.sortDate) { item in
                Text(item.modified?.formatted(.dateTime.year().month(.twoDigits).day().hour().minute().second()) ?? "—")
                    .monospacedDigit().foregroundStyle(.secondary)
            }.width(min: 148, ideal: 185, max: 230)
            TableColumn("大小", value: \.sortSize) { item in
                Text(item.size.map(formattedSize) ?? "—")
                    .monospacedDigit().foregroundStyle(.secondary)
                    .help(sizeDescription(item))
            }.width(min: 75, ideal: 100, max: 145)
        } rows: {
            if tree.query.isEmpty {
                FileRows(tree: tree, parent: source.root)
            } else {
                ForEach(tree.visible) { TableRow($0) }
            }
        }
        .contextMenu(forSelectionType: String.self) { ids in
            let rows = tree.visible.filter { ids.contains($0.path) }
            if rows.count == 1, let entry = rows.first {
                Button(entry.isFolder ? (tree.expanded.contains(entry.path) ? "折叠" : "展开") : "快速查看") { open(entry) }
                    .disabled(busy || entry.kind == .link)
                if canDelete(entry) {
                    Button("从设备删除…", role: .destructive) { pendingDelete = entry }.disabled(busy)
                }
                Divider()
            }
            if !rows.isEmpty {
                Button("复制相对路径") { copyPaths(rows) }
                Button("导出到 Mac…") { chooseDirectory(rows) }
                    .disabled(busy || rows.contains { $0.kind == .link })
            }
            Button("刷新") { refresh += 1 }.disabled(busy)
        } primaryAction: { ids in
            if ids.count == 1, let item = tree.visible.first(where: { ids.contains($0.path) }) { open(item) }
        }
    }

    @ViewBuilder
    private var stateView: some View {
        if tree.refreshing && tree.visible.isEmpty {
            ProgressView("正在读取目录…")
        } else if let loadError = tree.errors[source.root], tree.children(of: source.root).isEmpty {
            ContentUnavailableView("无法打开目录", systemImage: "folder.badge.questionmark",
                                   description: Text(loadError))
        } else if tree.isEmpty(source.root) {
            ContentUnavailableView("文件夹为空", systemImage: "folder")
        } else if tree.visible.isEmpty {
            ContentUnavailableView.search(text: tree.query)
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            if operation != nil {
                if let progress {
                    transferStatus(progress)
                } else {
                    ProgressView().controlSize(.small)
                    Text(activity)
                    Spacer()
                }
                Button("取消") { operation?.cancel() }.buttonStyle(.borderless)
            } else if !tree.refreshing, !tree.errors.isEmpty, !tree.children(of: source.root).isEmpty {
                Label("部分目录读取失败，已保留原有内容", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).lineLimit(1)
                Spacer()
                Button("重试") { refresh += 1 }.buttonStyle(.borderless)
            } else {
                if tree.refreshing { ProgressView().controlSize(.mini) }
                Text(tree.selection.isEmpty ? "\(tree.visible.count) 个项目" : "已选中 \(tree.selection.count) 个项目")
                Spacer()
                if !exported.isEmpty {
                    Button("已导出 \(exported.count) 项，在访达中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting(exported)
                    }.buttonStyle(.borderless)
                } else if source == .crashes {
                    Label("日志只读", systemImage: "lock")
                } else {
                    Text("双击展开或预览 · 拖到访达或按 ⌘D 导出")
                }
            }
        }
        .font(.callout).foregroundStyle(.secondary)
        .padding(.horizontal, 17).frame(height: 38)
    }

    /// 目录先统计所选子树，空文件没有可用的百分比。
    @ViewBuilder
    private func transferStatus(_ progress: ExportProgress) -> some View {
        if let total = progress.total, total > 0 {
            ProgressView(value: Double(progress.bytes), total: Double(total))
                .progressViewStyle(.linear).frame(minWidth: 45, maxWidth: 160)
            Text("\(formattedSize(progress.bytes)) / \(formattedSize(total))")
                .monospacedDigit().lineLimit(1)
            Spacer(minLength: 0)
            if progress.bytesPerSecond > 0 {
                Text("\(formattedSize(Int64(progress.bytesPerSecond))) / 秒").monospacedDigit().lineLimit(1)
            }
        } else {
            ProgressView().controlSize(.small)
            Text(progress.bytes > 0 ? "已传输 \(formattedSize(progress.bytes))" : "正在准备导出…")
            Spacer()
        }
    }

    /// 以沙盒或日志区为基准，保留共享应用的 Documents 前缀。
    private func copyPaths(_ rows: [DeviceFile]) {
        let paths = rows.map { String($0.path.dropFirst()) }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths, forType: .string)
    }

    /// 读取未完成的父目录可能还有回包，避免删除完成后被旧快照覆盖。
    private func canDelete(_ file: DeviceFile) -> Bool {
        !tree.isLoading(file.parent) && source.canDelete(file)
    }

    /// 搜索结果返回树形展示后选中原来的上级节点。
    private func selectAncestor(_ folder: String) {
        tree.query = ""
        tree.selection = folder == source.root ? [] : [folder]
    }

    /// 快速查看只读取选中的文件。为大型文件保留显式导出入口。
    private func open(_ item: DeviceFile) {
        guard !busy, item.kind != .link else { return }
        if item.isFolder {
            if tree.query.isEmpty {
                Task { await tree.toggle(item) }
            } else {
                tree.query = ""
                tree.selection = [item.path]
                tree.setExpanded(true, for: item)
            }
            return
        }
        guard let size = item.size, size <= 32 * 1024 * 1024 else {
            actionError = "快速查看支持 32 MB 以内的文件，请先导出到 Mac。"
            return
        }
        perform("正在准备预览…") {
            clearPreview()
            let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            do {
                let files = try await model.service.export([item], in: source, on: link, to: directory)
                try Task.checkCancellation()
                guard var file = files.first else { throw BrowserError("未获取到预览文件。") }
                // 诊断文件未必安装了对应的 Quick Look 扩展，仅对临时副本添加文本扩展名。
                if ["ips", "crash", "log"].contains(file.pathExtension.lowercased()) {
                    let text = file.appendingPathExtension("txt")
                    try FileManager.default.moveItem(at: file, to: text)
                    file = text
                }
                previewFolder = directory
                preview = file
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }
    }

    /// 只清理预览创建的私有临时目录，不触碰用户主动导出的副本。
    private func clearPreview() {
        preview = nil
        if let previewFolder { try? FileManager.default.removeItem(at: previewFolder) }
        previewFolder = nil
    }

    private func chooseDirectory(_ selected: [DeviceFile]) {
        let entries = tree.exportRoots(selected)
        guard !entries.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "导出到此处"
        panel.message = "将 \(entries.count) 个项目导出到 Mac，同名项目会自动编号。"
        guard panel.runModal() == .OK, let directory = panel.url, model.selected == link else { return }
        perform("正在导出 \(entries.count) 个项目…") {
            exported = try await export(entries, to: directory)
        }
    }

    /// 从未选中的行起拖时仅导出这一项，不连带之前选中的其他文件。
    private func dragEntries(_ item: DeviceFile) -> [DeviceFile] {
        guard !busy else { return [] }
        let rows = tree.selection.contains(item.path) ? chosen : [item]
        guard !rows.contains(where: { $0.kind == .link }) else { return [] }
        return tree.exportRoots(rows)
    }

    /// 访达按项目请求写入。逐项兑现同次拖动，取消时通知剩余接收方，已成功交付的文件保留。
    private func receive(_ request: PromisedFile) {
        guard showingFiles, model.selected == link, acceptingDrops || !busy else {
            request.finish(CocoaError(.userCancelled))
            return
        }
        promises.append(request)
        guard !acceptingDrops else { return }
        acceptingDrops = true
        perform("正在拖放导出…") {
            defer {
                acceptingDrops = false
                let pending = promises
                promises.removeAll()
                for file in pending { file.finish(CocoaError(.userCancelled)) }
            }
            while !promises.isEmpty {
                try Task.checkCancellation()
                let file = promises.removeFirst()
                do {
                    let saved = try await export([file.item], to: file.destination.deletingLastPathComponent(),
                                                 promisedURL: file.destination)
                    exported.append(contentsOf: saved)
                    file.finish(nil)
                } catch {
                    file.finish(error)
                    throw error
                }
            }
        }
    }

    /// 进度回调可能晚于上一项完成，不能让它更新下一项的进度条。
    private func export(_ entries: [DeviceFile], to directory: URL, promisedURL: URL? = nil) async throws -> [URL] {
        let id = UUID()
        transferID = id
        defer { transferID = nil; progress = nil }
        return try await model.service.export(entries, in: source, on: link, to: directory, promisedURL: promisedURL) { value in
            Task { @MainActor in
                if transferID == id { progress = value }
            }
        }
    }

    /// 确认框捕获的是发起删除时的快照，不从当前选择再次推断目标。
    private func delete(_ item: DeviceFile) {
        guard model.selected == link, canDelete(item), !busy else { return }
        perform("正在删除…") {
            try await model.service.delete(item, in: source, on: link)
            tree.selection.removeAll()
            tree.remove(item)
        }
    }

    /// 同一个页面内只允许一个文件操作，退出页面时取消未完成的传输。
    private func perform(_ title: String, action: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        model.fileOperationActive = true
        activity = title
        exported = []
        operation = Task {
            defer {
                operation = nil
                model.fileOperationActive = false
            }
            do { try await action() }
            catch is CancellationError {}
            catch { actionError = error.localizedDescription }
        }
    }

    /// 保留两位小数，避免不同的小文件在系统默认取整后看起来一样大。
    private func formattedSize(_ bytes: Int64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(bytes)
        var index = 0
        while value >= 1000 && index < units.count - 1 {
            value /= 1000
            index += 1
        }
        return value.formatted(.number.precision(.fractionLength(0...2))) + " " + units[index]
    }

    /// 目录大小沿用设备返回的目录项字节数，无需递归扫描子树。
    private func sizeDescription(_ item: DeviceFile) -> String {
        guard let size = item.size else { return "大小不可用" }
        let bytes = size.formatted() + " 字节"
        return item.isFolder ? "目录项自身占用 " + bytes + "，不含子文件总量" : bytes
    }

    /// 只按扩展名分类，不额外请求文件内容。
    private func symbol(_ item: DeviceFile) -> String {
        if item.isFolder { return "folder.fill" }
        if item.kind == .link { return "link" }
        switch (item.name as NSString).pathExtension.lowercased() {
        case "ips", "crash", "log": return "doc.text.magnifyingglass"
        case "png", "jpg", "jpeg", "heic", "gif": return "photo"
        case "plist", "json", "xml": return "curlybraces"
        case "db", "sqlite", "sqlite3": return "cylinder"
        case "zip", "gz": return "doc.zipper"
        default: return "doc"
        }
    }
}

/// 递归声明原生表格行，让系统负责缩进、展开箭头和键盘导航。
private struct FileRows: TableRowContent {
    typealias TableRowValue = DeviceFile
    let tree: FileTree
    let parent: String

    @TableRowBuilder<DeviceFile>
    var tableRowBody: some TableRowContent<DeviceFile> {
        ForEach(tree.children(of: parent)) { item in
            if item.isFolder && !tree.isEmpty(item.path) {
                DisclosureTableRow(item, isExpanded: Binding(
                    get: { tree.expanded.contains(item.path) },
                    set: { _ = tree.setExpanded($0, for: item) }
                )) {
                    FileRows(tree: tree, parent: item.path)
                }
            } else {
                TableRow(item)
            }
        }
    }
}
