import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    weak var mainWindow: NSWindow?
    private var didApplyInitialMaximize = false
    var onWillTerminate: (@MainActor () -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        onWillTerminate?()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        sender.unhide(nil)
        if let win = mainWindow ?? sender.windows.first(where: { $0.canBecomeMain }) {
            if win.isMiniaturized {
                win.deminiaturize(nil)
            }
            win.makeKeyAndOrderFront(nil)
        }
        sender.activate(ignoringOtherApps: true)
        return false
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === mainWindow {
            // 使用 NSApp.hide 完整保留全屏 / 最大化状态，不会退回小窗
            NSApp.hide(nil)
            return false
        }
        return true
    }

    func attachMainWindowIfNeeded(_ window: NSWindow) {
        if mainWindow !== window {
            mainWindow = window
            window.delegate = self
        }
        if !didApplyInitialMaximize {
            didApplyInitialMaximize = true
            if let screen = window.screen ?? NSScreen.main {
                window.setFrame(screen.visibleFrame, display: true)
            }
        }
    }
}

/// Captures the main NSWindow so clicking the red close button (×) hides the app cleanly
/// while preserving maximized/full-screen state, and maximizes on first launch.
private struct MainWindowCloseHider: NSViewRepresentable {
    let delegate: AppDelegate

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            if let window = view.window {
                delegate.attachMainWindowIfNeeded(window)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            if let window = nsView.window {
                delegate.attachMainWindowIfNeeded(window)
            }
        }
    }
}

@main
struct DBXNativeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appState = AppState()
    @State private var updater = AppUpdater.shared

    var body: some Scene {
        Window("DBX Native", id: "main") {
            ContentView(appState: appState)
                .frame(minWidth: 1160, minHeight: 700)
                .background(MainWindowCloseHider(delegate: appDelegate))
                .onAppear {
                    appDelegate.onWillTerminate = { [appState] in
                        appState.flushPendingPersistence()
                    }
                    appState.applyAppearance()
                }
        }
        .defaultSize(width: 1400, height: 860)
        .windowStyle(.automatic)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("检查更新…") {
                    updater.checkForUpdates()
                }
                .disabled(!updater.canCheckForUpdates)
            }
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
                .disabled(appState.activeProfile?.engine.isSQL != true || appState.activeTab == nil)

                Button("在结果集中查找…") {
                    appState.requestOpenResultSearch()
                }
                .keyboardShortcut("f", modifiers: [.shift, .command])
                .disabled(appState.activeProfile?.engine.isSQL != true || appState.queryResult == nil)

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

                Button("生成数据库文档 (Markdown / HTML)…") {
                    if let connID = appState.selectedProfileID,
                       let db = appState.selectedDatabase, !db.isEmpty
                    {
                        appState.databaseDocTarget = DatabaseDocTarget(
                            connectionID: connID,
                            database: db,
                            schema: appState.selectedSchema
                        )
                    }
                }
                .disabled(appState.activeProfile?.engine.isSQL != true || appState.selectedDatabase == nil)

                Button("查看 ER 关系图 (ERD)…") {
                    if let connID = appState.selectedProfileID,
                       let db = appState.selectedDatabase, !db.isEmpty
                    {
                        appState.erDiagramTarget = ERDiagramTarget(
                            connectionID: connID,
                            database: db,
                            schema: appState.selectedSchema
                        )
                    }
                }
                .disabled(appState.activeProfile?.engine.isSQL != true || appState.selectedDatabase == nil)

                Button("整库 / 多表逻辑备份…") {
                    if let connID = appState.selectedProfileID,
                       let db = appState.selectedDatabase, !db.isEmpty
                    {
                        appState.databaseBackupTarget = DatabaseBackupTarget(
                            connectionID: connID,
                            database: db,
                            schema: appState.selectedSchema
                        )
                    }
                }
                .disabled(appState.activeProfile?.engine.isSQL != true || appState.selectedDatabase == nil)

                Button("跨连接表数据传输…") {
                    if let connID = appState.selectedProfileID,
                       let db = appState.selectedDatabase, !db.isEmpty
                    {
                        appState.dataTransferTarget = DataTransferTarget(
                            sourceConnectionID: connID,
                            sourceDatabase: db,
                            sourceSchema: appState.selectedSchema,
                            sourceTableName: appState.selectedTable
                        )
                    }
                }
                .disabled(appState.activeProfile?.engine.isSQL != true || appState.selectedDatabase == nil)

                Button("活动进程与慢查询监控…") {
                    if let active = appState.activeProfile {
                        appState.processMonitorConnection = active
                    }
                }
                .disabled(appState.activeProfile == nil)
            }
        }

        WindowGroup("ER 关系图", id: "erd-window", for: ERDiagramTarget.self) { $target in
            if let target {
                ERDiagramSheet(appState: appState, target: target, isDetachedWindow: true)
            }
        }
        .defaultSize(width: 1380, height: 880)

        WindowGroup("SQL 工作区", id: "detached-sql-tab", for: UUID.self) { $tabID in
            if let tabID {
                DetachedSQLTabWindowView(appState: appState, tabID: tabID)
            }
        }
        .defaultSize(width: 1200, height: 780)

        Settings {
            AppSettingsView(appState: appState)
                .onAppear {
                    appDelegate.onWillTerminate = { [appState] in
                        appState.flushPendingPersistence()
                    }
                    appState.applyAppearance()
                }
        }
    }
}
