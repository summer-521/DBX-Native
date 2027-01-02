import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 多标签页 SQL 工作区（标签栏、编辑器工具栏、SQLTextEditor，以及嵌入式 SQLResultPanelView）
struct SQLWorkspacePanelView: View {
    @Environment(\.openWindow) private var openWindow
    @Bindable var appState: AppState
    let editorController: SQLEditorController
    let resultDisplayBridge: ResultDisplayBridge
    @State private var saveQueryNameInput: String = ""
    @State private var saveQueryFolderInput: String = ""
    @State private var renamingTabID: UUID? = nil
    @State private var renameTabInput: String = ""
    @State private var draggingTabID: UUID? = nil
    @State private var lastTabTapID: UUID? = nil
    @State private var lastTabTapTime: Date = .distantPast
    @State private var cachedTableTabID: UUID? = nil
    @State private var cachedQueryTabID: UUID? = nil

    private var activeTableTab: SQLWorkspaceTab? {
        if let active = appState.activeTab, active.tableName != nil {
            return active
        }
        if let cached = cachedTableTabID,
           let tab = appState.sqlTabs.first(where: { $0.id == cached && $0.tableName != nil }) {
            return tab
        }
        return appState.sqlTabs.first(where: { $0.tableName != nil })
    }

    private var activeQueryTab: SQLWorkspaceTab? {
        if let active = appState.activeTab, active.tableName == nil {
            return active
        }
        if let cached = cachedQueryTabID,
           let tab = appState.sqlTabs.first(where: { $0.id == cached && $0.tableName == nil }) {
            return tab
        }
        return appState.sqlTabs.first(where: { $0.tableName == nil })
    }

