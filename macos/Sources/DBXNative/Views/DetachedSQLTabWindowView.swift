import AppKit
import SwiftUI

/// 独立窗口承载的 SQL 查询/表数据标签页（支持双屏、全屏与一键归位回主窗口）
struct DetachedSQLTabWindowView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState
    let tabID: UUID

    @State private var editorController = SQLEditorController()
    @State private var resultDisplayBridge = ResultDisplayBridge()

    private var tab: SQLWorkspaceTab? {
        appState.sqlTabs.first(where: { $0.id == tabID })
    }

    private var tabTitle: String {
        guard let tab else { return "SQL 工作区" }
        let connName = appState.profile(for: tab.connectionID)?.name ?? ""
        let dbPart = tab.database.map { $0.isEmpty ? "" : " · \($0)" } ?? ""
        return "\(tab.title)\(connName.isEmpty ? "" : " — \(connName)\(dbPart)")"
    }

    private var sqlTextBinding: Binding<String> {
        Binding(
            get: {
                appState.sqlTabs.first(where: { $0.id == tabID })?.sqlText ?? ""
            },
            set: { newValue in
                if let idx = appState.sqlTabs.firstIndex(where: { $0.id == tabID }) {
                    guard appState.sqlTabs[idx].sqlText != newValue else { return }
                    appState.sqlTabs[idx].sqlText = newValue
                    if appState.sqlTabs[idx].tableName == nil {
                        appState.schedulePersistSessionTabs()
                    }
                }
            }
        )
    }

    var body: some View {
        Group {
            if let tab {
                VStack(spacing: 0) {
                    detachedHeaderBar(tab: tab)
                    Divider()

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
                        let tabEngine = appState.engine(for: tab.connectionID)
                        VSplitView {
                            VStack(spacing: 0) {
                                if editorController.isFindBarVisible {
                                    SQLFindReplaceBar(controller: editorController)
                                    Divider()
                                }
                                if editorController.isGoToLineVisible {
                                    SQLGoToLineBar(controller: editorController)
                                    Divider()
                                }
                                SQLTextEditor(
                                    text: sqlTextBinding,
                                    tabID: tab.id,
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
                                    completionItems: appState.sqlCompletionItems(for: tab),
                                    columnsByTable: appState.columnsByTable(for: tab),
                                    onAnalyzeDiagnostics: { [backend = appState.backend] sql in
                                        backend.analyzeSQLDiagnostics(engine: tabEngine, sql: sql)
                                    },
                                    onRequestTableColumns: { tableName in
                                        Task { await appState.ensureColumnsLoadedForCompletion(tableName: tableName, tabID: tab.id) }
                                    },
                                    onSelectionChange: { sel in
                                        editorController.selectedText = sel
                                    },
                                    onExecuteAll: {
                                        Task { await appState.runCurrentSQL(overrideSQL: nil, targetTabID: tab.id) }
                                    },
                                    onExplain: { sql in
                                        Task { await appState.runExplainSQL(overrideSQL: sql, targetTabID: tab.id) }
                                    },
                                    onExecute: { selectedSQL in
                                        Task { await appState.runCurrentSQL(overrideSQL: selectedSQL, targetTabID: tab.id) }
                                    }
                                )
                                .clipped()
                                .frame(maxWidth: .infinity, minHeight: 120, idealHeight: 200)
                            }
                            .frame(maxWidth: .infinity, minHeight: 150, idealHeight: 220)
                            .onAppear {
                                editorController.runCurrentStatementByDefault = (appState.preferences.sqlRunShortcutScope == .currentStatement)
                                editorController.statementAtCursorResolver = { [backend = appState.backend] sql, offset in
                                    backend.findSQLStatementAtCursor(engine: tabEngine, sql: sql, utf16Offset: offset)
                                }
                            }
                            .onChange(of: appState.preferences.sqlRunShortcutScope) { _, newScope in
                                editorController.runCurrentStatementByDefault = (newScope == .currentStatement)
                            }
                            .onChange(of: appState.errorJumpToken) { _, _ in
                                if appState.errorJumpTabID == tab.id, let loc = appState.errorJumpLocation {
                                    editorController.jumpToErrorLocation(loc)
                                }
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
                }
            } else {
                ContentUnavailableView(
                    "标签页已关闭",
                    systemImage: "doc.text",
                    description: Text("该标签页已从工作区移除，可关闭此窗口。")
                )
            }
        }
        .frame(minWidth: 900, minHeight: 600)
        .navigationTitle(tabTitle)
        .onAppear {
            appState.detachTab(id: tabID)
        }
        .onDisappear {
            appState.reattachTab(id: tabID)
        }
        .sheet(item: Binding(
            get: { appState.pendingSQLParameterRequest?.targetTabID == tabID ? appState.pendingSQLParameterRequest : nil },
            set: { if $0 == nil && appState.pendingSQLParameterRequest?.targetTabID == tabID { appState.pendingSQLParameterRequest = nil } }
        )) { req in
            SQLParameterPromptSheet(
                request: req,
                initialValues: appState.lastSQLParameterValues
            ) { entries, substitutedSQL in
                for entry in entries {
                    appState.lastSQLParameterValues[entry.name] = entry.value
                }
                Task {
                    await appState.runCurrentSQL(
                        overrideSQL: substitutedSQL,
                        bypassParameterPrompt: true,
                        targetTabID: req.targetTabID
                    )
                }
            }
        }
        .alert(
            appState.profile(for: appState.sqlTabs.first(where: { $0.id == tabID })?.connectionID ?? "")?.environment == .prod
                ? "[PROD] 高危 SQL 操作确认"
                : "高危 SQL 操作确认",
            isPresented: Binding(
                get: { appState.pendingDangerousSQL != nil && appState.pendingDangerousTabID == tabID },
                set: { if !$0 && appState.pendingDangerousTabID == tabID { appState.cancelDangerousSQL() } }
            ),
            presenting: appState.currentDangerousSQLSnapshot
        ) { snapshot in
            Button("取消", role: .cancel) {
                appState.cancelDangerousSQL()
            }
            if snapshot.supportsDMLDryRun {
                Button("预览变更 (Dry-Run)") {
                    let sqlToPreview = snapshot.sql
                    appState.cancelDangerousSQL()
                    Task { await appState.previewDMLChanges(overrideSQL: sqlToPreview, targetTabID: tabID) }
                }
            }
            Button("确认执行", role: .destructive) {
                Task { await appState.confirmAndRunDangerousSQL(snapshot: snapshot) }
            }
        } message: { snapshot in
            let isProd = appState.profile(for: appState.sqlTabs.first(where: { $0.id == tabID })?.connectionID ?? "")?.environment == .prod
            if isProd {
                Text("⚠️ 当前连接为生产环境 (PROD)，请务必核对后再执行！\n\n\(snapshot.reason)")
            } else {
                Text(snapshot.reason)
            }
        }
    }

    @ViewBuilder
    private func detachedHeaderBar(tab: SQLWorkspaceTab) -> some View {
        let profile = appState.profile(for: tab.connectionID)
        let isRunning = appState.runningQueriesByTab[tab.id] != nil
        let selectedSQL = editorController.selectedText.trimmingCharacters(in: .whitespacesAndNewlines)

        HStack(spacing: 8) {
            Image(systemName: tab.tableName != nil ? "tablecells" : "terminal")
                .font(.system(size: 12))
                .foregroundStyle(Color.accentColor)
            Text(tab.title)
                .font(.system(size: 12.5, weight: .semibold))
                .lineLimit(1)

            if let profile {
                Text("\(profile.name)\(tab.database.map { $0.isEmpty ? "" : " · \($0)" } ?? "")\(tab.schema.map { $0.isEmpty ? "" : ".\($0)" } ?? "")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                ConnectionEnvironmentBadgesView(profile: profile)
            }

            Spacer()

            if tab.tableName == nil {
                if isRunning {
                    Button {
                        appState.cancelActiveQuery(tabID: tab.id)
                    } label: {
                        Label("停止", systemImage: "stop.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                } else {
                    let runCurrentDefault = appState.preferences.sqlRunShortcutScope == .currentStatement
                    let runLabel = !selectedSQL.isEmpty ? "运行选中" : (runCurrentDefault ? "运行当前 (⌘↩)" : "运行全部 (⌘↩)")
                    Button {
                        let override: String? = if !selectedSQL.isEmpty {
                            selectedSQL
                        } else if runCurrentDefault {
                            editorController.currentStatementAtCursor()
                        } else {
                            nil
                        }
                        Task {
                            await appState.runCurrentSQL(
                                overrideSQL: override,
                                targetTabID: tab.id
                            )
                        }
                    } label: {
                        Label(runLabel, systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(profile?.environment == .prod ? .red : nil)
                    .controlSize(.small)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!tab.hasSQLContent)
                }

                Button {
                    Task { await appState.toggleTransactionMode(tabID: tab.id) }
                } label: {
                    Text(tab.manualTransactionMode ? "Tx: 手动" : "Tx: 自动")
                        .foregroundStyle(tab.manualTransactionMode ? Color.orange : Color.secondary)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isRunning || appState.isReadOnlyConnection(tab.connectionID))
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
                    .disabled(isRunning || !tab.hasUncommittedTxChanges)
                    .help("提交当前事务 (COMMIT)")

                    Button {
                        Task { await appState.rollbackTransaction(tabID: tab.id) }
                    } label: {
                        Label("回滚", systemImage: "arrow.uturn.backward")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isRunning || !tab.hasUncommittedTxChanges)
                    .help("回滚当前事务 (ROLLBACK)")
                }

                Divider()
                    .frame(height: 16)

                Button {
                    editorController.openFind(showReplace: false)
                } label: {
                    Label("查找", systemImage: "magnifyingglass")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("查找 (⌘F)")

                Button {
                    let isPG = appState.isPostgreSQL(connectionID: tab.connectionID)
                    editorController.formatSelectionOrAll(isPostgreSQL: isPG)
                } label: {
                    Label("格式化", systemImage: "text.alignleft")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!tab.hasSQLContent)
                .help("格式化 SQL (⇧⌥F)")

                Button {
                    Task {
                        await appState.runExplainSQL(
                            overrideSQL: selectedSQL.isEmpty ? nil : selectedSQL,
                            targetTabID: tab.id
                        )
                    }
                } label: {
                    Label("EXPLAIN", systemImage: "waveform.path.ecg")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isRunning || !tab.hasSQLContent)
                .help("查看执行计划 (⌘E)")
            } else {
                Button {
                    Task { await appState.runCurrentSQL(overrideSQL: nil, targetTabID: tab.id) }
                } label: {
                    Label("刷新表", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Button {
                appState.reattachTab(id: tab.id, activate: true)
                dismiss()
            } label: {
                Label("归位主窗口", systemImage: "arrow.down.right.and.arrow.up.left")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("关闭独立窗口并将此标签页合回主窗口")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }
}
