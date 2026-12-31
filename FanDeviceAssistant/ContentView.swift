import SwiftUI

/// 设备、功能入口和可直接访问的应用共用一个侧栏。
struct ContentView: View {
    @Bindable var model: BrowserModel
    @Environment(\.scenePhase) private var phase

    /// 同包名升级后请求列表可能完全不变，仍需补取被淘汰的图标。
    private struct IconRequest: Equatable {
        let ids: [String]
        let generation: Int
    }

    var body: some View {
        NavigationSplitView {
            sidebar.disabled(model.fileOperationActive).navigationSplitViewColumnWidth(min: 192, ideal: 235, max: 310)
        } detail: {
            Group {
                if let message = model.connectionError {
                    ContentUnavailableView("无法连接设备", systemImage: "cable.connector.slash", description: Text(message))
                } else if let link = model.selected, let info = model.info {
                    let requests = IconRequest(ids: model.iconRequests(active: phase == .active),
                                               generation: model.catalog.generation)
                    destination(link, info: info)
                        .task(id: requests) { await model.loadIcons(requests.ids, for: link) }
                        .id(link)
                } else if model.selected != nil || model.scanning {
                    ProgressView("正在读取设备信息…")
                } else {
                    ContentUnavailableView {
                        Label("连接 iPhone 或 iPad", systemImage: "iphone.and.arrow.forward.inward")
                    } description: {
                        Text("使用数据线连接并解锁设备，在访达和设备上确认信任。")
                    } actions: {
                        Button("重新检测") { Task { await model.scan(force: true) } }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(title)
            .toolbar {
                if !isBrowsingFiles || model.connectionError != nil || model.info == nil {
                    ToolbarItem {
                        let refreshApps = model.page == .applications && model.info != nil
                        Button("刷新", systemImage: "arrow.clockwise") {
                            if refreshApps, let link = model.selected {
                                Task { await model.loadApplications(on: link, force: true) }
                            } else {
                                Task { await model.scan(force: true) }
                            }
                        }
                        .keyboardShortcut("r")
                        .disabled(model.fileOperationActive || (refreshApps && model.loadingApps))
                        .help(refreshApps ? "重新读取当前设备的应用列表（⌘R）" : "刷新设备信息（⌘R）")
                    }
                }
            }
        }
        .task(id: phase) {
            if phase == .active { await model.monitor() }
        }
    }

    private var isBrowsingFiles: Bool {
        switch model.page {
        case .sandbox, .crashes: true
        default: false
        }
    }

    private var title: String {
        guard model.selected != nil else { return FanDeviceAssistantApp.displayName }
        switch model.page {
        case .overview: return "设备概览"
        case .applications: return "应用管理"
        case .crashes: return "崩溃日志"
        case .sandbox(let id): return model.apps.first { $0.id == id }?.name ?? "应用沙盒"
        }
    }

    /// 设备行使用独立按钮，避免点击设备时把应用条目的选择状态带到另一台设备。
    private var sidebar: some View {
        List(selection: Binding<BrowserPage?>(
            get: { model.page },
            set: { if let page = $0, !model.fileOperationActive { model.page = page } }
        )) {
            Section("我的设备") {
                if model.links.isEmpty {
                    Label(model.scanning ? "正在查找…" : "未连接设备", systemImage: "iphone")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.links) { link in
                    let info = model.details[link.id]
                    let failed = model.unavailable.contains(link)
                    Button {
                        model.select(link)
                    } label: {
                        HStack(spacing: 10) {
                            DeviceArtwork(isPad: info?.isPad == true)
                                .frame(width: 26, height: 40)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(info?.name ?? (failed ? "连接失败" : "Apple 设备")).fontWeight(.medium).lineLimit(1)
                                Text([info?.model, link.transport].compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            if failed {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                    .accessibilityLabel("连接失败，点按重试")
                            } else if link == model.selected {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
                                    .accessibilityLabel("当前设备")
                            }
                        }
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(failed ? "请解锁设备并确认信任，点按重试" : info?.name ?? link.transport)
                }
            }
            Section("浏览") {
                Label("设备概览", systemImage: "iphone.gen3").tag(BrowserPage.overview)
                Label("应用管理", systemImage: "square.grid.2x2")
                    .badge(model.apps.count).tag(BrowserPage.applications)
                Label("崩溃日志", systemImage: "waveform.path.ecg").tag(BrowserPage.crashes)
            }
            .disabled(model.info == nil)
            if model.loadingApps || !model.availableApps.isEmpty {
                Section("可浏览应用") {
                    if model.loadingApps && model.apps.isEmpty {
                        ProgressView().controlSize(.small)
                    }
                    ForEach(model.availableApps) { app in
                        Label {
                            HStack(spacing: 4) {
                                Text(app.name).lineLimit(1)
                                if model.pinnedIDs.contains(app.id) {
                                    Spacer(minLength: 0)
                                    Image(systemName: "pin.fill").font(.caption).accessibilityLabel("已固定")
                                }
                            }
                        } icon: {
                            AppIcon(image: model.icons[app.id], size: 21)
                        }
                        .tag(BrowserPage.sandbox(app.id))
                        .contextMenu { PinAppButton(model: model, app: app) }
                        .help(app.name + " · " + app.id + "\n右键可固定或取消固定")
                    }
                }
            }
        }
        .listStyle(.sidebar)
        // 设备增减时行型会从占位文本切换为设备按钮，重建列表以避免 AppKit 在更新行时重入。
        .id(model.links)
    }

    /// 同一个文件视图用于沙盒和日志。来源变化时销毁旧路径、选中项和待确认的删除请求。
    @ViewBuilder
    private func destination(_ link: DeviceLink, info: DeviceInfo) -> some View {
        switch model.page {
        case .overview:
            OverviewView(model: model, link: link, info: info)
        case .applications:
            ApplicationsView(model: model, link: link)
        case .crashes:
            FilesView(model: model, link: link, source: .crashes)
        case .sandbox(let id):
            if let app = model.availableApps.first(where: { $0.id == id }) {
                FilesView(model: model, link: link, source: .application(app)).id(app)
            } else {
                ApplicationsView(model: model, link: link)
            }
        }
    }
}

/// 侧栏和应用列表共用固定操作，始终保留中文辅助功能标签。
struct PinAppButton: View {
    let model: BrowserModel
    let app: DeviceApp

    var body: some View {
        let pinned = model.pinnedIDs.contains(app.id)
        Button(pinned ? "取消固定" : "固定到顶部", systemImage: pinned ? "pin.slash" : "pin") {
            model.togglePin(app)
        }
    }
}

/// 使用系统返回的图标，未提供时仍能通过名称和包名识别应用。
struct AppIcon: View {
    let image: NSImage?
    let size: CGFloat

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).renderingMode(.original).resizable().interpolation(.high)
            } else {
                Image(systemName: "app.dashed").resizable().foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: size * 0.22))
        .accessibilityHidden(true)
    }
}