    var body: some View {
        VStack(spacing: 0) {
            sqlTabBar
            Divider()

            let showObjectBrowser = appState.showingObjectBrowser
            let activeDesignerDraft: TableDesignerDraft? = {
                guard !showObjectBrowser, let designerID = appState.activeDesignerID else { return nil }
                return appState.designerTabs.first(where: { $0.id == designerID })
            }()
            let isShowingTableTab = !showObjectBrowser && activeDesignerDraft == nil && appState.activeTab?.tableName != nil
            let isShowingQueryTab = !showObjectBrowser && activeDesignerDraft == nil && appState.activeTab != nil && appState.activeTab?.tableName == nil

            ZStack {
                // 1. 保活的表数据层：切到查询 Tab / 对象浏览器 / 表设计器时不销毁 NSTableView，切回时零延迟且保留滚动位置
                if let tableTab = activeTableTab {
                    SQLResultPanelView(
                        appState: appState,
                        tabID: tableTab.id,
                        editorController: editorController,
                        resultDisplayBridge: resultDisplayBridge,
                        mode: .table
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(isShowingTableTab ? 1 : 0)
                    .allowsHitTesting(isShowingTableTab)
                    .accessibilityHidden(!isShowingTableTab)
                    .zIndex(isShowingTableTab ? 1 : 0)
                }

                // 2. 保活的查询编辑器 + 结果层：切到表 Tab 时不销毁 VSplitView / NSTextView / NSTableView，切回瞬间响应
                if let queryTab = activeQueryTab {
                    let tabEngine = appState.engine(for: queryTab.connectionID)
                    let queryTabID = queryTab.id
                    let querySQLBinding = Binding<String>(
                        get: {
                            appState.sqlTabs.first(where: { $0.id == queryTabID })?.sqlText ?? ""
                        },
                        set: { newValue in
                            if let idx = appState.sqlTabs.firstIndex(where: { $0.id == queryTabID }) {
                                appState.sqlTabs[idx].sqlText = newValue
                            }
                        }
                    )
                    VSplitView {
                        VStack(spacing: 0) {
                            sqlEditorToolbar(tab: queryTab)

                            Divider()

                            if editorController.isFindBarVisible {
                                SQLFindReplaceBar(controller: editorController)
                                Divider()
                            }

                            if editorController.isGoToLineVisible {
                                SQLGoToLineBar(controller: editorController)
                                Divider()
                            }

                            SQLTextEditor(
                                text: querySQLBinding,
                                tabID: queryTab.id,
                                engine: tabEngine,
                                controller: editorController,
                                fontSize: CGFloat(appState.preferences.editorFontSize),
                                fontFamily: appState.preferences.editorFontFamily,
                                onAdjustFontSize: { delta in
                                    if delta == 0 {
                                        appState.preferences.editorFontSize = 12.0
                                    } else {
                                        appState.preferences.editorFontSize = min(22.0, max(10.0, appState.preferences.editorFontSize + Double(delta)))
                                    }
                                    appState.persistPreferences()
                                },
                                wordWrapEnabled: appState.preferences.editorWordWrap,
                                autoCompletionEnabled: appState.preferences.autoCompletionEnabled,
                                autoClosePairs: appState.preferences.autoClosePairs,
                                autoSpaceAfterCompletion: appState.preferences.autoSpaceAfterCompletion,
                                functionCompletionWithParams: appState.preferences.functionCompletionWithParams,
                                autoAddTableAlias: appState.preferences.autoAddTableAlias,
                                preferredTableAlias: appState.preferences.preferredTableAlias,
                                diagnosticsEnabled: appState.preferences.sqlDiagnosticsEnabled,
                                snippets: appState.sqlSnippets,
                                completionItems: isShowingQueryTab ? appState.sqlCompletionItems : [],
                                columnsByTable: isShowingQueryTab ? appState.columnsByTableForCurrentContext : [:],
                                onAnalyzeDiagnostics: { [backend = appState.backend] sql in
                                    backend.analyzeSQLDiagnostics(engine: tabEngine, sql: sql)
                                },
                                onRequestTableColumns: { tableName in
                                    Task { await appState.ensureColumnsLoadedForCompletion(tableName: tableName) }
                                },
                                onSelectionChange: { sel in
                                    if appState.activeEditorSelectedSQL != sel {
                                        appState.activeEditorSelectedSQL = sel
                                    }
                                },
                                onExecuteAll: {
                                    Task { await appState.runCurrentSQL(overrideSQL: nil) }
                                },
                                onExplain: { sql in
                                    Task { await appState.runExplainSQL(overrideSQL: sql) }
                                },
                                onExecute: { selectedSQL in
                                    Task { await appState.runCurrentSQL(overrideSQL: selectedSQL) }
                                }
                            )
                            .clipped()
                            .frame(maxWidth: .infinity, minHeight: 110, idealHeight: 170)

                            Divider()
                            editorStatusBar(tab: queryTab, engine: tabEngine)
                        }
                        .frame(maxWidth: .infinity, minHeight: 150, idealHeight: 210)
                        .onAppear {
                            editorController.runCurrentStatementByDefault = (appState.preferences.sqlRunShortcutScope == .currentStatement)
                            editorController.statementAtCursorResolver = { [backend = appState.backend] sql, offset in
                                backend.findSQLStatementAtCursor(engine: tabEngine, sql: sql, utf16Offset: offset)
                            }
                        }
                        .onChange(of: appState.preferences.sqlRunShortcutScope) { _, newScope in
                            editorController.runCurrentStatementByDefault = (newScope == .currentStatement)
                        }
                        .onChange(of: queryTab.connectionID) { _, newConnID in
                            let newEngine = appState.engine(for: newConnID)
                            editorController.statementAtCursorResolver = { [backend = appState.backend] sql, offset in
                                backend.findSQLStatementAtCursor(engine: newEngine, sql: sql, utf16Offset: offset)
                            }
                        }
                        .onChange(of: appState.findBarTriggerToken) { _, _ in
                            guard isShowingQueryTab else { return }
                            editorController.openFind(showReplace: appState.findBarShowReplace)
                        }
                        .onChange(of: appState.errorJumpToken) { _, _ in
                            if appState.errorJumpTabID == queryTab.id, let loc = appState.errorJumpLocation {
                                editorController.jumpToErrorLocation(loc)
                            }
                        }

                        SQLResultPanelView(
                            appState: appState,
                            tabID: queryTab.id,
                            editorController: editorController,
                            resultDisplayBridge: resultDisplayBridge,
                            mode: .query
                        )
                        .frame(maxWidth: .infinity, minHeight: 260, maxHeight: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(isShowingQueryTab ? 1 : 0)
                    .allowsHitTesting(isShowingQueryTab)
                    .accessibilityHidden(!isShowingQueryTab)
                    .zIndex(isShowingQueryTab ? 1 : 0)
                }

                // 3. 覆盖层：对象浏览器 / 表设计器 / 空状态
                if showObjectBrowser {
                    ObjectBrowserView(appState: appState)
                        .background(Color(nsColor: .windowBackgroundColor))
                        .zIndex(2)
                } else if let currentDraft = activeDesignerDraft {
                    let designerID = currentDraft.id
                    let safeDraftBinding = Binding<TableDesignerDraft>(
                        get: {
                            appState.designerTabs.first(where: { $0.id == designerID }) ?? currentDraft
                        },
                        set: { newValue in
                            if let idx = appState.designerTabs.firstIndex(where: { $0.id == designerID }) {
                                appState.designerTabs[idx] = newValue
                            }
                        }
                    )
                    TableDesignerView(appState: appState, draft: safeDraftBinding)
                        .background(Color(nsColor: .windowBackgroundColor))
                        .zIndex(2)
                } else if appState.activeTab == nil {
                    VStack(spacing: 14) {
                        Image(systemName: "doc.text")
                            .font(.system(size: 40))
                            .foregroundStyle(.secondary)
                        Text("暂无打开的标签页")
                            .font(.title3.weight(.semibold))
                        if let profile = appState.activeProfile {
                            let isConnected = appState.connectedIDs.contains(profile.id)
                            Text(isConnected ? "点击左侧数据表，或直接新建 SQL 查询标签页。" : "当前连接「\(profile.name)」尚未建立连接。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            if let err = appState.errorMessage, !err.isEmpty {
                                Text(err)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                    .multilineTextAlignment(.center)
                                    .lineLimit(3)
                                    .textSelection(.enabled)
                                    .padding(.horizontal, 36)
                            }
                            HStack(spacing: 10) {
                                if !isConnected {
                                    Button {
                                        Task { await appState.selectAndConnect(profile) }
                                    } label: {
                                        Label("连接 \(profile.name)", systemImage: "bolt.fill")
                                    }
                                    .buttonStyle(.borderedProminent)
                                } else {
                                    Button {
                                        appState.openNewQuery(
                                            connectionID: profile.id,
                                            database: appState.selectedDatabase ?? "",
                                            schema: appState.selectedSchema
                                        )
                                    } label: {
                                        Label("新建 SQL 查询 (⌘T)", systemImage: "plus")
                                    }
                                    .buttonStyle(.borderedProminent)
                                }
                                Button {
                                    appState.showQuickSwitcher = true
                                } label: {
                                    Label("快速跳转 (⌘K)", systemImage: "magnifyingglass")
                                }
                                .buttonStyle(.bordered)
                            }
                            .padding(.top, 2)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .zIndex(2)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: appState.activeTabID) { _, newID in
            editorController.selectedText = ""
            resultDisplayBridge.filteredCache = nil
            if let newID, let tab = appState.sqlTabs.first(where: { $0.id == newID }) {
                if tab.tableName != nil {
                    cachedTableTabID = newID
                } else {
                    cachedQueryTabID = newID
                }
                let eng = appState.engine(for: tab.connectionID)
                editorController.statementAtCursorResolver = { [backend = appState.backend] sql, offset in
                    backend.findSQLStatementAtCursor(engine: eng, sql: sql, utf16Offset: offset)
                }
            }
            if editorController.isFindBarVisible {
                editorController.recomputeMatches(selectNearest: false)
            }
        }
        .sheet(isPresented: $appState.showSaveQuerySheet) {
            saveQuerySheet
        }
        .sheet(isPresented: $appState.showDMLPreviewSheet) {
            DMLPreviewSheet(appState: appState)
        }
        .alert("重命名标签页", isPresented: Binding(
            get: { renamingTabID != nil },
            set: { if !$0 { renamingTabID = nil } }
        )) {
            TextField("标签页名称", text: $renameTabInput)
            Button("取消", role: .cancel) { renamingTabID = nil }
            Button("确定") {
                if let id = renamingTabID {
                    appState.renameSQLTab(tabID: id, newTitle: renameTabInput)
                }
                renamingTabID = nil
            }
        }
    }

    @ViewBuilder
    private func editorStatusBar(tab: SQLWorkspaceTab, engine: DatabaseEngine) -> some View {
        let errorCount = editorController.diagnostics.filter(\.isError).count
        let warnCount = editorController.diagnostics.count - errorCount

        HStack(spacing: 10) {
            if errorCount > 0 || warnCount > 0 {
                Button {
                    if let first = editorController.diagnostics.first {
                        editorController.jumpToLine(first.startLine, column: first.startColumn, highlightError: first.isError)
                    }
                } label: {
                    HStack(spacing: 4) {
                        if errorCount > 0 {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.red)
                            Text("\(errorCount)")
                                .foregroundStyle(.red)
                        }
                        if warnCount > 0 {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text("\(warnCount)")
                                .foregroundStyle(.orange)
                        }
                        if let firstMsg = editorController.diagnostics.first?.message {
                            Text(firstMsg)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .font(.system(size: 10.5))
                }
                .buttonStyle(.plain)
                .help("点击跳转到首个语法/语义诊断位置")
            } else if let url = tab.fileURL {
                Label(url.lastPathComponent, systemImage: "doc.text")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text(engine.displayName)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }

            Spacer()

            Button {
                editorController.openGoToLine()
            } label: {
                HStack(spacing: 4) {
                    Text("Ln \(editorController.cursorLine), Col \(editorController.cursorColumn)")
                    if editorController.selectionLength > 0 {
                        Text("(\(editorController.selectionLength) 字符)")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("跳转到指定行:列 (⌘L)")

            Divider().frame(height: 11)

            Button {
                appState.preferences.editorWordWrap.toggle()
                appState.persistPreferences()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "text.word.spacing")
                    Text(appState.preferences.editorWordWrap ? "自动换行" : "不换行")
                }
                .font(.system(size: 10.5))
                .foregroundStyle(appState.preferences.editorWordWrap ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help("切换编辑器自动换行")
        }
        .padding(.horizontal, 10)
        .frame(height: 22)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))
    }

    private var saveQuerySheet: some View {
        VStack(spacing: 0) {
            HStack {
                Label("保存 SQL 查询", systemImage: "bookmark.fill")
                    .font(.title3.weight(.semibold))
                Spacer()
            }
            .padding(18)

            Form {
                TextField("查询名称", text: $saveQueryNameInput, prompt: Text("例如：每日订单汇总"))
                TextField("文件夹 / 分组（可选）", text: $saveQueryFolderInput, prompt: Text("例如：运营报表 / 排查脚本"))
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                Button("取消") {
                    appState.showSaveQuerySheet = false
                }
                .keyboardShortcut(.cancelAction)
                Button("保存") {
                    appState.saveCurrentQuery(name: saveQueryNameInput, folder: saveQueryFolderInput)
                    appState.showSaveQuerySheet = false
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(saveQueryNameInput.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(14)
        }
        .frame(width: 420, height: 230)
        .onAppear {
            if let tab = appState.activeTab {
                if saveQueryNameInput.isEmpty {
                    saveQueryNameInput = tab.title
                }
                if let savedID = tab.savedQueryID,
                   let existing = appState.savedQueries.first(where: { $0.id == savedID }) {
                    saveQueryNameInput = existing.name
                    saveQueryFolderInput = existing.folder ?? ""
                }
            }
        }
    }


    @ViewBuilder
    private func sqlEditorToolbar(tab: SQLWorkspaceTab) -> some View {
        let sqlProfiles = appState.profiles.filter { $0.engine.isSQL }
        let currentProfile = appState.profile(for: tab.connectionID)
        let dbList = appState.databasesByConnection[tab.connectionID] ?? []
        let isPG = appState.isPostgreSQL(connectionID: tab.connectionID)
        let schemaList: [String] = {
            guard isPG, let db = tab.database else { return [] }
            let cached = appState.schemasByDatabase[appState.databaseKey(connectionID: tab.connectionID, database: db)] ?? []
            return cached.isEmpty ? ["public"] : cached
        }()
        let hasContent = tab.hasSQLContent
        let barFont = Font.system(size: 11.5, weight: .medium)

        HStack(spacing: 6) {
            // 1. Connection Switcher
            Menu {
                ForEach(sqlProfiles) { profile in
                    Button {
                        Task { await appState.switchTabConnection(tabID: tab.id, toConnectionID: profile.id) }
                    } label: {
                        HStack {
                            Text(profile.name)
                            if profile.id == tab.connectionID {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Label {
                    Text(currentProfile?.name ?? "选择连接")
                        .lineLimit(1)
                } icon: {
                    Image(systemName: currentProfile?.engine.systemImage ?? "server.rack")
                        .foregroundStyle(currentProfile?.engine.accentColor ?? .secondary)
                }
            }
            .menuStyle(.borderedButton)
            .controlSize(.small)
            .font(barFont)
            .fixedSize()
            .help("切换当前查询使用的数据库连接")

            // 2. Database Switcher
            Menu {
                if dbList.isEmpty {
                    Text("暂无可用数据库（请先连接）")
                } else {
                    ForEach(dbList) { db in
                        Button {
                            Task { await appState.switchTabDatabase(tabID: tab.id, toDatabase: db.name) }
                        } label: {
                            HStack {
                                Text(db.name)
                                if db.name == tab.database {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            } label: {
                Label {
                    Text(tab.database ?? "选择数据库")
                        .lineLimit(1)
                } icon: {
                    Image(systemName: "cylinder.split.1x2")
                        .foregroundStyle(tab.database != nil ? .green : .secondary)
                }
            }
            .menuStyle(.borderedButton)
            .controlSize(.small)
            .font(barFont)
            .fixedSize()
            .help("切换当前查询使用的数据库")

            // 3. Schema Switcher (PostgreSQL only)
            if isPG, tab.database != nil {
                Menu {
                    ForEach(schemaList, id: \.self) { sch in
                        Button {
                            Task { await appState.switchTabSchema(tabID: tab.id, toSchema: sch) }
                        } label: {
                            HStack {
                                Text(sch)
                                if sch == (tab.schema ?? "public") {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Label {
                        Text(tab.schema ?? "public")
                            .lineLimit(1)
                    } icon: {
                        Image(systemName: "square.stack.3d.up")
                            .foregroundStyle(.indigo)
                    }
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .font(barFont)
                .fixedSize()
                .help("切换 PostgreSQL Schema")
            }

            Divider()
                .frame(height: 16)
                .padding(.horizontal, 2)

            // 4. Execution Controls: Native split Menu button (single chevron) + Run All when selecting
            HStack(spacing: 6) {
                Menu {
                    Button {
                        guard editorController.hasSelection else { return }
                        Task { await appState.runCurrentSQL(overrideSQL: editorController.selectedText) }
                    } label: {
                        Label("运行已选中的 SQL (⌘↩)", systemImage: "play.fill")
                    }
                    .disabled(!editorController.hasSelection)

                    Button {
                        let stmt = editorController.currentStatementAtCursor()
                        Task { await appState.runCurrentSQL(overrideSQL: stmt) }
                    } label: {
                        Label("运行当前光标语句 (⌥⌘↩)", systemImage: "text.cursor")
                    }
                    .disabled(!hasContent)

                    Button {
                        Task { await appState.runCurrentSQL(overrideSQL: nil) }
                    } label: {
                        Label("运行全部 SQL (⇧⌘↩)", systemImage: "forward.end.fill")
                    }
                    .disabled(!hasContent)

                    Divider()

                    Button {
                        let target = editorController.hasSelection
                            ? editorController.selectedText
                            : editorController.currentStatementAtCursor()
                        Task { await appState.runExplainSQL(overrideSQL: target, analyze: false) }
                    } label: {
                        Label("执行计划 EXPLAIN (⌘E)", systemImage: "bolt.horizontal")
                    }
                    .disabled(!hasContent)

                    if appState.engine(for: tab.connectionID) != .sqlite {
                        Button {
                            let target = editorController.hasSelection
                                ? editorController.selectedText
                                : editorController.currentStatementAtCursor()
                            Task { await appState.runExplainSQL(overrideSQL: target, analyze: true) }
                        } label: {
                            Label("实际执行分析 EXPLAIN ANALYZE", systemImage: "gauge.with.dots.needle.67percent")
                        }
                        .disabled(!hasContent)
                    }

                    if isPG {
                        Button {
                            let target = editorController.hasSelection
                                ? editorController.selectedText
                                : editorController.currentStatementAtCursor()
                            Task { await appState.runExplainSQL(overrideSQL: target, analyze: false, formatJSON: true) }
                        } label: {
                            Label("EXPLAIN (FORMAT JSON)", systemImage: "curlybraces")
                        }
                        .disabled(!hasContent)
                    }

                    Divider()

                    Button {
                        let target = editorController.hasSelection
                            ? editorController.selectedText
                            : editorController.currentStatementAtCursor()
                        Task { await appState.previewDMLChanges(overrideSQL: target, targetTabID: tab.id) }
                    } label: {
                        Label("预览变更 (Dry-Run)", systemImage: "eye.trianglebadge.exclamationmark")
                    }
                    .disabled(!hasContent)
                } label: {
                    let runCurrentDefault = appState.preferences.sqlRunShortcutScope == .currentStatement
                    Label(
                        editorController.hasSelection
                            ? "运行已选中"
                            : (runCurrentDefault ? "运行当前语句" : "运行全部"),
                        systemImage: "play.fill"
                    )
                } primaryAction: {
                    let override: String? = if editorController.hasSelection {
                        editorController.selectedText
                    } else if appState.preferences.sqlRunShortcutScope == .currentStatement {
                        editorController.currentStatementAtCursor()
                    } else {
                        nil
                    }
                    Task { await appState.runCurrentSQL(overrideSQL: override) }
                }
                .buttonStyle(.borderedProminent)
                .tint(currentProfile?.environment == .prod ? .red : nil)
                .controlSize(.small)
                .font(barFont)
                .fixedSize()
                .disabled(appState.runningQueriesByTab[tab.id] != nil || !hasContent)
                .help(
                    currentProfile?.environment == .prod
                        ? "当前为生产环境 (PROD)！请谨慎执行 SQL (⌘↩)"
                        : (editorController.hasSelection
                            ? "点击执行选中 SQL (⌘↩)，点击箭头展开更多执行选项"
                            : (appState.preferences.sqlRunShortcutScope == .currentStatement
                                ? "点击执行当前光标语句 (⌘↩)，⇧⌘↩ 执行全部，可在偏好设置中调整默认范围"
                                : "点击执行全部 SQL (⌘↩)，⌥⌘↩ 执行当前语句，可在偏好设置中调整默认范围"))
                )

                if editorController.hasSelection {
                    Button {
                        Task { await appState.runCurrentSQL(overrideSQL: nil) }
                    } label: {
                        Label("运行全部", systemImage: "forward.end.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .font(barFont)
                    .fixedSize()
                    .disabled(appState.runningQueriesByTab[tab.id] != nil || !hasContent)
                    .help("执行编辑器中的全部 SQL (⇧⌘↩)")
                }

                if appState.runningQueriesByTab[tab.id] != nil {
                    Button {
                        appState.cancelActiveQuery(tabID: tab.id)
                    } label: {
                        Label("停止", systemImage: "stop.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                    .font(barFont)
                    .fixedSize()
                    .help("中止当前正在执行的查询 (⌘.)")
                }

                Divider()
                    .frame(height: 16)
                    .padding(.horizontal, 2)

                // Transaction mode control
                Button {
                    Task { await appState.toggleTransactionMode(tabID: tab.id) }
                } label: {
                    Text(tab.manualTransactionMode ? "Tx: 手动" : "Tx: 自动")
                        .foregroundStyle(tab.manualTransactionMode ? Color.orange : Color.secondary)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .font(barFont)
                .fixedSize()
                .disabled(appState.runningQueriesByTab[tab.id] != nil || appState.isReadOnlyConnection(tab.connectionID))
                .help(tab.manualTransactionMode ? "当前为手动事务模式，点击切换回自动提交" : "当前为自动提交模式，点击切换为手动事务 (BEGIN)")

                if tab.manualTransactionMode {
                    Button {
                        Task { await appState.commitTransaction(tabID: tab.id) }
                    } label: {
                        Label("提交", systemImage: "checkmark")
                    }
                    .buttonStyle(.bordered)
                    .tint(tab.hasUncommittedTxChanges ? .orange : nil)
                    .controlSize(.small)
                    .font(barFont)
                    .fixedSize()
                    .disabled(appState.runningQueriesByTab[tab.id] != nil || !tab.hasUncommittedTxChanges)
                    .help(tab.hasUncommittedTxChanges ? "提交当前未提交的事务 (COMMIT)" : "当前事务暂无未提交的写操作")

                    Button {
                        Task { await appState.rollbackTransaction(tabID: tab.id) }
                    } label: {
                        Label("回滚", systemImage: "arrow.uturn.backward")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .font(barFont)
                    .fixedSize()
                    .disabled(appState.runningQueriesByTab[tab.id] != nil || !tab.hasUncommittedTxChanges)
                    .help(tab.hasUncommittedTxChanges ? "回滚当前未提交的事务 (ROLLBACK)" : "当前事务暂无未提交的写操作")
                }
            }

            Spacer(minLength: 8)

            // 5. Editor Utility Buttons (adaptive overflow on narrow windows)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Button {
                        if editorController.isFindBarVisible {
                            editorController.closeFind()
                        } else {
                            editorController.openFind(showReplace: false)
                        }
                    } label: {
                        Label("查找", systemImage: "magnifyingglass")
                    }
                    .help("查找 / 替换 (⌘F / ⌥⌘F)")

                    Button {
                        editorController.formatSelectionOrAll(isPostgreSQL: appState.isPostgreSQL(connectionID: tab.connectionID))
                    } label: {
                        Label("格式化", systemImage: "text.alignleft")
                    }
                    .help("格式化 SQL (⇧⌥F)")
                    .accessibilityLabel("格式化 SQL")

                    Button {
                        let target = editorController.hasSelection
                            ? editorController.selectedText
                            : editorController.currentStatementAtCursor()
                        Task { await appState.runExplainSQL(overrideSQL: target, targetTabID: tab.id) }
                    } label: {
                        Label("EXPLAIN", systemImage: "bolt.horizontal")
                    }
                    .disabled(appState.runningQueriesByTab[tab.id] != nil || !hasContent)
                    .help("查看执行计划 (⌘E)")

                    Menu {
                        if appState.sqlSnippets.isEmpty {
                            Text("暂无代码片段（可在偏好设置 ⌘, 中添加）")
                        } else {
                            ForEach(appState.sqlSnippets) { snippet in
                                Button {
                                    editorController.insertSnippet(snippet.body)
                                } label: {
                                    Text("\(snippet.trigger) — \(snippet.title)")
                                }
                            }
                        }
                    } label: {
                        Label("片段", systemImage: "curlybraces.square")
                    }
                    .menuStyle(.borderedButton)
                    .fixedSize()
                    .help("插入常用 SQL 代码片段（可在 ⌘, 偏好设置中自定义）")

                    Button {
                        saveQueryNameInput = tab.title
                        appState.showSaveQuerySheet = true
                    } label: {
                        Label("保存查询", systemImage: "bookmark")
                    }

                    Menu {
                        Button {
                            appState.openSQLFileIntoEditor()
                        } label: {
                            Label("打开 .sql 文件…", systemImage: "folder")
                        }
                        Button {
                            appState.saveCurrentSQLToFile()
                        } label: {
                            Label("导出为 .sql 文件…", systemImage: "square.and.arrow.down")
                        }
                    } label: {
                        Label("文件", systemImage: "doc.text")
                    }
                    .menuStyle(.borderedButton)
                    .fixedSize()
                }
                .fixedSize()

                HStack(spacing: 6) {
                    Button {
                        editorController.formatSelectionOrAll(isPostgreSQL: appState.isPostgreSQL(connectionID: tab.connectionID))
                    } label: {
                        Image(systemName: "text.alignleft")
                            .frame(minWidth: 16, minHeight: 15)
                    }
                    .help("格式化 SQL (⇧⌥F)")
                    .accessibilityLabel("格式化 SQL")

                    Button {
                        let target = editorController.hasSelection
                            ? editorController.selectedText
                            : editorController.currentStatementAtCursor()
                        Task { await appState.runExplainSQL(overrideSQL: target, targetTabID: tab.id) }
                    } label: {
                        Image(systemName: "bolt.horizontal")
                            .frame(minWidth: 16, minHeight: 15)
                    }
                    .disabled(appState.runningQueriesByTab[tab.id] != nil || !hasContent)
                    .help("查看执行计划 (⌘E)")

                    Menu {
                        Button {
                            if editorController.isFindBarVisible {
                                editorController.closeFind()
                            } else {
                                editorController.openFind(showReplace: false)
                            }
                        } label: {
                            Label("查找 / 替换 (⌘F)", systemImage: "magnifyingglass")
                        }
                        Menu("插入代码片段") {
                            if appState.sqlSnippets.isEmpty {
                                Text("暂无代码片段")
                            } else {
                                ForEach(appState.sqlSnippets) { snippet in
                                    Button("\(snippet.trigger) — \(snippet.title)") {
                                        editorController.insertSnippet(snippet.body)
                                    }
                                }
                            }
                        }
                        Button {
                            saveQueryNameInput = tab.title
                            appState.showSaveQuerySheet = true
                        } label: {
                            Label("保存查询…", systemImage: "bookmark")
                        }
                        Divider()
                        Button {
                            appState.openSQLFileIntoEditor()
                        } label: {
                            Label("打开 .sql 文件…", systemImage: "folder")
                        }
                        Button {
                            appState.saveCurrentSQLToFile()
                        } label: {
                            Label("导出为 .sql 文件…", systemImage: "square.and.arrow.down")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderedButton)
                    .fixedSize()
                    .help("更多编辑器操作")
                    .accessibilityLabel("更多编辑器操作")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .font(barFont)
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(.bar)
    }

    private var sqlTabBar: some View {
        let visibleSQLTabs = appState.sqlTabs.filter { !appState.detachedTabIDs.contains($0.id) }
        let allTabIDs: [UUID] = appState.designerTabs.map(\.id) + visibleSQLTabs.map(\.id)

        return HStack(spacing: 0) {
            ScrollViewReader { scrollProxy in
                HStack(spacing: 0) {
                    HorizontalWheelScrollView {
                        HStack(spacing: 5) {
                            HStack(spacing: 6) {
                                Image(systemName: "square.grid.2x2")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(appState.showingObjectBrowser ? Color.accentColor : .secondary)
                                Text("对象")
                                    .font(.system(size: 11.5, weight: appState.showingObjectBrowser ? .semibold : .medium))
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                            .background(
                                appState.showingObjectBrowser ? Color.accentColor.opacity(0.14) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                appState.showingObjectBrowser = true
                                appState.activeDesignerID = nil
                                if let connID = appState.selectedProfileID, let db = appState.selectedDatabase {
                                    Task {
                                        await appState.loadDatabaseObjects(
                                            connectionID: connID,
                                            database: db,
                                            schema: appState.selectedSchema
                                        )
                                    }
                                }
                            }
                            .id("__obj__")

                            ForEach(appState.designerTabs) { draft in
                                let isActive = !appState.showingObjectBrowser && appState.activeDesignerID == draft.id
                                HStack(spacing: 6) {
                                    Image(systemName: "pencil.and.list.clipboard")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(isActive ? Color.accentColor : .orange)
                                    Text(draft.tabTitle)
                                        .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                                        .lineLimit(1)
                                    if draft.hasUnsavedChanges {
                                        Circle()
                                            .fill(.orange)
                                            .frame(width: 6, height: 6)
                                    }
                                    Button {
                                        appState.closeDesignerTab(draft.id)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.horizontal, 10)
                                .frame(height: 26)
                                .background(
                                    isActive ? Color.accentColor.opacity(0.14) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 6)
                                )
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    appState.showingObjectBrowser = false
                                    appState.activeDesignerID = draft.id
                                }
                                .id(draft.id.uuidString)
                            }

                            ForEach(visibleSQLTabs) { tab in
                                let isActive = !appState.showingObjectBrowser && appState.activeDesignerID == nil && appState.activeTabID == tab.id
                                let tabIndex = appState.sqlTabs.firstIndex(where: { $0.id == tab.id }) ?? 0
                                let hasOtherUnpinned = appState.sqlTabs.contains { $0.id != tab.id && !$0.isPinned }
                                let hasRightUnpinned = tabIndex + 1 < appState.sqlTabs.count
                                    && appState.sqlTabs.suffix(from: tabIndex + 1).contains { !$0.isPinned }
                                let hasAnyUnpinned = appState.sqlTabs.contains { !$0.isPinned }

                                let tabProfile = appState.profile(for: tab.connectionID)
                                let tabEnv = tabProfile?.environment ?? .none

                                HStack(spacing: 6) {
                                    if tab.isPinned {
                                        Image(systemName: "pin.fill")
                                            .font(.system(size: 9.5))
                                            .foregroundStyle(.orange)
                                    }
                                    if appState.runningQueriesByTab[tab.id] != nil {
                                        ProgressView()
                                            .controlSize(.mini)
                                            .frame(width: 12, height: 12)
                                    } else {
                                        Image(systemName: tab.tableName != nil ? "tablecells" : "terminal")
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(isActive ? Color.accentColor : .secondary)
                                    }
                                    Text(tab.title)
                                        .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                                        .lineLimit(1)
                                        .frame(maxWidth: 180, alignment: .leading)
                                    if tab.hasUncommittedManualTransaction {
                                        Text("TX")
                                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(Color.orange, in: Capsule())
                                            .help("存在未提交的手动事务，请注意及时提交或回滚")
                                    }
                                    if tab.hasAnyPendingGridChanges || tab.isModified {
                                        Circle()
                                            .fill(
                                                !tab.pendingDeletes.isEmpty
                                                    ? .red
                                                    : (tab.isModified || !tab.pendingEdits.isEmpty ? .orange : .green)
                                            )
                                            .frame(width: 6, height: 6)
                                    }
                                    if !tab.isPinned {
                                        Button {
                                            appState.closeTab(tab.id)
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 9.5, weight: .semibold))
                                                .foregroundStyle(.secondary)
                                                .frame(width: 18, height: 18)
                                                .contentShape(Circle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("关闭标签页 \(tab.title)")
                                    }
                                }
                                .padding(.leading, 10)
                                .padding(.trailing, tab.isPinned ? 10 : 6)
                                .frame(height: 26)
                                .help([tabProfile?.name, tab.database.isEmpty ? nil : tab.database, tab.schema].compactMap { $0 }.joined(separator: " · "))
                                .background(
                                    isActive ? Color.accentColor.opacity(0.14) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 6)
                                )
                                .overlay(alignment: .top) {
                                    if tabEnv != .none {
                                        Capsule()
                                            .fill(tabEnv.tintColor.opacity(isActive ? 0.9 : 0.45))
                                            .frame(height: 2)
                                            .padding(.horizontal, 6)
                                    }
                                }
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .strokeBorder(
                                            draggingTabID == tab.id ? Color.accentColor.opacity(0.55) : Color.clear,
                                            lineWidth: 1
                                        )
                                )
                                .opacity(draggingTabID == tab.id ? 0.55 : 1.0)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    let now = Date()
                                    if lastTabTapID == tab.id,
                                       now.timeIntervalSince(lastTabTapTime) < 0.35,
                                       tab.tableName == nil {
                                        lastTabTapID = nil
                                        renameTabInput = tab.title
                                        renamingTabID = tab.id
                                    } else {
                                        lastTabTapID = tab.id
                                        lastTabTapTime = now
                                        if !isActive {
                                            appState.activeTabID = tab.id
                                            appState.activeDesignerID = nil
                                            appState.showingObjectBrowser = false
                                            Task { await appState.selectTab(tab.id) }
                                        }
                                    }
                                }
                                .onDrag {
                                    draggingTabID = tab.id
                                    return NSItemProvider(object: tab.id.uuidString as NSString)
                                }
                                .onDrop(
                                    of: [UTType.plainText],
                                    delegate: SQLTabDropDelegate(
                                        targetTabID: tab.id,
                                        draggingTabID: $draggingTabID,
                                        appState: appState
                                    )
                                )
                                .contextMenu {
                                    Button("拆出到独立窗口") {
                                        appState.detachTab(id: tab.id)
                                        openWindow(id: "detached-sql-tab", value: tab.id)
                                    }
                                    if tab.tableName == nil {
                                        Button("重命名标签页...") {
                                            renameTabInput = tab.title
                                            renamingTabID = tab.id
                                        }
                                    }
                                    Divider()
                                    Button(tab.isPinned ? "取消固定标签页" : "固定标签页") {
                                        appState.togglePinTab(tab.id)
                                    }
                                    if tab.tableName == nil {
                                        Button("复制查询标签页") {
                                            appState.duplicateTab(tab.id)
                                        }
                                    }
                                    Divider()
                                    Button("关闭标签页") {
                                        appState.closeTab(tab.id)
                                    }
                                    .disabled(tab.isPinned)
                                    Button("关闭其他标签页") {
                                        appState.closeOtherTabs(keeping: tab.id)
                                    }
                                    .disabled(!hasOtherUnpinned)
                                    Button("关闭右侧标签页") {
                                        appState.closeTabsToRight(of: tab.id)
                                    }
                                    .disabled(!hasRightUnpinned)
                                    Divider()
                                    Button("关闭所有未固定标签页") {
                                        appState.closeAllUnpinnedTabs()
                                    }
                                    .disabled(!hasAnyUnpinned)
                                }
                                .id(tab.id.uuidString)
                            }

                            if let connID = appState.selectedProfileID, appState.activeProfile?.engine.isSQL == true {
                                Button {
                                    appState.openNewQuery(
                                        connectionID: connID,
                                        database: appState.selectedDatabase ?? "",
                                        schema: appState.selectedSchema
                                    )
                                } label: {
                                    Image(systemName: "plus")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 24, height: 24)
                                        .contentShape(RoundedRectangle(cornerRadius: 6))
                                }
                                .buttonStyle(.plain)
                                .help("新建 SQL 查询标签页 (⌘T)")
                                .accessibilityLabel("新建 SQL 查询标签页")
                            }
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 36)
                    }
                    .onChange(of: appState.activeTabID) { _, newID in
                        if let newID {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                scrollProxy.scrollTo(newID.uuidString, anchor: .center)
                            }
                        }
                    }
                    .onChange(of: appState.activeDesignerID) { _, newID in
                        if let newID {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                scrollProxy.scrollTo(newID.uuidString, anchor: .center)
                            }
                        }
                    }

                    if allTabIDs.count > 1 {
                        Divider()
                            .frame(height: 16)
                            .padding(.horizontal, 4)

                        Menu {
                            if let connID = appState.selectedProfileID {
                                Button {
                                    appState.openNewQuery(
                                        connectionID: connID,
                                        database: appState.selectedDatabase ?? "",
                                        schema: appState.selectedSchema
                                    )
                                } label: {
                                    Label("新建查询标签页 (⌘T)", systemImage: "plus")
                                }
                                Divider()
                            }
                            ForEach(appState.designerTabs) { draft in
                                Button {
                                    appState.showingObjectBrowser = false
                                    appState.activeDesignerID = draft.id
                                } label: {
                                    Label(draft.tabTitle, systemImage: "pencil.and.list.clipboard")
                                }
                            }
                            ForEach(visibleSQLTabs) { tab in
                                Button {
                                    appState.activeTabID = tab.id
                                    appState.activeDesignerID = nil
                                    appState.showingObjectBrowser = false
                                    Task { await appState.selectTab(tab.id) }
                                } label: {
                                    Label(tab.title, systemImage: tab.tableName != nil ? "tablecells" : "terminal")
                                }
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Text("\(allTabIDs.count)")
                                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 8.5, weight: .semibold))
                            }
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .frame(height: 24)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .padding(.trailing, 6)
                        .help("查看并切换所有已打开的标签页")
                    }
                }
            }

            if let profile = appState.activeProfile,
               profile.environment != .none || profile.isReadOnly {
                ConnectionEnvironmentBadgesView(profile: profile)
                    .padding(.leading, 6)
                    .padding(.trailing, 10)
            }
        }
        .frame(height: 36)
        .background(.bar)
    }

}

/// 横向滚动容器：在 macOS 15+ 上使用原生 ScrollPosition + onScrollGeometryChange，将鼠标垂直滚轮直接映射为横向滚动
private struct HorizontalWheelScrollView<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(macOS 15.0, *) {
            ModernHorizontalWheelScrollView(content: content)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                content()
            }
        }
    }
}

@available(macOS 15.0, *)
private struct ModernHorizontalWheelScrollView<Content: View>: View {
    @ViewBuilder let content: () -> Content

    @State private var scrollPosition = ScrollPosition(edge: .leading)
    @State private var currentOffsetX: CGFloat = 0
    @State private var maxOffsetX: CGFloat = 0

    private struct Metrics: Equatable {
        let offsetX: CGFloat
        let maxX: CGFloat
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            content()
        }
        .scrollPosition($scrollPosition)
        .onScrollGeometryChange(for: Metrics.self) { geo in
            Metrics(
                offsetX: geo.contentOffset.x + geo.contentInsets.leading,
                maxX: max(0, geo.contentSize.width - geo.containerSize.width)
            )
        } action: { _, newMetrics in
            currentOffsetX = newMetrics.offsetX
            maxOffsetX = newMetrics.maxX
        }
        .background(
            WheelDeltaCaptureView { step in
                guard maxOffsetX > 0 else { return false }
                let targetX = min(max(0, currentOffsetX - step), maxOffsetX)
                currentOffsetX = targetX
                scrollPosition.scrollTo(x: targetX)
                return true
            }
        )
    }
}

private struct WheelDeltaCaptureView: NSViewRepresentable {
    var onVerticalWheel: (CGFloat) -> Bool

    func makeNSView(context: Context) -> CaptureNSView {
        let view = CaptureNSView()
        view.onVerticalWheel = onVerticalWheel
        return view
    }

    func updateNSView(_ nsView: CaptureNSView, context: Context) {
        nsView.onVerticalWheel = onVerticalWheel
    }

    static func dismantleNSView(_ nsView: CaptureNSView, coordinator: ()) {
        nsView.teardownMonitor()
    }

    final class CaptureNSView: NSView {
        var onVerticalWheel: ((CGFloat) -> Bool)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                installMonitorIfNeeded()
            } else {
                teardownMonitor()
            }
        }

        deinit {
            teardownMonitor()
        }

        private func installMonitorIfNeeded() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self,
                      let window = self.window,
                      event.window === window
                else {
                    return event
                }
                let locInSelf = self.convert(event.locationInWindow, from: nil)
                guard self.bounds.contains(locInSelf) else {
                    return event
                }
                let rawY = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY
                let rawX = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.deltaX
                guard abs(rawY) > abs(rawX), rawY != 0 else {
                    return event
                }
                let step: CGFloat = event.hasPreciseScrollingDeltas ? rawY : rawY * 32
                if self.onVerticalWheel?(step) == true {
                    return nil
                }
                return event
            }
        }

        func teardownMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}

@MainActor
private struct SQLTabDropDelegate: DropDelegate {
    let targetTabID: UUID
    @Binding var draggingTabID: UUID?
    let appState: AppState

    func dropEntered(info: DropInfo) {
        guard let sourceID = draggingTabID, sourceID != targetTabID else { return }
        withAnimation(.easeInOut(duration: 0.16)) {
            appState.moveTab(fromID: sourceID, toID: targetTabID)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingTabID = nil
        return true
    }
}
