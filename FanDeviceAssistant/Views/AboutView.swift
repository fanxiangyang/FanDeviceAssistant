import AppKit
import SwiftUI

/// 关于窗口只读取本地应用信息，打开时不查询设备或访问网络。
struct AboutView: View {
    static let title = "关于" + FanDeviceAssistantApp.displayName

    private let homepage = "github.com/fanxiangyang"
    private let feedback = "https://github.com/fanxiangyang/FanDeviceAssistant/issues"

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 5) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().interpolation(.high)
                    .frame(width: 88, height: 88)
                    .accessibilityHidden(true)
                Text(FanDeviceAssistantApp.displayName)
                    .font(.title.weight(.semibold))
                Text("管理 iPhone 和 iPad 上的应用与文件")
                    .font(.callout).foregroundStyle(.secondary)
            }
            infoGroup("应用信息") {
                versionRow("版本号", key: "CFBundleShortVersionString")
                Divider()
                versionRow("构建号", key: "CFBundleVersion")
            }
            infoGroup("开发者") {
                contactRow("GitHub 主页", value: homepage, destination: "https://" + homepage,
                           symbol: "arrow.up.right", hint: "在浏览器中打开开发者主页")
                Divider()
                contactRow("意见反馈", value: "GitHub Issues", destination: feedback,
                           symbol: "arrow.up.right", hint: "在浏览器中打开 GitHub Issues")
            }
            if let copyright = Bundle.main.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String,
               !copyright.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(copyright).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .padding(.horizontal, 26)
        .padding(.bottom, 26)
        .padding(.top, 12)
        .frame(width: 412)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// 分组沿用设备概览的圆角样式，颜色跟随系统外观。
    private func infoGroup(_ title: String, @ViewBuilder rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            VStack(spacing: 10) {
                rows()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(.background.secondary, in: .rect(cornerRadius: 12))
        }
    }

    /// 始终显示运行中安装包的版本，便于用户提交问题时附上版本信息。
    private func versionRow(_ label: String, key: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
            Spacer(minLength: 0)
            Text(Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "—")
                .monospacedDigit().foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    /// 只有用户点按时才交给系统默认浏览器处理。
    private func contactRow(_ label: String, value: String, destination: String, symbol: String, hint: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
            Spacer(minLength: 0)
            if let url = URL(string: destination) {
                Link(destination: url) {
                    HStack(spacing: 6) {
                        Text(verbatim: value)
                        Image(systemName: symbol).font(.callout).accessibilityHidden(true)
                    }
                }
                .help(hint)
                .accessibilityHint(hint)
            }
        }
    }
}
