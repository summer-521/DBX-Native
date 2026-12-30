import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Bindable var appState: AppState
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var showExportPopover: Bool = false
    @State private var editorController = SQLEditorController()
    @State private var resultDisplayBridge = ResultDisplayBridge()
    @State private var isSQLiteFileDropTargeted: Bool = false

    nonisolated private static let sqliteFileExtensions: Set<String> = ["db", "sqlite", "sqlite3", "db3", "s3db"]

    private var windowTitle: String {
        appState.activeProfile?.name ?? "DBX Native"
    }

    private var windowSubtitle: String {
        guard let profile = appState.activeProfile else {
            return "MySQL · MariaDB · PostgreSQL · SQLite · Redis"
        }
        if profile.engine.isLocalFile {
            return "\(profile.engine.displayName) · \(profile.displayAddress)"
        }
        if let db = appState.selectedDatabase, !db.isEmpty {
            if let schema = appState.selectedSchema, !schema.isEmpty, profile.engine == .postgresql {
                return "\(profile.engine.displayName) · \(db).\(schema)"
            }
            return "\(profile.engine.displayName) · \(db)"
        }
        return "\(profile.engine.displayName) · \(profile.displayAddress)"
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarPanelView(appState: appState)
                .navigationSplitViewColumnWidth(min: 230, ideal: 270, max: 360)
        } detail: {
            workspaceView
                .inspector(isPresented: $appState.showInspector) {
                    InspectorPanelView(appState: appState, resultDisplayBridge: resultDisplayBridge)
                        .inspectorColumnWidth(min: 260, ideal: 310, max: 420)
                }
        }
        .navigationTitle(windowTitle)
        .navigationSubtitle(windowSubtitle)
        .overlay {
            if isSQLiteFileDropTargeted {
                ZStack {
                    Color.accentColor.opacity(0.08)
                    VStack(spacing: 10) {
                        Image(systemName: "internaldrive.fill")
                            .font(.system(size: 36))
                            .foregroundStyle(Color.accentColor)
                        Text("松开以打开 SQLite 数据库文件")
                            .font(.headline)
                        Text("支持 .db / .sqlite / .sqlite3")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(0.6), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    )
                }
                .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isSQLiteFileDropTargeted) { providers in
            handleDroppedSQLiteFiles(providers)
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    appState.beginCreateConnection()
                } label: {
                    Label("新建连接", systemImage: "plus")
                }
                .help("新建 MySQL、MariaDB、PostgreSQL 或 Redis 连接")
            }

            ToolbarItemGroup(placement: .primaryAction) {
                if appState.activeProfile?.engine.isSQL == true {
                    SQLRunToolbarButton(appState: appState, editorController: editorController)

                    Button {
                        showExportPopover.toggle()
                    } label: {
                        Label("导出", systemImage: "square.and.arrow.up")
                    }
                    .disabled(appState.queryResult == nil)
                    .help("导出当前查询结果")
                    .popover(isPresented: $showExportPopover, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 4) {
                            Button {
                                showExportPopover = false
                                appState.exportOptionsTriggerToken += 1
                            } label: {
                                Label("高级导出选项…", systemImage: "slider.horizontal.3")
                                    .fontWeight(.medium)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Divider()
                                .padding(.vertical, 2)

                            Button {
                                showExportPopover = false
                                appState.exportCurrentResult(format: .csv)
                            } label: {
                                Label("快捷导出 CSV…", systemImage: "tablecells")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                showExportPopover = false
                                appState.exportCurrentResult(format: .xlsx)
                            } label: {
                                Label("快捷导出 Excel (.xlsx)…", systemImage: "tablecells.badge.ellipsis")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                showExportPopover = false
                                appState.exportCurrentResult(format: .json)
                            } label: {
                                Label("快捷导出 JSON…", systemImage: "curlybraces")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                showExportPopover = false
                                appState.exportCurrentResult(format: .sqlInsert)
                            } label: {
                                Label("快捷导出 SQL INSERT…", systemImage: "doc.plaintext")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(8)
                        .frame(width: 220)
                    }
                }

                Button {
                    appState.showBackgroundTasksPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        if appState.activeBackgroundTaskCount > 0 {
                            ProgressView().controlSize(.mini)
                            Text("\(appState.activeBackgroundTaskCount)")
                                .font(.caption.monospacedDigit().weight(.semibold))
                        } else {
                            Image(systemName: "tray.and.arrow.down")
                        }
                    }
                }
                .help("后台任务中心（查看进度、取消任务与日志回看）")
                .popover(isPresented: $appState.showBackgroundTasksPopover, arrowEdge: .bottom) {
                    BackgroundTaskCenterPopover(appState: appState)
                }

                Button {
                    appState.showQuickSwitcher.toggle()
                } label: {
                    Label("快速跳转", systemImage: "magnifyingglass")
                }
                .help("全局快速跳转 (⌘K)")

                if let active = appState.activeProfile, !active.engine.isLocalFile {
                    Button {
                        appState.processMonitorConnection = active
                    } label: {
                        Label("进程监控", systemImage: "waveform.path.ecg")
                    }
                    .help("查看当前连接的活动进程与慢查询")
                }

                Button {
                    appState.showInspector.toggle()
                } label: {
                    Label("检查器", systemImage: "sidebar.right")
                }
                .help("显示或隐藏右侧表结构与行详情")
            }
        }
        .sheet(isPresented: $appState.showConnectionSheet) {
            ConnectionEditorSheet(appState: appState)
        }
        .sheet(isPresented: $appState.showInsertRowSheet) {
            InsertRowSheet(appState: appState)
        }
        .sheet(item: $appState.createDatabaseTarget) { conn in
            CreateDatabaseSheet(appState: appState, connection: conn)
        }
        .sheet(item: $appState.editDatabaseTarget) { target in
            EditDatabaseSheet(appState: appState, target: target)
        }
        .sheet(item: $appState.visibleDatabasesTarget) { conn in
            VisibleDatabasesSheet(appState: appState, connection: conn)
        }
        .sheet(item: $appState.importTarget) { target in
            ImportDataSheet(appState: appState, target: target)
        }
        .sheet(item: $appState.runSQLFileTarget) { target in
            RunSQLFileSheet(appState: appState, target: target)
        }
        .sheet(item: $appState.databaseDocTarget) { target in
            DatabaseDocExportSheet(appState: appState, target: target)
        }
        .sheet(item: $appState.erDiagramTarget) { target in
            ERDiagramSheet(appState: appState, target: target)
        }
        .sheet(item: $appState.databaseBackupTarget) { target in
            DatabaseBackupSheet(appState: appState, target: target)
        }
        .sheet(item: $appState.dataTransferTarget) { target in
            DataTransferSheet(appState: appState, target: target)
        }
        .sheet(item: $appState.mockDataTarget) { target in
            MockDataGeneratorSheet(appState: appState, target: target)
        }
        .sheet(item: $appState.pendingSQLParameterRequest) { req in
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
        .sheet(isPresented: $appState.showQuickSwitcher) {
            QuickSwitcherSheet(appState: appState) {
                if let active = appState.activeProfile {
                    DispatchQueue.main.async {
                        appState.processMonitorConnection = active
                    }
                }
            }
        }
        .sheet(item: $appState.processMonitorConnection) { conn in
            ProcessMonitorSheet(appState: appState, connection: conn)
        }
        .alert(
            "高危 SQL 操作确认",
            isPresented: Binding(
                get: { appState.pendingDangerousSQL != nil },
                set: { if !$0 { appState.cancelDangerousSQL() } }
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
                    Task { await appState.previewDMLChanges(overrideSQL: sqlToPreview) }
                }
            }
            Button("确认执行", role: .destructive) {
                Task { await appState.confirmAndRunDangerousSQL(snapshot: snapshot) }
            }
        } message: { snapshot in
            Text(snapshot.reason)
        }
        .alert(
            appState.pendingSSHHostKeyPrompt?.isChanged == true ? "SSH 主机指纹已变更" : "确认 SSH 主机指纹",
            isPresented: Binding(
                get: { appState.pendingSSHHostKeyPrompt != nil },
                set: { if !$0 { appState.cancelPendingSSHHostKey() } }
            ),
            presenting: appState.currentSSHHostKeyAlertPayload
        ) { payload in
            Button("取消", role: .cancel) {
                appState.cancelPendingSSHHostKey()
            }
            Button(
                payload.prompt.isChanged ? "更新指纹并继续" : "信任并继续",
                role: payload.prompt.isChanged ? .destructive : nil
            ) {
                Task { await appState.confirmPendingSSHHostKey(payload: payload) }
            }
        } message: { payload in
            if let prev = payload.prompt.previousFingerprint {
                Text("警告：服务器 \(payload.prompt.host):\(payload.prompt.port)（\(payload.prompt.algorithm)）的主机指纹已发生变化，可能存在中间人攻击。\n原指纹：\(prev)\n新指纹：\(payload.prompt.fingerprint)")
            } else {
                Text("首次连接 SSH 主机 \(payload.prompt.host):\(payload.prompt.port)（\(payload.prompt.algorithm)）。\nSHA-256 指纹：\(payload.prompt.fingerprint)\n确认信任并保存该指纹后继续连接吗？")
            }
        }
        .alert(
            "存在未保存的表格修改",
            isPresented: Binding(
                get: { appState.pendingGridDiscardPrompt != nil },
                set: { if !$0 { appState.pendingGridDiscardPrompt = nil } }
            ),
            presenting: appState.pendingGridDiscardPrompt
        ) { prompt in
            Button("取消", role: .cancel) {
                appState.pendingGridDiscardPrompt = nil
            }
            Button("放弃修改并\(prompt.actionName)", role: .destructive) {
                let action = prompt.onDiscard
                appState.pendingGridDiscardPrompt = nil
                Task { await action() }
            }
        } message: { prompt in
            Text(prompt.message)
        }
        .alert(
            appState.pendingTransactionPrompt?.title ?? "存在未提交的手动事务",
            isPresented: Binding(
                get: { appState.pendingTransactionPrompt != nil },
                set: { if !$0 { appState.pendingTransactionPrompt = nil } }
            ),
            presenting: appState.pendingTransactionPrompt
        ) { prompt in
            Button("提交事务并\(prompt.actionName)") {
                let action = prompt.onCommitAndProceed
                appState.pendingTransactionPrompt = nil
                Task { await action() }
            }
            Button("回滚事务并\(prompt.actionName)", role: .destructive) {
                let action = prompt.onRollbackAndProceed
                appState.pendingTransactionPrompt = nil
                Task { await action() }
            }
            Button("取消", role: .cancel) {
                appState.pendingTransactionPrompt = nil
            }
        } message: { prompt in
            Text(prompt.message)
        }
        .alert(
            appState.pendingRowDeletePrompt?.title ?? "确认删除数据行？",
            isPresented: Binding(
                get: { appState.pendingRowDeletePrompt != nil },
                set: { if !$0 { appState.pendingRowDeletePrompt = nil } }
            ),
            presenting: appState.pendingRowDeletePrompt
        ) { prompt in
            Button("取消", role: .cancel) {
                appState.pendingRowDeletePrompt = nil
            }
            Button("确认删除", role: .destructive) {
                let action = prompt.onConfirm
                appState.pendingRowDeletePrompt = nil
                Task { await action() }
            }
        } message: { prompt in
            Text(prompt.message)
        }
    }

    // MARK: - 主工作区

    @ViewBuilder
    private var workspaceView: some View {
        if let profile = appState.activeProfile {
            VStack(spacing: 0) {
                if profile.environment != .none || profile.isReadOnly {
                    environmentBanner(for: profile)
                }
                if profile.engine.isSQL {
                    SQLWorkspacePanelView(
                        appState: appState,
                        editorController: editorController,
                        resultDisplayBridge: resultDisplayBridge
                    )
                } else {
                    RedisWorkspaceView(appState: appState)
                }
            }
        } else {
            emptyStateView
        }
    }

    private func environmentBanner(for profile: ConnectionProfile) -> some View {
        let bannerColor: Color = profile.environment != .none ? profile.environment.tintColor : .orange
        return HStack(spacing: 8) {
            if profile.environment != .none {
                HStack(spacing: 4) {
                    Circle()
                        .fill(bannerColor)
                        .frame(width: 6, height: 6)
                    Text("\(profile.environment.displayName)环境")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(bannerColor)
                }
            }
            if profile.isReadOnly {
                Label("只读保护已开启（已禁止写入/修改/删除）", systemImage: "lock.shield.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(bannerColor)
            }
            Spacer()
            Text("\(profile.name) · \(profile.displayAddress)")
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .frame(height: 24)
        .background(bannerColor.opacity(0.08))
        .overlay(alignment: .bottom) {
            Rectangle().fill(bannerColor.opacity(0.25)).frame(height: 1)
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 16) {
            Image(systemName: "cylinder.split.1x2.fill")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text("DBX Native")
                .font(.largeTitle.weight(.semibold))
            Text("原生 macOS 数据库客户端，支持 MySQL、MariaDB、PostgreSQL、SQLite 与 Redis")
                .foregroundStyle(.secondary)
            Text("可将 .db / .sqlite / .sqlite3 文件直接拖入窗口快速打开")
                .font(.caption)
                .foregroundStyle(.tertiary)
            if #available(macOS 26, *) {
                GlassEffectContainer(spacing: 12) {
                    HStack(spacing: 12) {
                        Button {
                            appState.beginCreateConnection()
                        } label: {
                            Label("新建连接", systemImage: "plus")
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .capsule)
                    }
                }
                .padding(.top, 4)
            } else {
                HStack(spacing: 12) {
                    Button {
                        appState.beginCreateConnection()
                    } label: {
                        Label("新建连接", systemImage: "plus")
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(.regularMaterial, in: Capsule())
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func handleDroppedSQLiteFiles(_ providers: [NSItemProvider]) -> Bool {
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !matching.isEmpty else { return false }
        for provider in matching {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL? = {
                    if let data = item as? Data {
                        return URL(dataRepresentation: data, relativeTo: nil)
                    }
                    return item as? URL
                }()
                guard let url, url.isFileURL else { return }
                let ext = url.pathExtension.lowercased()
                if ext == "sql" {
                    Task { @MainActor in
                        appState.openSQLFile(at: url)
                    }
                    return
                }
                guard Self.sqliteFileExtensions.contains(ext) else { return }
                Task { @MainActor in
                    await appState.openSQLiteFile(url: url)
                }
            }
        }
        return true
    }
}

private struct SQLRunToolbarButton: View {
    let appState: AppState
    let editorController: SQLEditorController

    var body: some View {
        let isSelectionRun = appState.activeTab?.tableName == nil && editorController.hasSelection
        Button {
            let override = isSelectionRun ? editorController.selectedText : nil
            Task { await appState.runCurrentSQL(overrideSQL: override) }
        } label: {
            Label(isSelectionRun ? "执行选中" : "执行", systemImage: "play.fill")
        }
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(appState.isQueryRunning || appState.activeTab == nil || appState.activeTab?.tableName != nil)
        .help(isSelectionRun ? "执行当前选中的 SQL (⌘↩)" : "执行当前 SQL (⌘↩)")
    }
}
