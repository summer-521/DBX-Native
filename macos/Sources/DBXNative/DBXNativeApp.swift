import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    @MainActor static weak var shared: AppDelegate?
    weak var mainWindow: NSWindow?
    var onWillTerminate: (@MainActor () -> Void)?
    var onShouldTerminate: (@MainActor () -> NSApplication.TerminateReply)?
    @MainActor private var pendingOpenURLs: [URL] = []
    @MainActor var onOpenURLs: (@MainActor ([URL]) -> Void)? {
        didSet {
            guard let handler = onOpenURLs, !pendingOpenURLs.isEmpty else { return }
            let queued = pendingOpenURLs
            pendingOpenURLs.removeAll()
            bringMainWindowToFront()
            handler(queued)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            guard !urls.isEmpty else { return }
            if let handler = onOpenURLs {
                bringMainWindowToFront()
                handler(urls)
            } else {
                pendingOpenURLs.append(contentsOf: urls)
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            Self.shared = self
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            onShouldTerminate?() ?? .terminateNow
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            onWillTerminate?()
        }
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
            // 仅隐藏主窗口，避免 NSApp.hide 把已拆出的独立 ERD / SQL 窗口一并隐藏
            sender.orderOut(nil)
            return false
        }
        return true
    }

    @MainActor
    func attachMainWindowIfNeeded(_ window: NSWindow) {
        Self.shared = self
        if mainWindow !== window {
            mainWindow = window
            window.delegate = self
            window.setFrameAutosaveName("DBXNativeMainWindowFrame")
        }
    }

    @MainActor
    func bringMainWindowToFront() {
        NSApp.unhide(nil)
        if let win = mainWindow ?? NSApp.windows.first(where: { $0.canBecomeMain && $0.title == "DBX Native" }) {
            if win.isMiniaturized {
                win.deminiaturize(nil)
            }
            win.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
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
                    appDelegate.onOpenURLs = { [appState] urls in
                        Task { @MainActor in
                            await appState.handleOpenedFileURLs(urls)
                        }
                    }
                    appDelegate.onWillTerminate = { [appState] in
                        appState.flushPendingPersistence()
                    }
                    appDelegate.onShouldTerminate = { [appState] in
                        let activeTxTabs = appState.sqlTabs.filter(\.hasUncommittedManualTransaction)
                        if !activeTxTabs.isEmpty {
                            let alert = NSAlert()
                            alert.alertStyle = .warning
                            alert.messageText = "存在 \(activeTxTabs.count) 个未提交的手动事务"
                            alert.informativeText = "退出应用将关闭数据库连接，请先选择如何处理未提交的事务。"
                            alert.addButton(withTitle: "提交并退出")
                            alert.addButton(withTitle: "回滚并退出")
                            alert.addButton(withTitle: "取消")
                            let resp = alert.runModal()
                            switch resp {
                            case .alertFirstButtonReturn:
                                Task { @MainActor in
                                    for tab in activeTxTabs {
                                        _ = await appState.commitTransaction(tabID: tab.id, reopen: false)
                                    }
                                    appState.flushPendingPersistence()
                                    NSApp.reply(toApplicationShouldTerminate: true)
                                }
                                return .terminateLater
                            case .alertSecondButtonReturn:
                                Task { @MainActor in
                                    for tab in activeTxTabs {
                                        await appState.rollbackTransaction(tabID: tab.id, reopen: false)
                                    }
                                    appState.flushPendingPersistence()
                                    NSApp.reply(toApplicationShouldTerminate: true)
                                }
                                return .terminateLater
                            default:
                                return .terminateCancel
                            }
                        }

                        let dirtyGridCount = appState.sqlTabs.filter(\.hasAnyPendingGridChanges).count
                        let dirtyDesignerCount = appState.designerTabs.filter(\.hasUnsavedChanges).count
                        let dirtySQLCount = appState.sqlTabs.filter(\.isModified).count
                        if dirtyGridCount > 0 || dirtyDesignerCount > 0 || dirtySQLCount > 0 {
                            var parts: [String] = []
                            if dirtyGridCount > 0 { parts.append("\(dirtyGridCount) 个数据表有未提交修改") }
                            if dirtyDesignerCount > 0 { parts.append("\(dirtyDesignerCount) 个表设计器未保存") }
                            if dirtySQLCount > 0 { parts.append("\(dirtySQLCount) 个 SQL 文件/查询未保存") }
                            let alert = NSAlert()
                            alert.alertStyle = .warning
                            alert.messageText = "存在未保存的更改"
                            alert.informativeText = parts.joined(separator: "、") + "。确定要放弃未保存更改并退出吗？"
                            alert.addButton(withTitle: "仍然退出")
                            alert.addButton(withTitle: "取消")
                            if alert.runModal() != .alertFirstButtonReturn {
                                return .terminateCancel
                            }
                        }
                        return .terminateNow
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

                Divider()

                Button("关闭当前标签页") {
                    if let designerID = appState.activeDesignerID {
                        appState.closeDesignerTab(designerID)
                    } else if let tabID = appState.activeTabID {
                        appState.closeTab(tabID)
                    }
                }
                .keyboardShortcut("w", modifiers: .command)
                .disabled(appState.activeDesignerID == nil && appState.activeTabID == nil)

                Button("重新打开关闭的标签页") {
                    appState.reopenLastClosedTab()
                }
                .keyboardShortcut("t", modifiers: [.shift, .command])
                .disabled(appState.recentlyClosedTabs.isEmpty)

                Button("上一个标签页") {
                    let visibleTabs = appState.sqlTabs.filter { !appState.detachedTabIDs.contains($0.id) }
                    guard visibleTabs.count > 1,
                          let currentID = appState.activeTabID,
                          let idx = visibleTabs.firstIndex(where: { $0.id == currentID })
                    else { return }
                    let prev = visibleTabs[(idx - 1 + visibleTabs.count) % visibleTabs.count]
                    appState.showingObjectBrowser = false
                    appState.activeDesignerID = nil
                    appState.activeTabID = prev.id
                }
                .keyboardShortcut("[", modifiers: [.shift, .command])
                .disabled(appState.sqlTabs.filter { !appState.detachedTabIDs.contains($0.id) }.count <= 1)

                Button("下一个标签页") {
                    let visibleTabs = appState.sqlTabs.filter { !appState.detachedTabIDs.contains($0.id) }
                    guard visibleTabs.count > 1,
                          let currentID = appState.activeTabID,
                          let idx = visibleTabs.firstIndex(where: { $0.id == currentID })
                    else { return }
                    let next = visibleTabs[(idx + 1) % visibleTabs.count]
                    appState.showingObjectBrowser = false
                    appState.activeDesignerID = nil
                    appState.activeTabID = next.id
                }
                .keyboardShortcut("]", modifiers: [.shift, .command])
                .disabled(appState.sqlTabs.filter { !appState.detachedTabIDs.contains($0.id) }.count <= 1)

                Menu("切换到标签页") {
                    ForEach(1...9, id: \.self) { index in
                        Button("标签页 \(index)") {
                            appState.selectVisibleTab(at: index)
                        }
                        .keyboardShortcut(KeyEquivalent(Character("\(index)")), modifiers: .command)
                        .disabled(appState.sqlTabs.filter { !appState.detachedTabIDs.contains($0.id) }.count < index)
                    }
                }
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

                Button("中止当前查询") {
                    appState.cancelActiveQuery()
                }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(!appState.isQueryRunning)

                Button("执行 EXPLAIN 计划") {
                    let sel = appState.activeEditorSelectedSQL.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task { await appState.runExplainSQL(overrideSQL: sel.isEmpty ? nil : sel) }
                }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(appState.activeProfile?.engine.isSQL != true || appState.activeTab == nil)

                Button("刷新当前视图") {
                    if let tab = appState.activeTab, tab.tableName != nil {
                        Task { await appState.refreshCurrentTableData() }
                    } else {
                        Task { await appState.refreshConnectedSidebar() }
                    }
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(appState.connectedIDs.isEmpty)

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

                Button("保存 / 提交当前修改") {
                    if let designerID = appState.activeDesignerID,
                       let draft = appState.designerTabs.first(where: { $0.id == designerID }) {
                        Task { await appState.saveTableDesigner(draft) }
                    } else if appState.hasPendingGridChanges {
                        Task { await appState.commitPendingEdits() }
                    } else if appState.activeTab != nil {
                        appState.saveCurrentSQLInPlace()
                    }
                }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(appState.activeDesignerID == nil && !appState.hasPendingGridChanges && appState.activeTab == nil)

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

                Button("聚焦侧边栏搜索") {
                    appState.sidebarSearchFocusTriggerToken += 1
                }
                .keyboardShortcut("0", modifiers: .command)

                Button("快捷键速查表…") {
                    appState.showShortcutCheatSheet.toggle()
                }
                .keyboardShortcut("/", modifiers: .command)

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
                    appDelegate.onOpenURLs = { [appState] urls in
                        Task { @MainActor in
                            await appState.handleOpenedFileURLs(urls)
                        }
                    }
                    appDelegate.onWillTerminate = { [appState] in
                        appState.flushPendingPersistence()
                    }
                    appDelegate.onShouldTerminate = { [appState] in
                        let activeTxTabs = appState.sqlTabs.filter(\.hasUncommittedManualTransaction)
                        if !activeTxTabs.isEmpty {
                            let alert = NSAlert()
                            alert.alertStyle = .warning
                            alert.messageText = "存在 \(activeTxTabs.count) 个未提交的手动事务"
                            alert.informativeText = "退出应用将关闭数据库连接，请先选择如何处理未提交的事务。"
                            alert.addButton(withTitle: "提交并退出")
                            alert.addButton(withTitle: "回滚并退出")
                            alert.addButton(withTitle: "取消")
                            let resp = alert.runModal()
                            switch resp {
                            case .alertFirstButtonReturn:
                                Task { @MainActor in
                                    for tab in activeTxTabs {
                                        _ = await appState.commitTransaction(tabID: tab.id, reopen: false)
                                    }
                                    appState.flushPendingPersistence()
                                    NSApp.reply(toApplicationShouldTerminate: true)
                                }
                                return .terminateLater
                            case .alertSecondButtonReturn:
                                Task { @MainActor in
                                    for tab in activeTxTabs {
                                        await appState.rollbackTransaction(tabID: tab.id, reopen: false)
                                    }
                                    appState.flushPendingPersistence()
                                    NSApp.reply(toApplicationShouldTerminate: true)
                                }
                                return .terminateLater
                            default:
                                return .terminateCancel
                            }
                        }

                        let dirtyGridCount = appState.sqlTabs.filter(\.hasAnyPendingGridChanges).count
                        let dirtyDesignerCount = appState.designerTabs.filter(\.hasUnsavedChanges).count
                        let dirtySQLCount = appState.sqlTabs.filter(\.isModified).count
                        if dirtyGridCount > 0 || dirtyDesignerCount > 0 || dirtySQLCount > 0 {
                            var parts: [String] = []
                            if dirtyGridCount > 0 { parts.append("\(dirtyGridCount) 个数据表有未提交修改") }
                            if dirtyDesignerCount > 0 { parts.append("\(dirtyDesignerCount) 个表设计器未保存") }
                            if dirtySQLCount > 0 { parts.append("\(dirtySQLCount) 个 SQL 文件/查询未保存") }
                            let alert = NSAlert()
                            alert.alertStyle = .warning
                            alert.messageText = "存在未保存的更改"
                            alert.informativeText = parts.joined(separator: "、") + "。确定要放弃未保存更改并退出吗？"
                            alert.addButton(withTitle: "仍然退出")
                            alert.addButton(withTitle: "取消")
                            if alert.runModal() != .alertFirstButtonReturn {
                                return .terminateCancel
                            }
                        }
                        return .terminateNow
                    }
                    appState.applyAppearance()
                }
        }
    }
}
