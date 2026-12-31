import SwiftUI

/// 单窗口设备工具，共享一个设备会话调度器，避免重复建立连接。
@main
struct FanSandboxBrowserApp: App {
    @State private var model = BrowserModel()

    var body: some Scene {
        Window("沙盒浏览器", id: "browser") {
            ContentView(model: model)
                .frame(minWidth: 840, minHeight: 555)
        }
        .defaultSize(width: 1060, height: 710)
        .commands {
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
    }
}
