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
                .preferredColorScheme(appState.preferences.appearance.colorScheme)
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
                Button("执行选中 / 当前 SQL") {
                    let sel = appState.activeEditorSelectedSQL.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task { await appState.runCurrentSQL(overrideSQL: sel.isEmpty ? nil : sel) }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(appState.activeProfile?.engine.isSQL != true)

                Button("执行全部 SQL") {
                    Task { await appState.runCurrentSQL(overrideSQL: nil) }
                }
                .keyboardShortcut(.return, modifiers: [.shift, .command])
                .disabled(appState.activeProfile?.engine.isSQL != true || appState.activeTab == nil)

                Button("执行 EXPLAIN 计划") {
                    let sel = appState.activeEditorSelectedSQL.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task { await appState.runExplainSQL(overrideSQL: sel.isEmpty ? nil : sel) }
                }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(appState.activeProfile?.engine.isSQL != true || appState.activeTab == nil)

                Divider()

                Button("查找…") {
                    appState.requestOpenFindBar(showReplace: false)
                }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(appState.activeProfile?.engine.isSQL != true || appState.activeTab == nil || appState.activeTab?.tableName != nil)

                Button("查找并替换…") {
                    appState.requestOpenFindBar(showReplace: true)
                }
                .keyboardShortcut("f", modifiers: [.option, .command])
                .disabled(appState.activeProfile?.engine.isSQL != true || appState.activeTab == nil || appState.activeTab?.tableName != nil)

                Divider()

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

                Divider()

                Button("全局快速跳转…") {
                    appState.showQuickSwitcher.toggle()
                }
                .keyboardShortcut("k", modifiers: .command)

                Button("活动进程与慢查询监控…") {
                    if let active = appState.activeProfile {
                        appState.processMonitorConnection = active
                    }
                }
                .disabled(appState.activeProfile == nil)
            }
        }

        Settings {
            AppSettingsView(appState: appState)
                .preferredColorScheme(appState.preferences.appearance.colorScheme)
        }
    }
}
