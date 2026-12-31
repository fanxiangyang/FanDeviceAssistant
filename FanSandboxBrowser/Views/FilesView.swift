import QuickLook
import SwiftUI

/// 沙盒与崩溃日志共用文件表格。每次只请求当前目录，导出时才遍历用户选中的子树。
struct FilesView: View {
    let model: BrowserModel
    let link: DeviceLink
    let source: FileSource

    @State private var path: String
    @State private var query = ""
    @State private var items: [DeviceFile] = []
    @State private var visible: [DeviceFile] = []
    @State private var selection = Set<String>()
    @State private var order: [KeyPathComparator<DeviceFile>]
    @State private var loading = true
    @State private var loadError: String?
    @State private var refresh = 0
    @State private var pendingDelete: DeviceFile?
    @State private var actionError: String?
    @State private var operation: Task<Void, Never>?
    @State private var activity = ""
    @State private var preview: URL?
    @State private var previewFolder: URL?
    @State private var exported: [URL] = []

    /// 共享文档从授权目录开始，日志优先显示最新报告。
    init(model: BrowserModel, link: DeviceLink, source: FileSource) {
        self.model = model
        self.link = link
        self.source = source
        _path = State(initialValue: source.root)
        _order = State(initialValue: source == .crashes
                       ? [KeyPathComparator(\.sortDate, order: .reverse)]
                       : [KeyPathComparator(\.name, comparator: .localizedStandard)])
    }

    /// 只在目录或排序发生变化时排序，选择、搜索与进度更新复用当前顺序。
    private func sortRows() {
        items.sort(using: order)
        if order.first?.keyPath == \DeviceFile.name {
            items = items.filter(\.isFolder) + items.filter { !$0.isFolder }
        }
        filterRows()
    }

    private func filterRows() {
        visible = query.isEmpty ? items : items.filter { $0.name.localizedStandardContains(query) }
    }

    private var chosen: [DeviceFile] { selection.isEmpty ? [] : visible.filter { selection.contains($0.path) } }
    private var single: DeviceFile? { selection.count == 1 ? visible.first { selection.contains($0.path) } : nil }
    private var busy: Bool { loading || operation != nil }
    private var parent: String { (path as NSString).deletingLastPathComponent }

