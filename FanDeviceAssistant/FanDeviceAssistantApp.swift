import SwiftUI

/// 设备会话只由主窗口管理，关于窗口独立展示本地应用信息。
@main
struct FanDeviceAssistantApp: App {
    /// 与访达和应用菜单共用 InfoPlist 的本地化名称，避免默认窗口标题随改名失效。
    static let displayName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "FanDevice"

    @State private var model = BrowserModel()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window(Self.displayName, id: "browser") {
            ContentView(model: model)
                .frame(minWidth: 840, minHeight: 555)
        }
        .defaultSize(width: 1060, height: 710)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button(AboutView.title) { openWindow(id: "about") }
            }
            SidebarCommands()
            CommandMenu("浏览") {
                Group {
                    Button("设备概览") { model.page = .overview }.keyboardShortcut("1")
                    Button("应用管理") { model.page = .applications }.keyboardShortcut("2")
                    Button("崩溃日志") { model.page = .crashes }.keyboardShortcut("3")
                }
                .disabled(model.info == nil || model.fileOperationActive)
                Divider()
                ForEach(model.links) { link in
                    Button(model.details[link.id]?.name ?? link.transport) {
                        model.select(link)
                    }
                    .disabled(model.fileOperationActive)
                }
            }
        }

        // 单例窗口仅由应用菜单唤起，关闭后或下次启动时不自动恢复。
        Window(AboutView.title, id: "about") {
            AboutView()
                .windowMinimizeBehavior(.disabled)
                .windowFullScreenBehavior(.disabled)
        }
        .windowStyle(.hiddenTitleBar)
        .windowBackgroundDragBehavior(.enabled)
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()
    }
}
