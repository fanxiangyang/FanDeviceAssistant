import SwiftUI
import UniformTypeIdentifiers

/// 支持按应用名称或包名定位，区分完整容器、仅共享文档和无文件权限的应用。
struct ApplicationsView: View {
    let model: BrowserModel
    let link: DeviceLink
    @State private var query = ""
    @State private var availableOnly = true
    @State private var selection: String?
    @State private var choosingIPA = false
    @State private var targeted = false
    @State private var request: AppRequest?
    @State private var inputError: String?
    private static let nameOrder = [KeyPathComparator(\DeviceApp.name, comparator: .localizedStandard)]
    @State private var order = nameOrder

    private var apps: [DeviceApp] {
        // 设备端读取完成时已经按名称自然排序。图标更新和切换范围时复用该顺序。
        var rows = model.apps
        if availableOnly { rows = rows.filter { $0.access != .restricted } }
        if !query.isEmpty {
            rows = rows.filter { $0.name.localizedStandardContains(query) || $0.id.localizedStandardContains(query) }
        }
        if order != Self.nameOrder { rows.sort(using: order) }
        return model.pinnedFirst(rows)
    }

    var body: some View {
        let apps = self.apps
        let canManage = model.canManageApps(on: link)
        VStack(spacing: 0) {
            HStack {
                Picker("应用范围", selection: $availableOnly) {
                    Text("可浏览 \(model.availableApps.count)").tag(true)
                    Text("全部 \(model.apps.count)").tag(false)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                if let error = model.appsError, model.catalog.items != nil {
                    Label("刷新失败，已保留上次列表", systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange).help(error)
                }
                if model.loadingApps { ProgressView().controlSize(.small) }
                Button { choosingIPA = true } label: {
                    Label("安装 IPA…", systemImage: "arrow.down.app")
                        .font(.body.weight(.medium))
                        .padding(.horizontal, 4).padding(.vertical, 2)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .tint(.accentColor)
                .fixedSize()
                .disabled(!canManage)
                .help("选择 IPA 文件，或直接从访达拖入应用列表")
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            Table(apps, selection: $selection, sortOrder: $order) {
                TableColumn("应用", value: \.name) { app in
                    HStack(spacing: 10) {
                        AppIcon(image: model.icons[app.id], size: 33)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(app.name).fontWeight(.medium)
                            Text(app.id).font(.caption).foregroundStyle(.secondary)
                        }
                        .lineLimit(1).truncationMode(.middle)
                    }
                    .padding(.vertical, 6)
                    .help(app.name + "\n" + app.id)
                    .onAppear {
                        if app.access == .restricted { model.visibleRestrictedIDs.insert(app.id) }
                    }
                    .onDisappear {
                        if app.access == .restricted { model.visibleRestrictedIDs.remove(app.id) }
                    }
                }
                .width(min: 175, ideal: 240)
                TableColumn("版本", value: \.version).width(min: 55, ideal: 76, max: 115)
                TableColumn("文档大小", value: \.sortSize) { app in
                    Text(app.documentSize.map { $0.formatted(.byteCount(style: .file)) } ?? "—")
                        .monospacedDigit()
                }.width(min: 75, ideal: 92, max: 120)
                TableColumn("访问范围") { app in
                    Text(app.access.rawValue).font(.callout)
                        .foregroundStyle(app.access == .restricted ? Color.secondary : Color.accentColor)
                }.width(76)
                TableColumn("") { app in
                    HStack(spacing: 8) {
                        let pinned = model.pinnedIDs.contains(app.id)
                        Button(pinned ? "取消固定" : "固定到顶部", systemImage: pinned ? "pin.fill" : "pin") {
                            model.togglePin(app)
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .foregroundStyle(pinned ? Color.accentColor : .secondary)
                        .help(pinned ? "取消固定" : "在这台 Mac 上固定到顶部")
                        Button("浏览") { open(app) }
                            .buttonStyle(.bordered)
                            .tint(.accentColor)
                            .controlSize(.small)
                            .disabled(app.access == .restricted)
                    }
                }.width(86)
            }
            .contextMenu(forSelectionType: String.self) { ids in
                if let app = apps.first(where: { ids.contains($0.id) }) {
                    Button("浏览文件") { open(app) }.disabled(app.access == .restricted)
                    PinAppButton(model: model, app: app)
                    Button("复制包名") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(app.id, forType: .string)
                    }
                    Divider()
                    Button("卸载应用…", systemImage: "trash", role: .destructive) {
                        present(.uninstall(app))
                    }
                    .disabled(!canManage)
                }
            } primaryAction: { ids in
                if let app = apps.first(where: { ids.contains($0.id) }) { open(app) }
            }
            .overlay {
                if let message = model.appsError, model.catalog.items == nil {
                    ContentUnavailableView("应用加载失败", systemImage: "exclamationmark.triangle", description: Text(message))
                } else if apps.isEmpty && !model.loadingApps {
                    if query.isEmpty {
                        ContentUnavailableView("没有符合条件的应用", systemImage: "square.grid.2x2",
                                               description: Text("开发版应用或开启文件共享的应用可提供文件访问。"))
                    } else {
                        ContentUnavailableView.search(text: query)
                    }
                }
            }
            Divider()
            Text("拖入 IPA 可安装应用，右键可卸载。文件访问权限由设备决定。")
                .font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18).padding(.vertical, 10)
        }
        .overlay {
            if targeted && canManage {
                RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.08))
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [7, 4]))
                    .overlay {
                        Label("松开以查看安装信息", systemImage: "arrow.down.app")
                            .font(.headline).padding().background(.regularMaterial, in: .capsule)
                    }
                    .padding(8).allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self, isEnabled: canManage) { urls, session in
            targeted = false
            accept(session.itemsCount == 1 ? urls : [])
        }
        .onDropSessionUpdated { session in
            targeted = session.phase == .entering || session.phase == .active
        }
        .fileImporter(isPresented: $choosingIPA, allowedContentTypes: [UTType(filenameExtension: "ipa") ?? .data]) { result in
            do { accept([try result.get()]) } catch { inputError = error.localizedDescription }
        }
        .alert("无法打开安装包", isPresented: Binding(get: { inputError != nil }, set: { if !$0 { inputError = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(inputError ?? "") }
        .sheet(item: $request, onDismiss: { model.fileOperationActive = false }) { request in
            AppChangeSheet(model: model, link: link, request: request)
        }
        .searchable(text: $query, placement: .toolbar, prompt: "搜索应用或包名")
        .onDisappear { model.visibleRestrictedIDs.removeAll() }
    }

    /// 拖放和选择面板共用入口。一次只确认一个本地文件，不接受远程网址。
    private func accept(_ urls: [URL]) {
        guard urls.count == 1, let url = urls.first, url.isFileURL, url.pathExtension.lowercased() == "ipa" else {
            inputError = "请一次选择一个本地 .ipa 文件。"
            return
        }
        present(.install(url))
    }

    /// 确认期间沿用文件操作的互斥规则，避免自动重连后在另一台手机上执行。
    private func present(_ action: AppRequest) {
        guard model.canManageApps(on: link) else { return }
        model.fileOperationActive = true
        request = action
    }

    /// 键盘、双击和浏览按钮共用同一访问检查。
    private func open(_ app: DeviceApp) {
        guard app.access != .restricted else { return }
        model.page = .sandbox(app.id)
    }
}

private extension DeviceApp {
    var sortSize: Int64 { documentSize ?? -1 }
}
