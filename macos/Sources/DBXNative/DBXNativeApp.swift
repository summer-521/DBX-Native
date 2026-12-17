import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct DBXNativeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appState = AppState()

    var body: some Scene {
        WindowGroup("DBX Native") {
            ContentView(appState: appState)
                .frame(minWidth: 1020, minHeight: 660)
        }
        .windowStyle(.automatic)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新建连接…") {
                    appState.beginCreateConnection()
                }
                .keyboardShortcut("n", modifiers: .command)

                Button("新建查询标签页") {
                    if let connID = appState.selectedProfileID {
                        appState.openNewQuery(
                            connectionID: connID,
                            database: appState.selectedDatabase ?? "",
                            schema: appState.selectedSchema
                        )
                    }
                }
                .keyboardShortcut("t", modifiers: .command)
                .disabled(appState.activeProfile?.engine.isSQL != true)

                Button("打开 SQL 文件…") {
                    appState.openSQLFileIntoEditor()
                }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(appState.activeProfile?.engine.isSQL != true)
            }
            CommandMenu("查询") {
                Button("执行 SQL") {
                    Task { await appState.runCurrentSQL() }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(appState.activeProfile?.engine.isSQL != true)

                Button("执行 EXPLAIN 计划") {
                    Task { await appState.runExplainSQL() }
                }
                .disabled(appState.activeProfile?.engine.isSQL != true || appState.activeTab == nil)

                Button("保存 SQL 到文件…") {
                    appState.saveCurrentSQLToFile()
                }
                .disabled(appState.activeTab == nil)

                Divider()

                Button("导出结果为 CSV…") {
                    appState.exportCurrentResult(format: .csv)
                }
                .disabled(appState.queryResult == nil)

                Button("导出结果为 JSON…") {
                    appState.exportCurrentResult(format: .json)
                }
                .disabled(appState.queryResult == nil)

                Button("导出结果为 Excel (.xlsx)…") {
                    appState.exportCurrentResult(format: .xlsx)
                }
                .disabled(appState.queryResult == nil)
                Button("导出结果为 SQL INSERT…") {
                    appState.exportCurrentResult(format: .sqlInsert)
                }
                .disabled(appState.queryResult == nil)

                Divider()

                Button("切换右侧检查器") {
                    appState.showInspector.toggle()
                }
                .keyboardShortcut("i", modifiers: [.option, .command])
            }
        }
    }
}
