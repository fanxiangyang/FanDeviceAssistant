import SwiftUI

/// 一屏内优先展示当前连接、电量与容量，硬件标识按需查看和复制。
struct OverviewView: View {
    let model: BrowserModel
    let link: DeviceLink
    let info: DeviceInfo
    @State private var revealed = false
    @State private var copied: String?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                summary
                HStack(spacing: 14) {
                    shortcut("应用管理", symbol: "square.grid.2x2.fill", color: .blue,
                             description: appSummary, page: .applications)
                    shortcut("崩溃日志", symbol: "waveform.path.ecg", color: .orange,
                             description: "查看与导出诊断文件", page: .crashes)
                }
                VStack(spacing: 12) {
                    HStack {
                        Text("设备详情").font(.title3.weight(.semibold))
                        Spacer()
                        Button(revealed ? "隐藏标识" : "显示标识", systemImage: revealed ? "eye.slash" : "eye") {
                            revealed.toggle()
                        }
                        .buttonStyle(.borderless)
                    }
                    VStack(spacing: 0) {
                        field("系统版本", info.system + (info.build.map { " (\($0))" } ?? ""))
                        Divider()
                        field("产品类型", info.productType)
                        Divider()
                        field("型号号码", info.modelNumber)
                        Divider()
                        field("处理器架构", info.architecture)
                        Divider()
                        field("序列号", info.serial, sensitive: true)
                        Divider()
                        field("UDID", link.id, sensitive: true)
                    }
                    .padding(.horizontal, 16)
                    .background(.background.secondary, in: .rect(cornerRadius: 15))
                }
            }
            .padding(26)
            .frame(maxWidth: 960)
            .frame(maxWidth: .infinity)
        }
        .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = nil }
        }
    }

    private var appSummary: String {
        if model.catalog.items == nil {
            return model.appsError == nil ? "正在读取应用…" : "查看读取状态"
        }
        return "\(model.availableApps.count) 个可浏览，共 \(model.apps.count) 个应用"
    }

    private var summary: some View {
        HStack(spacing: 30) {
            DeviceArtwork(isPad: info.isPad)
                .frame(width: info.isPad ? 130 : 104, height: 184)
                .shadow(color: .indigo.opacity(0.19), radius: 13, y: 9)
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    Circle().fill(.green).frame(width: 7, height: 7)
                    Text("\(link.transport) 已连接")
                    Spacer()
                    if let battery = info.battery {
                        Image(systemName: info.charging ? "battery.100percent.bolt" : "battery.\(Int((Double(battery) / 25).rounded()) * 25)percent")
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(battery < 20 ? Color.red : .green)
                            .font(.system(size: 17))
                        Text("\(battery)%").monospacedDigit()
                    }
                }
                .font(.callout.weight(.medium))
                Text(info.name).font(.system(size: 25, weight: .bold))
                    .lineLimit(1).minimumScaleFactor(0.72).help(info.name)
                Text(info.model + "  ·  " + info.system).foregroundStyle(.secondary)
                if let total = info.capacity, total > 0 {
                    HStack(alignment: .firstTextBaseline) {
                        Text("存储空间").fontWeight(.medium)
                        Spacer()
                        Text("总容量 \(storage(total))").foregroundStyle(.secondary)
                    }
                    .padding(.top, 12)
                    if let fraction = info.freeFraction, let free = info.available {
                        GeometryReader { proxy in
                            Capsule().fill(.quaternary)
                                .overlay(alignment: .leading) {
                                    Capsule().fill(LinearGradient(colors: [.indigo, .blue, .cyan],
                                                                  startPoint: .leading, endPoint: .trailing))
                                        .frame(width: proxy.size.width * fraction)
                                }
                        }
                        .frame(height: 8)
                        .help("彩色部分表示当前空闲比例。按 ⌘R 刷新。")
                        HStack(alignment: .firstTextBaseline) {
                            Text("当前空闲 \(storage(free))").fontWeight(.medium)
                            Spacer()
                            Text("未计入可清理空间").foregroundStyle(.secondary)
                        }
                        .font(.callout)
                        .help("系统可按需清理缓存等数据，因此设备「设置」中的可用容量可能更高。")
                    } else {
                        Text("暂时无法读取空闲空间").font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.horizontal, 30)
        .padding(.vertical, 23)
        .background {
            RoundedRectangle(cornerRadius: 21)
                .fill(LinearGradient(colors: [.indigo.opacity(0.15), .blue.opacity(0.09), .cyan.opacity(0.06)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay {
                    RoundedRectangle(cornerRadius: 21).strokeBorder(.blue.opacity(0.09))
                }
        }
    }

    /// 存储与系统容量采用十进制单位，避免换算为不同进制后难以比较。
    private func storage(_ bytes: Int64) -> String {
        let value = Double(bytes) / 1_000_000_000
        return value.formatted(.number.precision(.fractionLength(0...2))) + " GB"
    }

    /// 两个入口直接进入当前设备，应用数量在列表加载完成后更新。
    private func shortcut(_ title: String, symbol: String, color: Color, description: String, page: BrowserPage) -> some View {
        Button { model.page = page } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(color)
                    .frame(width: 39, height: 39)
                    .background(color.opacity(scheme == .dark ? 0.19 : 0.1), in: .rect(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline)
                    Text(description).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.bold)).foregroundStyle(.tertiary)
            }
            .padding(15)
            .background(.background.secondary, in: .rect(cornerRadius: 15))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    /// 默认仅显示设备标识末四位，复制按钮始终写入完整值。
    private func field(_ name: String, _ value: String?, sensitive: Bool = false) -> some View {
        HStack {
            Text(name).foregroundStyle(.secondary)
            Spacer()
            let display = value.map { sensitive && !revealed ? "••••••••" + String($0.suffix(4)) : $0 }
            Text(display ?? "—")
                .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
            Button {
                guard let value else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
                copied = name
            } label: {
                Image(systemName: copied == name ? "checkmark" : "doc.on.doc")
                    .frame(width: 18)
                    .foregroundStyle(copied == name ? Color.green : .secondary)
            }
            .buttonStyle(.borderless).disabled(value == nil)
            .help("复制完整\(name)").accessibilityLabel("复制\(name)")
        }
        .frame(height: 37)
    }
}
