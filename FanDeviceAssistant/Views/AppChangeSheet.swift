import SwiftUI

/// 用户选定的本地文件或表格行。仅打开确认窗口，不触发设备写入。
enum AppRequest: Identifiable {
    /// 来自访达拖放或打开面板的 IPA。
    case install(URL)
    /// 右键对应的应用，和当前表格选中行可能不同。
    case uninstall(DeviceApp)

    var id: String {
        switch self {
        case .install(let url): url.absoluteString
        case .uninstall(let app): app.id
        }
    }
}

/// 确认、执行和结果共用一个面板。设备开始修改后禁止再次提交或误取消。
struct AppChangeSheet: View {
    let model: BrowserModel
    let link: DeviceLink
    let request: AppRequest
    @Environment(\.dismiss) private var dismiss
    @State private var change: AppChange?
    @State private var running = false
    @State private var activity = "正在读取安装包…"
    @State private var fraction: Double?
    @State private var error: String?
    @State private var result: String?

    private var removing: Bool {
        if case .uninstall = request { return true }
        return false
    }

    private var title: String {
        if removing { return "卸载应用" }
        if case .install(_, .some) = change { return "覆盖安装" }
        return "安装应用"
    }

    /// 内测包常常只更换构建号，同时显示两项才能识别同版本覆盖或降级。
    private func version(_ version: String, build: String?) -> String {
        guard let build, !build.isEmpty, build != version else { return version }
        return "\(version) (\(build))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: removing ? "trash" : "arrow.down.app")
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(removing ? Color.red : Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.title2.bold())
                    Text("\(model.details[link.id]?.name ?? "Apple 设备") · \(link.transport) · …\(link.id.suffix(4))")
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            if let change {
                VStack(alignment: .leading, spacing: 6) {
                    switch change {
                    case .install(let package, let previous):
                        Text(package.name).font(.headline)
                        Text(package.id).font(.callout.monospaced()).textSelection(.enabled)
                        let old = previous.map { version($0.version, build: $0.build) + " → " } ?? ""
                        let new = version(package.version, build: package.build)
                        Text("版本 \(old)\(new)  ·  \(package.size.formatted(.byteCount(style: .file)))")
                            .foregroundStyle(.secondary)
                    case .uninstall(let app):
                        Text(app.name).font(.headline)
                        Text(app.id).font(.callout.monospaced()).textSelection(.enabled)
                        Text("版本 \(version(app.version, build: app.build))").foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 12))
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            } else if let result {
                Label(result, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else if running || change == nil {
                VStack(spacing: 8) {
                    HStack {
                        Text(activity)
                        Spacer()
                        if let fraction { Text(fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit() }
                    }
                    ProgressView(value: fraction).progressViewStyle(.linear)
                }
            } else if case .install(_, let previous) = change {
                if let previous {
                    Text("将覆盖设备上的“\(previous.name)”。请先备份重要数据。")
                } else {
                    Text("仅安装你信任的 IPA。签名和设备授权由系统验证。")
                }
            } else {
                Text("将从这台设备删除应用及其本地数据。此操作无法撤销，请先备份重要文件。")
            }
            HStack {
                Spacer()
                if error != nil || result != nil {
                    Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("取消", role: .cancel) { dismiss() }.disabled(running)
                    if let change {
                        Button(title, role: removing ? .destructive : nil) { submit(change) }
                            .buttonStyle(.borderedProminent)
                            .tint(removing ? .red : .accentColor)
                            .disabled(running)
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24).frame(width: 430)
        .interactiveDismissDisabled(running)
        .task { await prepare() }
    }

    /// 确认前核对 IPA 对应的实际已装版本。卸载时先展示原选中项，执行前再与设备核对。
    private func prepare() async {
        do {
            switch request {
            case .install(let url):
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let action = try await model.service.prepareInstall(url, on: link)
                try Task.checkCancellation()
                if model.apps.contains(where: { $0.id != action.id && $0.id.caseInsensitiveCompare(action.id) == .orderedSame }) {
                    throw BrowserError("安装包与设备应用的包名大小写不同，请核对包名并刷新列表。")
                }
                change = action
            case .uninstall(let app):
                change = .uninstall(app)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// 只在明确收到完成回包后更新列表。断线时结果可能未知，提示用户核实，不自动重试。
    private func submit(_ action: AppChange) {
        guard !running, result == nil, error == nil else { return }
        guard model.selected == link, model.fileOperationActive, model.page == .applications else {
            error = "当前设备已改变，请重新选择。"
            return
        }
        running = true
        activity = "正在连接设备…"
        Task {
            defer { running = false }
            do {
                let installed = try await model.service.apply(action, on: link) { message, value in
                    Task { @MainActor in
                        guard running else { return }
                        activity = message
                        fraction = value
                    }
                }
                model.didApply(action, on: link, installed: installed)
                if removing {
                    result = "已卸载应用。"
                } else if installed == nil {
                    result = "已安装，暂时无法读取应用权限。请按 ⌘R 刷新列表。"
                } else {
                    result = installed?.access == .restricted ? "已安装，可在「全部」中查看。" : "已安装应用。"
                }
            } catch {
                self.error = error.localizedDescription + " 可按 ⌘R 核对应用列表。"
            }
        }
    }
}
