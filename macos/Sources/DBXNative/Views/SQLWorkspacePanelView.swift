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
    @State private var draggingTabID: UUID? = nil

    var body: some View {
        VStack(spacing: 0) {
            sqlTabBar
            Divider()

            if appState.showingObjectBrowser {
                ObjectBrowserView(appState: appState)
            } else if let designerID = appState.activeDesignerID,
                      let currentDraft = appState.designerTabs.first(where: { $0.id == designerID }) {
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
            } else if let tab = appState.activeTab {
                if tab.tableName != nil {
                    SQLResultPanelView(
                        appState: appState,
                        tabID: tab.id,
                        editorController: editorController,
                        resultDisplayBridge: resultDisplayBridge,
                        mode: .table
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VSplitView {
                        VStack(spacing: 0) {
                            sqlEditorToolbar(tab: tab)

                            Divider()

                            if editorController.isFindBarVisible {
                                SQLFindReplaceBar(controller: editorController)
                                Divider()
                            }

                            SQLTextEditor(
                                text: $appState.sqlText,
                                controller: editorController,
                                fontSize: CGFloat(appState.preferences.editorFontSize),
                                autoCompletionEnabled: appState.preferences.autoCompletionEnabled,
                                autoClosePairs: appState.preferences.autoClosePairs,
                                autoSpaceAfterCompletion: appState.preferences.autoSpaceAfterCompletion,
                                functionCompletionWithParams: appState.preferences.functionCompletionWithParams,
                                autoAddTableAlias: appState.preferences.autoAddTableAlias,
                                preferredTableAlias: appState.preferences.preferredTableAlias,
                                completionItems: appState.sqlCompletionItems,
                                columnsByTable: appState.columnsByTableForCurrentContext,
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
                        }
                        .frame(maxWidth: .infinity, minHeight: 140, idealHeight: 200)
                        .onChange(of: appState.findBarTriggerToken) { _, _ in
                            editorController.openFind(showReplace: appState.findBarShowReplace)
                        }

                        SQLResultPanelView(
                            appState: appState,
                            tabID: tab.id,
                            editorController: editorController,
                            resultDisplayBridge: resultDisplayBridge,
                            mode: .query
                        )
                        .frame(maxWidth: .infinity, minHeight: 260, maxHeight: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ContentUnavailableView(
                    "暂无打开的标签页",
                    systemImage: "doc.text",
                    description: Text("点击左侧数据表，或点击上方“+”新建 SQL 查询。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: appState.activeTabID) { _, _ in
            editorController.selectedText = ""
            resultDisplayBridge.filteredCache = nil
            if editorController.isFindBarVisible {
                editorController.recomputeMatches(selectNearest: false)
            }
        }
        .sheet(isPresented: $appState.showSaveQuerySheet) {
            saveQuerySheet
        }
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
                    appState.saveCurrentQuery(name: saveQueryNameInput)
                    appState.showSaveQuerySheet = false
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(saveQueryNameInput.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(14)
        }
        .frame(width: 400, height: 190)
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
                        Task { await appState.runExplainSQL(overrideSQL: target) }
                    } label: {
                        Label("执行计划 EXPLAIN (⌘E)", systemImage: "bolt.horizontal")
                    }
                    .disabled(!hasContent)
                } label: {
                    Label(
                        editorController.hasSelection ? "运行已选中" : "运行全部",
                        systemImage: "play.fill"
                    )
                } primaryAction: {
                    let override = editorController.hasSelection ? editorController.selectedText : nil
                    Task { await appState.runCurrentSQL(overrideSQL: override) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .font(barFont)
                .fixedSize()
                .disabled(appState.isBusy || !hasContent)
                .help(editorController.hasSelection ? "点击执行选中 SQL (⌘↩)，点击箭头展开更多执行选项" : "点击执行全部 SQL (⌘↩)，点击箭头展开更多执行选项")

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
                    .disabled(appState.isBusy || !hasContent)
                    .help("执行编辑器中的全部 SQL (⇧⌘↩)")
                }

                if appState.isQueryRunning {
                    Button {
                        appState.cancelActiveQuery()
                    } label: {
                        Label("停止", systemImage: "stop.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                    .font(barFont)
                    .fixedSize()
                    .help("中止当前正在执行的查询")
                }

                Divider()
                    .frame(height: 16)
                    .padding(.horizontal, 2)

                // Transaction mode control
                Button {
                    Task { await appState.toggleTransactionMode() }
                } label: {
                    Text(tab.manualTransactionMode ? "Tx: 手动" : "Tx: 自动")
                        .foregroundStyle(tab.manualTransactionMode ? Color.orange : Color.secondary)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .font(barFont)
                .fixedSize()
                .disabled(appState.isBusy || appState.isReadOnlyConnection(tab.connectionID))
                .help(tab.manualTransactionMode ? "当前为手动事务模式，点击切换回自动提交" : "当前为自动提交模式，点击切换为手动事务 (BEGIN)")

                if tab.manualTransactionMode {
                    Button {
                        Task { await appState.commitTransaction() }
                    } label: {
                        Label("提交", systemImage: "checkmark")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .font(barFont)
                    .fixedSize()
                    .disabled(appState.isBusy)
                    .help("提交当前事务 (COMMIT)")

                    Button {
                        Task { await appState.rollbackTransaction() }
                    } label: {
                        Label("回滚", systemImage: "arrow.uturn.backward")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .font(barFont)
                    .fixedSize()
                    .disabled(appState.isBusy)
                    .help("回滚当前事务 (ROLLBACK)")
                }
            }

            Spacer(minLength: 8)

            // 5. Editor Utility Buttons (uniform font & height)
            Group {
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
                .help("格式化 SQL (⇧⌘F)")

                Button {
                    let target = editorController.hasSelection
                        ? editorController.selectedText
                        : editorController.currentStatementAtCursor()
                    Task { await appState.runExplainSQL(overrideSQL: target) }
                } label: {
                    Label("EXPLAIN", systemImage: "bolt.horizontal")
                }
                .disabled(appState.isBusy || !hasContent)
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
            .buttonStyle(.bordered)
            .controlSize(.small)
            .font(barFont)
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(.bar)
    }

    private var sqlTabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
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

                ForEach(appState.designerTabs) { draft in
                    let isActive = !appState.showingObjectBrowser && appState.activeDesignerID == draft.id
                    HStack(spacing: 6) {
                        Image(systemName: "pencil.and.list.clipboard")
                            .font(.system(size: 11.5))
                            .foregroundStyle(isActive ? Color.accentColor : .orange)
                        Text(draft.tabTitle)
                            .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                            .lineLimit(1)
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
                }

                ForEach(appState.sqlTabs.filter { !appState.detachedTabIDs.contains($0.id) }) { tab in
                    let isActive = !appState.showingObjectBrowser && appState.activeDesignerID == nil && appState.activeTabID == tab.id
                    let tabIndex = appState.sqlTabs.firstIndex(where: { $0.id == tab.id }) ?? 0
                    let hasOtherUnpinned = appState.sqlTabs.contains { $0.id != tab.id && !$0.isPinned }
                    let hasRightUnpinned = tabIndex + 1 < appState.sqlTabs.count
                        && appState.sqlTabs.suffix(from: tabIndex + 1).contains { !$0.isPinned }
                    let hasAnyUnpinned = appState.sqlTabs.contains { !$0.isPinned }

                    HStack(spacing: 6) {
                        if tab.isPinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.orange)
                        }
                        Image(systemName: tab.tableName != nil ? "tablecells" : "terminal")
                            .font(.system(size: 11.5))
                            .foregroundStyle(isActive ? Color.accentColor : .secondary)
                        Text(tab.title)
                            .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                            .lineLimit(1)
                        if !tab.pendingEdits.isEmpty || !tab.pendingInserts.isEmpty {
                            Circle()
                                .fill(tab.pendingEdits.isEmpty ? .green : .orange)
                                .frame(width: 6, height: 6)
                        }
                        if !tab.isPinned {
                            Button {
                                appState.closeTab(tab.id)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(
                        isActive ? Color.accentColor.opacity(0.14) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6)
                    )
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
                        Task { await appState.selectTab(tab.id) }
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
                }

                if let connID = appState.selectedProfileID {
                    Button {
                        appState.openNewQuery(connectionID: connID, database: appState.selectedDatabase ?? "", schema: appState.selectedSchema)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.plain)
                    .help("新建查询标签页 (⌘T)")
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 36)
        }
        .background(.bar)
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
