import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(\.openSettings) private var openSettings
    @Bindable var appState: AppState
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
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
        mainSplitWithToolbar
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
            .sheet(isPresented: $appState.showShortcutCheatSheet) {
                ShortcutCheatSheetView()
            }
            .sheet(item: $appState.processMonitorConnection) { conn in
                ProcessMonitorSheet(appState: appState, connection: conn)
            }
            .modifier(ContentViewAlertsModifier(appState: appState))
    }

    private var mainSplitWithToolbar: some View {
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
                        Text("松开以打开 SQLite 或 SQL 文件")
                            .font(.headline)
                        Text("支持 .db / .sqlite / .sqlite3 / .sql")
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
        .overlay(alignment: .bottom) {
            if let toast = appState.activeToast {
                GlobalToastBanner(toast: toast) {
                    appState.dismissToast()
                }
                .padding(.bottom, 42)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: appState.activeToast?.id)
        .onDrop(of: [.fileURL], isTargeted: $isSQLiteFileDropTargeted) { providers in
            handleDroppedSQLiteFiles(providers)
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                let canOpenSQLTab = appState.activeProfile?.engine.isSQL == true && appState.selectedProfileID != nil
                Menu {
                    Button {
                        if let connID = appState.selectedProfileID {
                            appState.openNewQuery(
                                connectionID: connID,
                                database: appState.selectedDatabase ?? "",
                                schema: appState.selectedSchema
                            )
                        }
                    } label: {
                        Label("新建查询标签页 (⌘T)", systemImage: "terminal")
                    }
                    .disabled(!canOpenSQLTab)

                    Divider()

                    Button {
                        appState.beginCreateConnection()
                    } label: {
                        Label("新建数据库连接… (⌘N)", systemImage: "externaldrive.badge.plus")
                    }
                } label: {
                    Label(canOpenSQLTab ? "新建查询标签页" : "新建连接", systemImage: "plus")
                } primaryAction: {
                    if canOpenSQLTab, let connID = appState.selectedProfileID {
                        appState.openNewQuery(
                            connectionID: connID,
                            database: appState.selectedDatabase ?? "",
                            schema: appState.selectedSchema
                        )
                    } else {
                        appState.beginCreateConnection()
                    }
                }
                .help(canOpenSQLTab ? "点击新建查询标签页 (⌘T)，点击箭头可新建数据库连接 (⌘N)" : "新建 MySQL、MariaDB、PostgreSQL、SQLite 或 Redis 连接 (⌘N)")
            }

            ToolbarItemGroup(placement: .primaryAction) {
                if appState.activeProfile?.engine.isSQL == true {
                    Menu {
                        Button {
                            appState.exportOptionsTriggerToken += 1
                        } label: {
                            Label("高级导出选项…", systemImage: "slider.horizontal.3")
                        }
                        Divider()
                        Button {
                            appState.exportCurrentResult(format: .csv)
                        } label: {
                            Label("快捷导出 CSV…", systemImage: "tablecells")
                        }
                        Button {
                            appState.exportCurrentResult(format: .xlsx)
                        } label: {
                            Label("快捷导出 Excel (.xlsx)…", systemImage: "tablecells.badge.ellipsis")
                        }
                        Button {
                            appState.exportCurrentResult(format: .json)
                        } label: {
                            Label("快捷导出 JSON…", systemImage: "curlybraces")
                        }
                        Button {
                            appState.exportCurrentResult(format: .sqlInsert)
                        } label: {
                            Label("快捷导出 SQL INSERT…", systemImage: "doc.plaintext")
                        }
                    } label: {
                        Label("导出", systemImage: "square.and.arrow.up")
                    }
                    .disabled(appState.queryResult == nil)
                    .help("导出当前查询结果")
                }

                Button {
                    appState.showBackgroundTasksPopover.toggle()
                } label: {
                    let hasFailedTask = appState.backgroundTasks.contains { $0.status == .failed }
                    HStack(spacing: 4) {
                        if appState.activeBackgroundTaskCount > 0 {
                            ProgressView().controlSize(.mini)
                            Text("\(appState.activeBackgroundTaskCount)")
                                .font(.caption.monospacedDigit().weight(.semibold))
                        } else if hasFailedTask {
                            Image(systemName: "tray.badge.exclamationmark")
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.red, .primary)
                        } else {
                            Image(systemName: "tray.and.arrow.down")
                        }
                    }
                }
                .help("后台任务中心（查看进度、取消任务与日志回看）")
                .accessibilityLabel("后台任务中心")
                .accessibilityValue(
                    appState.activeBackgroundTaskCount > 0
                        ? "\(appState.activeBackgroundTaskCount) 个任务运行中"
                        : (appState.backgroundTasks.contains { $0.status == .failed } ? "有失败的后台任务" : "无运行中任务")
                )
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
    }

    // MARK: - 主工作区

    @ViewBuilder
    private var workspaceView: some View {
        if let profile = appState.activeProfile {
            if profile.engine.isSQL {
                SQLWorkspacePanelView(
                    appState: appState,
                    editorController: editorController,
                    resultDisplayBridge: resultDisplayBridge
                )
            } else {
                RedisWorkspaceView(appState: appState)
            }
        } else {
            emptyStateView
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

            HStack(spacing: 10) {
                Button {
                    appState.beginCreateConnection()
                } label: {
                    Label("新建连接", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button {
                    appState.selectedSettingsTab = .backup
                    openSettings()
                } label: {
                    Label("导入 Navicat / TablePlus / DBeaver…", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Button {
                    openLocalSQLitePanel()
                } label: {
                    Label("打开 SQLite 文件…", systemImage: "internaldrive")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
            .padding(.top, 4)

            HStack(spacing: 14) {
                Label("支持拖入 .db / .sqlite / .sqlite3 / .sql 文件", systemImage: "arrow.down.doc")
                Text("·")
                Label("快速跳转 ⌘K", systemImage: "command")
                Text("·")
                Label("快捷键速查 ⌥⌘/", systemImage: "keyboard")
            }
            .font(.caption)
            .foregroundStyle(.tertiary)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func showNativeExportMenu() {
        let menu = NSMenu(title: "导出")
        let addItem = { (title: String, symbol: String, action: @escaping @MainActor () -> Void) in
            let item = BlockMenuItem(title: title, actionBlock: action)
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            menu.addItem(item)
        }
        addItem("高级导出选项…", "slider.horizontal.3") { [appState] in
            appState.exportOptionsTriggerToken += 1
        }
        menu.addItem(.separator())
        addItem("快捷导出 CSV…", "tablecells") { [appState] in
            appState.exportCurrentResult(format: .csv)
        }
        addItem("快捷导出 Excel (.xlsx)…", "tablecells.badge.ellipsis") { [appState] in
            appState.exportCurrentResult(format: .xlsx)
        }
        addItem("快捷导出 JSON…", "curlybraces") { [appState] in
            appState.exportCurrentResult(format: .json)
        }
        addItem("快捷导出 SQL INSERT…", "doc.plaintext") { [appState] in
            appState.exportCurrentResult(format: .sqlInsert)
        }
        if let window = NSApp.keyWindow, let contentView = window.contentView {
            let screenPt = NSEvent.mouseLocation
            let windowPt = window.convertPoint(fromScreen: screenPt)
            // 优先定位到实际被点击的工具栏按钮视图，在其底边下方精准弹出
            if let frameView = contentView.superview,
               let hitView = frameView.hitTest(windowPt),
               hitView !== frameView,
               hitView !== contentView
            {
                let anchorY: CGFloat = hitView.isFlipped ? (hitView.bounds.maxY + 6) : (hitView.bounds.minY - 6)
                menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchorY), in: hitView)
            } else {
                let viewPt = contentView.convert(windowPt, from: nil)
                let yOffset: CGFloat = contentView.isFlipped ? 22 : -22
                menu.popUp(positioning: nil, at: NSPoint(x: viewPt.x - 10, y: viewPt.y + yOffset), in: contentView)
            }
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }

    private func openLocalSQLitePanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "打开 SQLite"
        panel.allowedContentTypes = Self.sqliteFileExtensions.compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await appState.openSQLiteFile(url: url) }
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

/// 环境标识与只读保护胶囊徽章（内嵌在 Tab 栏右侧，避免横幅显隐引起工作区上下跳动）
struct ConnectionEnvironmentBadgesView: View {
    let profile: ConnectionProfile

    var body: some View {
        HStack(spacing: 6) {
            if profile.environment != .none {
                let tint = profile.environment.tintColor
                HStack(spacing: 4) {
                    Circle()
                        .fill(tint)
                        .frame(width: 6, height: 6)
                    Text("\(profile.environment.displayName)环境")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(tint)
                }
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(tint.opacity(0.12), in: Capsule())
                .overlay(Capsule().strokeBorder(tint.opacity(0.28), lineWidth: 0.75))
                .fixedSize()
                .help("\(profile.name) · \(profile.displayAddress)")
            }

            if profile.isReadOnly {
                HStack(spacing: 4) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 10.5))
                    Text("只读")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(.orange)
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(Color.orange.opacity(0.12), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.75))
                .fixedSize()
                .help("只读保护已开启（已禁止写入、修改与删除操作）")
            }
        }
    }
}

@MainActor
private final class BlockMenuItem: NSMenuItem {
    private let actionBlock: @MainActor () -> Void

    init(title: String, actionBlock: @escaping @MainActor () -> Void) {
        self.actionBlock = actionBlock
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        self.target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func invoke() {
        actionBlock()
    }
}

private struct GlobalToastBanner: View {
    let toast: ToastItem
    let onDismiss: () -> Void
    @State private var isHoveringUndo = false
    @State private var isHoveringClose = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: toast.systemImage)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(toast.isWarning ? Color.orange : Color.accentColor)

            Text(toast.message)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

            if let undoTitle = toast.undoTitle, let onUndo = toast.onUndo {
                Button {
                    onDismiss()
                    onUndo()
                } label: {
                    Text(undoTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            isHoveringUndo ? Color.accentColor.opacity(0.14) : Color.accentColor.opacity(0.08),
                            in: Capsule()
                        )
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onHover { isHoveringUndo = $0 }
            }

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(isHoveringClose ? .primary : .secondary)
                    .frame(width: 18, height: 18)
                    .background(isHoveringClose ? Color.primary.opacity(0.08) : Color.clear, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { isHoveringClose = $0 }
            .accessibilityLabel("关闭提示")
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .padding(.vertical, 7)
        .background {
            if #available(macOS 26, *) {
                Capsule()
                    .fill(.ultraThinMaterial)
                    .glassEffect(.regular, in: .capsule)
            } else {
                Capsule()
                    .fill(.thickMaterial)
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                toast.isWarning ? Color.orange.opacity(0.35) : Color.primary.opacity(0.08),
                                lineWidth: 0.5
                            )
                    )
                    .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
            }
        }
    }
}

private struct ShortcutCheatSheetView: View {
    @Environment(\.dismiss) private var dismiss

    private struct ShortcutRow: Identifiable {
        let id = UUID()
        let keys: String
        let title: String
    }

    private struct ShortcutGroup: Identifiable {
        let id = UUID()
        let title: String
        let icon: String
        let items: [ShortcutRow]
    }

    private let groups: [ShortcutGroup] = [
        ShortcutGroup(title: "导航与窗口", icon: "macwindow", items: [
            ShortcutRow(keys: "⌘K", title: "全局快速跳转（表、库、查询与命令）"),
            ShortcutRow(keys: "⌘0", title: "聚焦侧边栏搜索框（↓ 进入树导航）"),
            ShortcutRow(keys: "⌥⌘I", title: "显示 / 隐藏右侧检查器"),
            ShortcutRow(keys: "⌥⌘/", title: "打开 / 关闭快捷键速查表"),
            ShortcutRow(keys: "⌘,", title: "打开偏好设置"),
        ]),
        ShortcutGroup(title: "连接与标签页", icon: "square.stack", items: [
            ShortcutRow(keys: "⌘N", title: "新建数据库连接"),
            ShortcutRow(keys: "⌘T", title: "新建 SQL 查询标签页"),
            ShortcutRow(keys: "⌘W", title: "关闭当前标签页或窗口"),
            ShortcutRow(keys: "⇧⌘W", title: "关闭当前窗口"),
            ShortcutRow(keys: "⇧⌘T", title: "重新打开刚关闭的标签页"),
            ShortcutRow(keys: "⇧⌘[ / ⇧⌘]", title: "切换到上一个 / 下一个标签页"),
            ShortcutRow(keys: "⌘1 – ⌘9", title: "直达第 1 至第 9 个标签页"),
        ]),
        ShortcutGroup(title: "SQL 编辑与执行", icon: "terminal", items: [
            ShortcutRow(keys: "⌘↩", title: "执行选中 SQL（无选中按设置执行当前语句或全部）"),
            ShortcutRow(keys: "⌥⌘↩", title: "执行当前光标所在语句"),
            ShortcutRow(keys: "⇧⌘↩", title: "执行编辑器中的全部 SQL"),
            ShortcutRow(keys: "⌘.", title: "中止当前正在执行的查询"),
            ShortcutRow(keys: "⌘E", title: "查看 EXPLAIN 执行计划"),
            ShortcutRow(keys: "⌘/", title: "注释 / 取消注释当前行或选中 SQL"),
            ShortcutRow(keys: "⇧⌥F", title: "格式化选中或全部 SQL"),
            ShortcutRow(keys: "⌘L", title: "跳转到指定行与列"),
            ShortcutRow(keys: "⌘F / ⌥⌘F", title: "在编辑器中查找 / 查找并替换"),
        ]),
        ShortcutGroup(title: "数据结果与编辑", icon: "tablecells", items: [
            ShortcutRow(keys: "⇧⌘F", title: "在查询结果集中搜索 / 过滤"),
            ShortcutRow(keys: "⌘S", title: "提交表格修改 / 保存表设计 / 保存 SQL"),
            ShortcutRow(keys: "⌘Z / ⇧⌘Z", title: "撤销 / 重做表格单元格编辑"),
            ShortcutRow(keys: "⌘R", title: "刷新当前表数据或侧边栏目录"),
            ShortcutRow(keys: "⌘ + 点击", title: "外键单元格跳转到关联目标表"),
        ]),
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("快捷键速查表", systemImage: "keyboard")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("完成") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .controlSize(.small)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)], alignment: .leading, spacing: 16) {
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: 8) {
                            Label(group.title, systemImage: group.icon)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)

                            VStack(spacing: 6) {
                                ForEach(group.items) { item in
                                    HStack(spacing: 8) {
                                        Text(item.title)
                                            .font(.system(size: 12))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Spacer(minLength: 6)
                                        Text(item.keys)
                                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(.quaternary.opacity(0.75), in: RoundedRectangle(cornerRadius: 4))
                                    }
                                }
                            }
                            .padding(10)
                            .background(Color(nsColor: .controlBackgroundColor).opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 0.6)
                            )
                        }
                    }
                }
                .padding(18)
            }
        }
        .frame(width: 720, height: 500)
    }
}

private struct ContentViewAlertsModifier: ViewModifier {
    @Bindable var appState: AppState

    func body(content: Content) -> some View {
        content
            .alert(
                appState.activeProfile?.environment == .prod ? "[PROD] 高危 SQL 操作确认" : "高危 SQL 操作确认",
                isPresented: Binding(
                    get: {
                        guard appState.pendingDangerousSQL != nil else { return false }
                        if let tabID = appState.pendingDangerousTabID,
                           appState.detachedTabIDs.contains(tabID)
                        {
                            return false
                        }
                        return true
                    },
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
                if appState.activeProfile?.environment == .prod {
                    Text("⚠️ 当前连接为生产环境 (PROD)，请务必核对后再执行！\n\n\(snapshot.reason)")
                } else {
                    Text(snapshot.reason)
                }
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
}
