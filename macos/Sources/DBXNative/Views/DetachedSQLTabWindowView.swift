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
                    appState.sqlTabs[idx].sqlText = newValue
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
                        VSplitView {
                            VStack(spacing: 0) {
                                if editorController.isFindBarVisible {
                                    SQLFindReplaceBar(controller: editorController)
                                    Divider()
                                }
                                SQLTextEditor(
                                    text: sqlTextBinding,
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
                                        editorController.selectedText = sel
                                    },
                                    onExecuteAll: {
                                        Task { await appState.runCurrentSQL(overrideSQL: nil, targetTabID: tab.id) }
                                    },
                                    onExplain: { sql in
                                        Task { await appState.runExplainSQL(overrideSQL: sql) }
                                    },
                                    onExecute: { selectedSQL in
                                        Task { await appState.runCurrentSQL(overrideSQL: selectedSQL, targetTabID: tab.id) }
                                    }
                                )
                                .clipped()
                                .frame(maxWidth: .infinity, minHeight: 120, idealHeight: 200)
                            }
                            .frame(maxWidth: .infinity, minHeight: 150, idealHeight: 220)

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
                    Button {
                        Task {
                            await appState.runCurrentSQL(
                                overrideSQL: selectedSQL.isEmpty ? nil : selectedSQL,
                                targetTabID: tab.id
                            )
                        }
                    } label: {
                        Label(selectedSQL.isEmpty ? "运行 (⌘↵)" : "运行选中", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!tab.hasSQLContent)
                }

                Button {
                    editorController.openFind(showReplace: false)
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("查找 (⌘F)")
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