    var body: some View {
        VStack(spacing: 0) {
            breadcrumbs
            table.overlay { stateView }
            Divider()
            statusBar
        }
        .navigationSubtitle(subtitle)
        .searchable(text: $query, placement: .toolbar, prompt: "搜索当前目录")
        .onChange(of: query) {
            selection.removeAll()
            filterRows()
        }
        .onChange(of: order) { sortRows() }
        .toolbar { actions }
        .task(id: refresh) { await load() }
        .onDisappear {
            operation?.cancel()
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
                if path != source.root { navigate(parent) } else { model.page = .applications }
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
                    .disabled(busy || single.map(source.canDelete) != true)
            }
            Button("刷新", systemImage: "arrow.clockwise") { navigate(path) }
                .help("刷新目录（⌘R）").keyboardShortcut("r").disabled(busy)
        }
    }

    /// 每一段路径都能直接返回，最左侧不会越过 Documents 或沙盒根目录。
    private var breadcrumbs: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 9) {
                switch source {
                case .application(let app):
                    AppIcon(image: model.icons[app.id], size: 23)
                    Button(app.access == .documents ? "Documents" : app.name) { navigate(source.root) }
                case .crashes:
                    Image(systemName: "waveform.path.ecg").foregroundStyle(.orange)
                    Button("崩溃日志") { navigate(source.root) }
                }
                let parts = path.dropFirst(source.root.count).split(separator: "/")
                ForEach(parts.indices, id: \.self) { index in
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                    Button(String(parts[index])) {
                        let base = source.root == "/" ? "" : source.root
                        navigate(base + "/" + parts[...index].joined(separator: "/"))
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
        Table(visible, selection: $selection, sortOrder: $order) {
            TableColumn("名称", value: \.name) { item in
                HStack(spacing: 8) {
                    Image(systemName: symbol(item))
                        .font(.system(size: 15))
                        .foregroundStyle(item.isFolder ? Color.cyan : Color.secondary)
                        .frame(width: 20)
                    Text(item.name).lineLimit(1).truncationMode(.middle).help(item.name)
                }
                .padding(.vertical, 4)
            }.width(min: 165, ideal: 330)
            TableColumn("修改日期", value: \.sortDate) { item in
                Text(item.modified?.formatted(.dateTime.year().month(.twoDigits).day().hour().minute().second()) ?? "—")
                    .monospacedDigit().foregroundStyle(.secondary)
            }.width(min: 148, ideal: 185, max: 230)
            TableColumn("大小", value: \.sortSize) { item in
                Text(item.size.map { $0.formatted(.byteCount(style: .file)) } ?? "—")
                    .monospacedDigit().foregroundStyle(.secondary)
            }.width(min: 75, ideal: 100, max: 145)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            let rows = items.filter { ids.contains($0.path) }
            if rows.count == 1, let entry = rows.first {
                Button(entry.isFolder ? "打开" : "快速查看") { open(entry) }
                    .disabled(busy || entry.kind == .link)
                if source.canDelete(entry) {
                    Button("从设备删除…", role: .destructive) { pendingDelete = entry }.disabled(busy)
                }
                Divider()
            }
            if !rows.isEmpty {
                Button("导出到 Mac…") { chooseDirectory(rows) }
                    .disabled(busy || rows.contains { $0.kind == .link })
            }
            Button("刷新") { navigate(path) }.disabled(busy)
        } primaryAction: { ids in
            if ids.count == 1, let item = items.first(where: { ids.contains($0.path) }) { open(item) }
        }
    }

    @ViewBuilder
    private var stateView: some View {
        if loading {
            ProgressView("正在读取目录…")
        } else if let loadError {
            ContentUnavailableView("无法打开目录", systemImage: "folder.badge.questionmark",
                                   description: Text(loadError))
        } else if items.isEmpty {
            ContentUnavailableView("文件夹为空", systemImage: "folder")
        } else if visible.isEmpty {
            ContentUnavailableView.search(text: query)
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            if operation != nil {
                ProgressView().controlSize(.small)
                Text(activity)
                Spacer()
                Button("取消") { operation?.cancel() }.buttonStyle(.borderless)
            } else {
                Text(selection.isEmpty ? "\(visible.count) 个项目" : "已选中 \(selection.count) 个项目")
                Spacer()
                if !exported.isEmpty {
                    Button("已导出 \(exported.count) 项，在访达中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting(exported)
                    }.buttonStyle(.borderless)
                } else if source == .crashes {
                    Label("日志只读", systemImage: "lock")
                } else {
                    Text("双击打开 · ⌘D 导出到 Mac")
                }
            }
        }
        .font(.callout).foregroundStyle(.secondary)
        .padding(.horizontal, 17).frame(height: 38)
    }

    /// 搜索只作用于当前目录，切换路径后不能保留上一个目录的选择。
    private func navigate(_ newPath: String) {
        guard operation == nil, source.contains(newPath) else { return }
        if newPath != path { query = "" }
        selection.removeAll()
        items = []
        visible = []
        path = newPath
        loading = true
        refresh += 1
    }

    private func load() async {
        loadError = nil
        do {
            let result = try await model.service.list(path, in: source, on: link)
            try Task.checkCancellation()
            items = result
            sortRows()
        } catch {
            guard !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
        loading = false
    }

    /// 快速查看只读取选中的文件。为大型文件保留显式导出入口。
    private func open(_ item: DeviceFile) {
        guard !busy, item.kind != .link else { return }
        if item.isFolder { navigate(item.path); return }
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

    private func chooseDirectory(_ entries: [DeviceFile]) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "导出到此处"
        panel.message = "将 \(entries.count) 个项目导出到 Mac，同名项目会自动编号。"
        guard panel.runModal() == .OK, let directory = panel.url, model.selected == link else { return }
        perform("正在导出 \(entries.count) 个项目…") {
            exported = try await model.service.export(entries, in: source, on: link, to: directory)
        }
    }

    /// 确认框捕获的是发起删除时的快照，不从当前选择再次推断目标。
    private func delete(_ item: DeviceFile) {
        guard model.selected == link else { return }
        perform("正在删除…") {
            try await model.service.delete(item, in: source, on: link)
            selection.removeAll()
            items.removeAll { $0.path == item.path }
            filterRows()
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
