import AppKit
import SwiftUI

private enum InspectorTab: String, CaseIterable, Identifiable {
    case rowDetail = "行详情"
    case structure = "结构"
    case ddl = "DDL"
    case history = "历史"

    var id: String { rawValue }
}

struct ContentView: View {
    @Bindable var appState: AppState
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var showExportPopover: Bool = false
    @State private var saveQueryNameInput: String = ""
    @State private var inspectorTab: InspectorTab = .rowDetail
    @State private var generatedSQLRequest: GeneratedSQLRequest? = nil
    @State private var showCreateGroupSheet: Bool = false
    @State private var renamingGroup: ConnectionGroup? = nil
    @State private var groupNameInput: String = ""
    @State private var editorController = SQLEditorController()
    @State private var dropTargetConnectionID: String? = nil
    @State private var dropTargetGroupID: String? = nil

    private var windowTitle: String {
        appState.activeProfile?.name ?? "DBX Native"
    }

    private var windowSubtitle: String {
        guard let profile = appState.activeProfile else {
            return "MySQL · MariaDB · PostgreSQL · Redis"
        }
        if let db = appState.selectedDatabase, !db.isEmpty {
            if let schema = appState.selectedSchema, !schema.isEmpty, profile.engine == .postgresql {
                return "\(profile.engine.displayName) · \(db).\(schema)"
            }
            return "\(profile.engine.displayName) · \(db)"
        }
        return "\(profile.engine.displayName) · \(profile.host):\(profile.port)"
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebarTreeView
                .navigationSplitViewColumnWidth(min: 230, ideal: 270, max: 360)
        } detail: {
            workspaceView
                .inspector(isPresented: $appState.showInspector) {
                    inspectorView
                        .inspectorColumnWidth(min: 260, ideal: 310, max: 420)
                }
        }
        .navigationTitle(windowTitle)
        .navigationSubtitle(windowSubtitle)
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
                    Button {
                        let override = editorController.hasSelection ? editorController.selectedText : nil
                        Task { await appState.runCurrentSQL(overrideSQL: override) }
                    } label: {
                        Label(editorController.hasSelection ? "执行选中" : "执行", systemImage: "play.fill")
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(appState.isBusy || appState.activeTab == nil)
                    .help(editorController.hasSelection ? "执行当前选中的 SQL (⌘↩)" : "执行当前 SQL (⌘↩)")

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
                                appState.exportCurrentResult(format: .csv)
                            } label: {
                                Label("导出为 CSV…", systemImage: "tablecells")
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
                                Label("导出为 JSON…", systemImage: "curlybraces")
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
                                Label("导出为 Excel (.xlsx)…", systemImage: "tablecells.badge.ellipsis")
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
                                Label("导出为 SQL INSERT…", systemImage: "doc.plaintext")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(8)
                        .frame(width: 210)
                    }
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
        .sheet(isPresented: $appState.showSaveQuerySheet) {
            saveQuerySheet
        }
        .sheet(item: $appState.createDatabaseTarget) { conn in
            CreateDatabaseSheet(appState: appState, connection: conn)
        }
        .sheet(item: $appState.importTarget) { target in
            ImportDataSheet(appState: appState, target: target)
        }
        .sheet(item: $generatedSQLRequest) { req in
            GeneratedSQLSheet(request: req)
        }
        .sheet(isPresented: $showCreateGroupSheet) {
            groupEditorSheet(
                title: "新建连接分组",
                systemImage: "folder.badge.plus",
                confirmTitle: "创建"
            ) { name in
                appState.createGroup(name: name)
                showCreateGroupSheet = false
            } onCancel: {
                showCreateGroupSheet = false
            }
        }
        .sheet(item: $renamingGroup) { group in
            groupEditorSheet(
                title: "重命名连接分组",
                systemImage: "folder",
                confirmTitle: "保存"
            ) { name in
                appState.renameGroup(id: group.id, name: name)
                renamingGroup = nil
            } onCancel: {
                renamingGroup = nil
            }
        }
        .alert(
            "高危 SQL 操作确认",
            isPresented: Binding(
                get: { appState.pendingDangerousSQL != nil },
                set: { if !$0 { appState.cancelDangerousSQL() } }
            )
        ) {
            Button("取消", role: .cancel) {
                appState.cancelDangerousSQL()
            }
            Button("确认执行", role: .destructive) {
                Task { await appState.confirmAndRunDangerousSQL() }
            }
        } message: {
            Text(appState.dangerousSQLReason ?? "该 SQL 语句可能会修改或删除大量数据，确认继续执行吗？")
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

    private func groupEditorSheet(
        title: String,
        systemImage: String,
        confirmTitle: String,
        onConfirm: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 0) {
            HStack {
                Label(title, systemImage: systemImage)
                    .font(.title3.weight(.semibold))
                Spacer()
            }
            .padding(18)

            Form {
                TextField("分组名称", text: $groupNameInput, prompt: Text("例如：生产环境 / 测试环境"))
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(confirmTitle) {
                    onConfirm(groupNameInput)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(groupNameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(14)
        }
        .frame(width: 380, height: 185)
    }

    // MARK: - 左侧树形目录（含实时搜索过滤）

    private var sidebarTreeView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("过滤库、Schema 或表…", text: $appState.sidebarFilter)
                    .textFieldStyle(.plain)
                    .font(.callout)
                if !appState.sidebarFilter.isEmpty {
                    Button {
                        appState.sidebarFilter = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 4)

            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(appState.connectionGroups) { group in
                        groupTreeNode(group, depth: 0)
                    }
                    ForEach(appState.ungroupedProfiles) { profile in
                        connectionTreeNode(profile, depth: 0)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
            .contextMenu {
                Button("新建连接") {
                    appState.beginCreateConnection()
                }
                Button("关闭所有连接") {
                    Task { await appState.disconnectAllConnections() }
                }
                .disabled(appState.connectedIDs.isEmpty)

                Divider()

                Button("新建组") {
                    groupNameInput = ""
                    showCreateGroupSheet = true
                }

                Divider()

                Button("刷新") {
                    Task { await appState.refreshConnectedSidebar() }
                }
                .keyboardShortcut("r", modifiers: .command)
            }
        }
    }

    private func groupTreeNode(_ group: ConnectionGroup, depth: Int) -> AnyView {
        let isExpanded = appState.expandedGroupIDs.contains(group.id)
        let members = appState.profiles(inGroup: group.id)
        let hasConnectedMember = members.contains { appState.connectedIDs.contains($0.id) }
        let toggleGroup = {
            if appState.expandedGroupIDs.contains(group.id) {
                appState.expandedGroupIDs.remove(group.id)
            } else {
                appState.expandedGroupIDs.insert(group.id)
            }
        }

        return AnyView(VStack(alignment: .leading, spacing: 1) {
            SidebarRowView(
                depth: depth,
                hasChevron: true,
                isExpanded: isExpanded,
                isSelected: false,
                onToggleExpand: toggleGroup,
                onSingleClick: toggleGroup
            ) { _ in
                HStack(spacing: 6) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                    Text(group.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                    Spacer()
                    Text("\(members.count)")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.accentColor, lineWidth: dropTargetGroupID == group.id ? 1.5 : 0)
            )
            .draggable("dbx-group::\(group.id)")
            .dropDestination(for: String.self) { items, _ in
                guard let payload = items.first else { return false }
                if payload.hasPrefix("dbx-conn::") {
                    let connID = String(payload.dropFirst("dbx-conn::".count))
                    if let profile = appState.profile(for: connID) {
                        appState.moveConnection(profile, toGroupID: group.id)
                        return true
                    }
                } else if payload.hasPrefix("dbx-group::") {
                    let srcGroupID = String(payload.dropFirst("dbx-group::".count))
                    appState.reorderGroup(sourceID: srcGroupID, targetID: group.id)
                    return true
                }
                return false
            } isTargeted: { targeted in
                if targeted {
                    dropTargetGroupID = group.id
                } else if dropTargetGroupID == group.id {
                    dropTargetGroupID = nil
                }
            }
            .contextMenu {
                Button("新建连接…") {
                    appState.beginCreateConnection(inGroupID: group.id)
                }
                if hasConnectedMember {
                    Button("关闭组内连接") {
                        Task { await appState.disconnectGroup(id: group.id) }
                    }
                }
                Divider()
                Button("重命名组…") {
                    groupNameInput = group.name
                    renamingGroup = group
                }
                Button("删除组", role: .destructive) {
                    appState.deleteGroup(id: group.id)
                }
            }

            if isExpanded {
                if members.isEmpty {
                    emptyCategoryLeaf("暂无连接（右键新建或移入）", depth: depth + 1)
                } else {
                    ForEach(members) { profile in
                        connectionTreeNode(profile, depth: depth + 1)
                    }
                }
            }
        })
    }

    private func connectionTreeNode(_ profile: ConnectionProfile, depth: Int) -> some View {
        let isExpanded = appState.expandedConnectionIDs.contains(profile.id)
        let isConnected = appState.connectedIDs.contains(profile.id)
        let isSelected = appState.selectedProfileID == profile.id && appState.selectedDatabase == nil
        let toggleExpand = {
            if appState.expandedConnectionIDs.contains(profile.id) {
                appState.expandedConnectionIDs.remove(profile.id)
            } else {
                appState.expandedConnectionIDs.insert(profile.id)
                Task { await appState.selectAndConnect(profile: profile) }
            }
        }

        return VStack(alignment: .leading, spacing: 1) {
            SidebarRowView(
                depth: depth,
                hasChevron: true,
                isExpanded: isExpanded,
                isSelected: isSelected,
                onToggleExpand: toggleExpand,
                onSingleClick: {
                    appState.selectedProfileID = profile.id
                    appState.selectedDatabase = nil
                    appState.selectedSchema = nil
                    appState.selectedTable = nil
                    appState.showingObjectBrowser = false
                },
                onDoubleClick: toggleExpand
            ) { selected in
                HStack(spacing: 6) {
                    Image(systemName: profile.engine.systemImage)
                        .font(.system(size: 12))
                        .foregroundStyle(selected ? .white : (isConnected ? profile.engine.accentColor : .secondary))
                        .frame(width: 14)
                    Text(profile.name)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? .white : .primary)
                        .lineLimit(1)
                    Spacer()
                    if isConnected {
                        Circle()
                            .fill(selected ? Color.white : Color.green)
                            .frame(width: 5.5, height: 5.5)
                    }
                }
            }
            .overlay(alignment: .top) {
                if dropTargetConnectionID == profile.id {
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(height: 2)
                        .padding(.horizontal, 6)
                }
            }
            .draggable("dbx-conn::\(profile.id)")
            .dropDestination(for: String.self) { items, _ in
                guard let payload = items.first, payload.hasPrefix("dbx-conn::") else { return false }
                let sourceID = String(payload.dropFirst("dbx-conn::".count))
                appState.reorderConnection(sourceID: sourceID, targetID: profile.id)
                return true
            } isTargeted: { targeted in
                if targeted {
                    dropTargetConnectionID = profile.id
                } else if dropTargetConnectionID == profile.id {
                    dropTargetConnectionID = nil
                }
            }
            .help("\(profile.engine.displayName) · \(profile.host):\(profile.port)")
            .contextMenu {
                Button("刷新数据库") {
                    Task { await appState.selectAndConnect(profile: profile) }
                }
                if profile.engine.isSQL && isConnected {
                    Button("新建数据库…") {
                        appState.createDatabaseTarget = profile
                    }
                }
                Button("编辑连接…") {
                    appState.beginEditConnection(profile)
                }
                if !appState.connectionGroups.isEmpty || profile.groupID != nil {
                    Menu("移动到分组") {
                        ForEach(appState.connectionGroups) { group in
                            Button {
                                appState.moveConnection(profile, toGroupID: group.id)
                            } label: {
                                if profile.groupID == group.id {
                                    Label(group.name, systemImage: "checkmark")
                                } else {
                                    Text(group.name)
                                }
                            }
                        }
                        if profile.groupID != nil {
                            Divider()
                            Button("移出分组") {
                                appState.moveConnection(profile, toGroupID: nil)
                            }
                        }
                    }
                }
                if isConnected {
                    Button("断开连接") {
                        Task { await appState.disconnect(profile: profile) }
                    }
                }
                Divider()
                Button("删除连接", role: .destructive) {
                    Task { await appState.deleteConnection(profile) }
                }
            }

            if isExpanded {
                let dbs = appState.databases(for: profile.id)
                if dbs.isEmpty {
                    emptyCategoryLeaf(isConnected ? "暂无匹配数据库" : "正在连接…", depth: depth + 1)
                } else {
                    ForEach(dbs) { db in
                        databaseTreeNode(profile: profile, db: db, depth: depth + 1)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func databaseTreeNode(profile: ConnectionProfile, db: DatabaseNode, depth: Int) -> some View {
        if profile.engine.isSQL {
            let dbKey = appState.databaseKey(connectionID: profile.id, database: db.name)
            let isExpanded = appState.expandedDatabaseKeys.contains(dbKey)
            let isOpened = appState.openedDatabaseKeys.contains(dbKey) || isExpanded
            let isSelected = appState.selectedProfileID == profile.id
                && appState.selectedDatabase == db.name
                && (
                    (profile.engine != .postgresql && appState.showingObjectBrowser && appState.objectBrowserFilter == .all)
                    || (!appState.showingObjectBrowser && appState.selectedTable == nil && appState.selectedSchema == nil)
                )
            let toggleExpand = {
                if appState.expandedDatabaseKeys.contains(dbKey) {
                    appState.expandedDatabaseKeys.remove(dbKey)
                } else {
                    appState.expandedDatabaseKeys.insert(dbKey)
                    Task { await appState.expandAndLoadDatabase(connectionID: profile.id, database: db.name) }
                }
            }

            VStack(alignment: .leading, spacing: 1) {
                SidebarRowView(
                    depth: depth,
                    hasChevron: true,
                    isExpanded: isExpanded,
                    isSelected: isSelected,
                    onToggleExpand: toggleExpand,
                    onSingleClick: {
                        if profile.engine == .postgresql {
                            Task {
                                await appState.expandAndLoadDatabase(connectionID: profile.id, database: db.name)
                                await appState.showObjectBrowser(
                                    connectionID: profile.id,
                                    database: db.name,
                                    schema: appState.selectedSchema ?? "public",
                                    filter: .all
                                )
                            }
                        } else {
                            Task {
                                await appState.showObjectBrowser(
                                    connectionID: profile.id,
                                    database: db.name,
                                    schema: nil,
                                    filter: .all
                                )
                            }
                        }
                    },
                    onDoubleClick: toggleExpand
                ) { selected in
                    HStack(spacing: 6) {
                        Image(systemName: "cylinder.split.1x2")
                            .font(.system(size: 12))
                            .foregroundStyle(selected ? .white : ((isOpened || appState.selectedDatabase == db.name && appState.selectedProfileID == profile.id) ? .orange : .secondary))
                            .frame(width: 14)
                        Text(db.name)
                            .font(.system(size: 12.5, weight: (selected || (appState.selectedProfileID == profile.id && appState.selectedDatabase == db.name)) ? .semibold : .regular))
                            .foregroundStyle(selected ? .white : .primary)
                            .lineLimit(1)
                        Spacer()
                        if isOpened {
                            Circle()
                                .fill(selected ? Color.white : Color.green)
                                .frame(width: 5.5, height: 5.5)
                        }
                    }
                }
                .contextMenu {
                    let targetSchema: String? = profile.engine == .postgresql ? (appState.selectedSchema ?? "public") : nil
                    if isOpened {
                        Button("关闭数据库") {
                            appState.closeDatabase(connectionID: profile.id, database: db.name)
                        }
                    } else {
                        Button("打开数据库") {
                            Task { await appState.expandAndLoadDatabase(connectionID: profile.id, database: db.name) }
                        }
                    }
                    Divider()
                    Button("新建表") {
                        appState.openNewTableDesigner(connection: profile, database: db.name, schema: targetSchema)
                    }
                    Button("新建 SQL 查询") {
                        appState.openNewQuery(connectionID: profile.id, database: db.name, schema: targetSchema)
                    }
                    Divider()
                    Button("运行 SQL 文件…") {
                        Task { await appState.runSQLFile(connectionID: profile.id, database: db.name, schema: targetSchema) }
                    }
                    Menu("转储 SQL 文件") {
                        Button("结构和数据…") {
                            Task { await appState.dumpSQLFile(connectionID: profile.id, database: db.name, schema: targetSchema, tableName: nil, includeData: true) }
                        }
                        Button("仅结构…") {
                            Task { await appState.dumpSQLFile(connectionID: profile.id, database: db.name, schema: targetSchema, tableName: nil, includeData: false) }
                        }
                    }
                    Divider()
                    Button("刷新对象列表") {
                        Task {
                            if profile.engine == .postgresql {
                                await appState.loadDatabaseSchemas(connectionID: profile.id, database: db.name, forceRefresh: true)
                            } else {
                                await appState.loadDatabaseObjects(connectionID: profile.id, database: db.name, schema: nil, forceRefresh: true)
                            }
                        }
                    }
                    Divider()
                    Button("删除数据库 (DROP)", role: .destructive) {
                        appState.requestDropDatabase(connection: profile, database: db.name)
                    }
                }

                if isExpanded {
                    if profile.engine == .postgresql {
                        let schemas = appState.schemas(for: profile.id, database: db.name)
                        if schemas.isEmpty {
                            emptyCategoryLeaf("正在加载 Schema…", depth: depth + 1)
                        } else {
                            ForEach(schemas, id: \.self) { schemaName in
                                schemaTreeNode(profile: profile, db: db, schema: schemaName, depth: depth + 1)
                            }
                        }
                    } else {
                        objectCategoriesTree(profile: profile, db: db, schema: nil, depth: depth + 1)
                    }
                }
            }
        } else {
            let dbKey = appState.databaseKey(connectionID: profile.id, database: db.name)
            let isOpened = appState.openedDatabaseKeys.contains(dbKey)
            let isCurrentDB = appState.selectedProfileID == profile.id && appState.selectedDatabase == db.name
            SidebarRowView(
                depth: depth,
                hasChevron: false,
                isExpanded: false,
                isSelected: isCurrentDB,
                onSingleClick: {
                    appState.selectedProfileID = profile.id
                    if isOpened {
                        Task { await appState.openRedisDatabase(connectionID: profile.id, database: db.name) }
                    }
                },
                onDoubleClick: {
                    Task { await appState.openRedisDatabase(connectionID: profile.id, database: db.name) }
                }
            ) { selected in
                HStack(spacing: 6) {
                    Image(systemName: "cylinder")
                        .font(.system(size: 12))
                        .foregroundStyle(selected ? .white : (isOpened ? .green : .secondary))
                        .frame(width: 14)
                    Text(db.name)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? .white : .primary)
                    Spacer()
                    if isOpened {
                        Circle()
                            .fill(selected ? Color.white : Color.green)
                            .frame(width: 5, height: 5)
                    }
                    if let count = db.sizeBytes {
                        Text("\(count)")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(selected ? Color.white.opacity(0.85) : Color.secondary)
                    }
                }
            }
            .contextMenu {
                if isOpened {
                    Button("关闭数据库") {
                        appState.closeRedisDatabase(connectionID: profile.id, database: db.name)
                    }
                } else {
                    Button("打开数据库") {
                        Task { await appState.openRedisDatabase(connectionID: profile.id, database: db.name) }
                    }
                }
                Button("刷新键列表") {
                    Task { await appState.openRedisDatabase(connectionID: profile.id, database: db.name, forceReload: true) }
                }
                Divider()
                Button("清空库 (FLUSHDB)", role: .destructive) {
                    Task {
                        appState.selectedProfileID = profile.id
                        appState.selectedDatabase = db.name
                        await appState.flushCurrentRedisDB()
                    }
                }
            }
        }
    }

    private func schemaTreeNode(profile: ConnectionProfile, db: DatabaseNode, schema: String, depth: Int) -> some View {
        let sKey = appState.schemaKey(connectionID: profile.id, database: db.name, schema: schema)
        let isExpanded = appState.expandedSchemaKeys.contains(sKey)
        let isSelected = appState.selectedProfileID == profile.id
            && appState.selectedDatabase == db.name
            && appState.selectedSchema == schema
            && (
                (appState.showingObjectBrowser && appState.objectBrowserFilter == .all)
                || (!appState.showingObjectBrowser && appState.selectedTable == nil)
            )
        let toggleExpand = {
            if appState.expandedSchemaKeys.contains(sKey) {
                appState.expandedSchemaKeys.remove(sKey)
            } else {
                appState.expandedSchemaKeys.insert(sKey)
                Task { await appState.expandAndLoadSchema(connectionID: profile.id, database: db.name, schema: schema) }
            }
        }

        return VStack(alignment: .leading, spacing: 1) {
            SidebarRowView(
                depth: depth,
                hasChevron: true,
                isExpanded: isExpanded,
                isSelected: isSelected,
                onToggleExpand: toggleExpand,
                onSingleClick: {
                    Task {
                        await appState.showObjectBrowser(
                            connectionID: profile.id,
                            database: db.name,
                            schema: schema,
                            filter: .all
                        )
                    }
                },
                onDoubleClick: toggleExpand
            ) { selected in
                HStack(spacing: 6) {
                    Image(systemName: "square.stack.3d.up")
                        .font(.system(size: 11.5))
                        .foregroundStyle(selected ? .white : (appState.selectedSchema == schema && appState.selectedDatabase == db.name ? Color.indigo : .secondary))
                        .frame(width: 14)
                    Text(schema)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? .white : .primary)
                        .lineLimit(1)
                    Spacer()
                }
            }
            .contextMenu {
                Button("新建表") {
                    appState.openNewTableDesigner(connection: profile, database: db.name, schema: schema)
                }
                Button("新建 SQL 查询") {
                    appState.openNewQuery(connectionID: profile.id, database: db.name, schema: schema)
                }
                Divider()
                Button("运行 SQL 文件…") {
                    Task { await appState.runSQLFile(connectionID: profile.id, database: db.name, schema: schema) }
                }
                Menu("转储 SQL 文件") {
                    Button("结构和数据…") {
                        Task { await appState.dumpSQLFile(connectionID: profile.id, database: db.name, schema: schema, tableName: nil, includeData: true) }
                    }
                    Button("仅结构…") {
                        Task { await appState.dumpSQLFile(connectionID: profile.id, database: db.name, schema: schema, tableName: nil, includeData: false) }
                    }
                }
                Divider()
                Button("刷新 Schema 对象") {
                    Task { await appState.loadDatabaseObjects(connectionID: profile.id, database: db.name, schema: schema, forceRefresh: true) }
                }
            }

            if isExpanded {
                objectCategoriesTree(profile: profile, db: db, schema: schema, depth: depth + 1)
            }
        }
    }

    @ViewBuilder
    private func objectCategoriesTree(profile: ConnectionProfile, db: DatabaseNode, schema: String?, depth: Int) -> some View {
        let scopePrefix = appState.objectCacheKey(connectionID: profile.id, database: db.name, schema: schema)
        let tableItems = appState.objects(for: profile.id, database: db.name, schema: schema, kind: .table)
        let viewItems = appState.objects(for: profile.id, database: db.name, schema: schema, kind: .view)
        let procItems = appState.objects(for: profile.id, database: db.name, schema: schema, kind: .procedure)
        let funcItems = appState.objects(for: profile.id, database: db.name, schema: schema, kind: .function)
        let triggerItems = appState.objects(for: profile.id, database: db.name, schema: schema, kind: .trigger)
        let eventItems = appState.objects(for: profile.id, database: db.name, schema: schema, kind: .event)
        let savedList = appState.savedQueries(for: profile.id, database: db.name, schema: schema)

        objectCategoryNode(
            key: "\(scopePrefix)::tables",
            depth: depth,
            connectionID: profile.id,
            database: db.name,
            schema: schema,
            filter: .kind(.table),
            title: "表",
            count: tableItems.count,
            systemImage: "tablecells",
            color: .green
        ) {
            if tableItems.isEmpty {
                emptyCategoryLeaf("暂无数据表", depth: depth + 1)
            } else {
                ForEach(tableItems) { item in
                    objectLeafNode(profile: profile, db: db, schema: schema, item: item, depth: depth + 1)
                }
            }
        }

        objectCategoryNode(
            key: "\(scopePrefix)::views",
            depth: depth,
            connectionID: profile.id,
            database: db.name,
            schema: schema,
            filter: .kind(.view),
            title: "视图",
            count: viewItems.count,
            systemImage: "eye",
            color: .purple
        ) {
            if viewItems.isEmpty {
                emptyCategoryLeaf("暂无视图", depth: depth + 1)
            } else {
                ForEach(viewItems) { item in
                    objectLeafNode(profile: profile, db: db, schema: schema, item: item, depth: depth + 1)
                }
            }
        }

        objectCategoryNode(
            key: "\(scopePrefix)::procedures",
            depth: depth,
            connectionID: profile.id,
            database: db.name,
            schema: schema,
            filter: .kind(.procedure),
            title: "存储过程",
            count: procItems.count,
            systemImage: "scroll",
            color: .blue
        ) {
            if procItems.isEmpty {
                emptyCategoryLeaf("暂无存储过程", depth: depth + 1)
            } else {
                ForEach(procItems) { item in
                    objectLeafNode(profile: profile, db: db, schema: schema, item: item, depth: depth + 1)
                }
            }
        }

        objectCategoryNode(
            key: "\(scopePrefix)::functions",
            depth: depth,
            connectionID: profile.id,
            database: db.name,
            schema: schema,
            filter: .kind(.function),
            title: "函数",
            count: funcItems.count,
            systemImage: "curlybraces",
            color: .orange
        ) {
            if funcItems.isEmpty {
                emptyCategoryLeaf("暂无函数", depth: depth + 1)
            } else {
                ForEach(funcItems) { item in
                    objectLeafNode(profile: profile, db: db, schema: schema, item: item, depth: depth + 1)
                }
            }
        }

        objectCategoryNode(
            key: "\(scopePrefix)::triggers",
            depth: depth,
            connectionID: profile.id,
            database: db.name,
            schema: schema,
            filter: .kind(.trigger),
            title: "触发器",
            count: triggerItems.count,
            systemImage: "bolt",
            color: .yellow
        ) {
            if triggerItems.isEmpty {
                emptyCategoryLeaf("暂无触发器", depth: depth + 1)
            } else {
                ForEach(triggerItems) { item in
                    objectLeafNode(profile: profile, db: db, schema: schema, item: item, depth: depth + 1)
                }
            }
        }

        if profile.engine == .mysql || profile.engine == .mariadb {
            objectCategoryNode(
                key: "\(scopePrefix)::events",
                depth: depth,
                connectionID: profile.id,
                database: db.name,
                schema: schema,
                filter: .kind(.event),
                title: "事件",
                count: eventItems.count,
                systemImage: "clock",
                color: .orange
            ) {
                if eventItems.isEmpty {
                    emptyCategoryLeaf("暂无事件", depth: depth + 1)
                } else {
                    ForEach(eventItems) { item in
                        objectLeafNode(profile: profile, db: db, schema: schema, item: item, depth: depth + 1)
                    }
                }
            }
        }

        objectCategoryNode(
            key: "\(scopePrefix)::queries",
            depth: depth,
            connectionID: profile.id,
            database: db.name,
            schema: schema,
            filter: nil,
            title: "查询",
            count: savedList.isEmpty ? nil : savedList.count,
            systemImage: "folder",
            color: .blue
        ) {
            SidebarRowView(
                depth: depth + 1,
                hasChevron: false,
                isSelected: false,
                onSingleClick: {
                    appState.openNewQuery(connectionID: profile.id, database: db.name, schema: schema)
                }
            ) { _ in
                HStack(spacing: 6) {
                    Image(systemName: "plus.circle")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.blue)
                        .frame(width: 14)
                    Text("新建 SQL 查询")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }

            ForEach(savedList) { saved in
                SidebarRowView(
                    depth: depth + 1,
                    hasChevron: false,
                    isSelected: false,
                    onSingleClick: {
                        appState.openSavedQuery(saved)
                    }
                ) { _ in
                    HStack(spacing: 6) {
                        Image(systemName: "doc.text")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.blue)
                            .frame(width: 14)
                        Text(saved.name)
                            .font(.system(size: 12.5))
                            .lineLimit(1)
                        Spacer()
                    }
                }
                .contextMenu {
                    Button("打开查询") {
                        appState.openSavedQuery(saved)
                    }
                    Divider()
                    Button("删除保存的查询", role: .destructive) {
                        appState.deleteSavedQuery(saved)
                    }
                }
            }
        }
    }

    private func objectCategoryNode<Content: View>(
        key: String,
        depth: Int,
        connectionID: String,
        database: String,
        schema: String?,
        filter: ObjectBrowserFilter?,
        title: String,
        count: Int?,
        systemImage: String,
        color: Color,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        let isExpanded = appState.expandedCategoryKeys.contains(key)
        let isSelected = appState.showingObjectBrowser
            && appState.selectedProfileID == connectionID
            && appState.selectedDatabase == database
            && appState.selectedSchema == schema
            && filter != nil
            && appState.objectBrowserFilter == filter

        let toggleExpand = {
            if appState.expandedCategoryKeys.contains(key) {
                appState.expandedCategoryKeys.remove(key)
            } else {
                appState.expandedCategoryKeys.insert(key)
            }
        }

        return VStack(alignment: .leading, spacing: 1) {
            SidebarRowView(
                depth: depth,
                hasChevron: true,
                isExpanded: isExpanded,
                isSelected: isSelected,
                onToggleExpand: toggleExpand,
                onSingleClick: {
                    if let filter {
                        Task {
                            await appState.showObjectBrowser(
                                connectionID: connectionID,
                                database: database,
                                schema: schema,
                                filter: filter
                            )
                        }
                    } else {
                        toggleExpand()
                    }
                },
                onDoubleClick: toggleExpand
            ) { selected in
                HStack(spacing: 6) {
                    Image(systemName: systemImage)
                        .font(.system(size: 12))
                        .foregroundStyle(selected ? .white : color)
                        .frame(width: 14)
                    Text(title)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? .white : .primary)
                    if let count {
                        Text("\(count)")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(selected ? Color.white.opacity(0.85) : Color.secondary)
                    }
                    Spacer()
                }
            }
            .contextMenu {
                if filter == .kind(.table), let conn = appState.profile(for: connectionID) {
                    Button("新建表") {
                        appState.openNewTableDesigner(connection: conn, database: database, schema: schema)
                    }
                    Divider()
                    Button("运行 SQL 文件…") {
                        Task { await appState.runSQLFile(connectionID: connectionID, database: database, schema: schema) }
                    }
                    Menu("转储 SQL 文件") {
                        Button("结构和数据…") {
                            Task { await appState.dumpSQLFile(connectionID: connectionID, database: database, schema: schema, tableName: nil, includeData: true) }
                        }
                        Button("仅结构…") {
                            Task { await appState.dumpSQLFile(connectionID: connectionID, database: database, schema: schema, tableName: nil, includeData: false) }
                        }
                    }
                }
            }

            if isExpanded {
                content()
            }
        }
    }

    private func emptyCategoryLeaf(_ text: String, depth: Int) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(.tertiary)
            .padding(.leading, CGFloat(depth) * 14 + 22)
            .frame(height: 20, alignment: .leading)
    }

    private func objectLeafNode(profile: ConnectionProfile, db: DatabaseNode, schema: String?, item: DatabaseObjectItem, depth: Int) -> some View {
        let isSelected = !appState.showingObjectBrowser
            && appState.selectedProfileID == profile.id
            && appState.selectedDatabase == db.name
            && appState.selectedSchema == schema
            && appState.selectedTable == item.name

        return SidebarRowView(
            depth: depth,
            hasChevron: false,
            isSelected: isSelected,
            onSingleClick: {
                Task {
                    if item.kind == .table || item.kind == .view {
                        await appState.selectTable(
                            connectionID: profile.id,
                            database: db.name,
                            schema: schema,
                            tableName: item.name
                        )
                    } else {
                        await appState.openObjectDDL(
                            connectionID: profile.id,
                            database: db.name,
                            schema: schema,
                            object: item
                        )
                    }
                }
            }
        ) { selected in
            HStack(spacing: 6) {
                Image(systemName: item.kind.systemImage)
                    .font(.system(size: 11.5))
                    .foregroundStyle(selected ? .white : item.kind.tintColor)
                    .frame(width: 14)
                Text(item.name)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? .white : .primary)
                    .lineLimit(1)
                Spacer()
            }
        }
        .contextMenu {
            if item.kind == .table || item.kind == .view {
                Button("打开数据") {
                    Task { await appState.selectTable(connectionID: profile.id, database: db.name, schema: schema, tableName: item.name) }
                }
            }
            if item.kind == .table {
                Button("设计表（编辑表结构）") {
                    Task { await appState.openEditTableDesigner(connection: profile, database: db.name, schema: schema, tableName: item.name) }
                }
                Menu("复制表") {
                    Button("仅结构") {
                        Task { await appState.duplicateTable(connectionID: profile.id, database: db.name, schema: schema, tableName: item.name, includeData: false) }
                    }
                    Button("结构和数据") {
                        Task { await appState.duplicateTable(connectionID: profile.id, database: db.name, schema: schema, tableName: item.name, includeData: true) }
                    }
                }
                Divider()
                Button("导入向导 (CSV / Excel / JSON / TXT)…") {
                    appState.importTarget = ImportTarget(connectionID: profile.id, database: db.name, schema: schema, tableName: item.name)
                }
                Menu("导出向导") {
                    Button("导出为 CSV…") {
                        Task { await appState.exportTableData(connectionID: profile.id, database: db.name, schema: schema, tableName: item.name, format: .csv) }
                    }
                    Button("导出为 Excel (.xlsx)…") {
                        Task { await appState.exportTableData(connectionID: profile.id, database: db.name, schema: schema, tableName: item.name, format: .xlsx) }
                    }
                    Button("导出为 JSON…") {
                        Task { await appState.exportTableData(connectionID: profile.id, database: db.name, schema: schema, tableName: item.name, format: .json) }
                    }
                    Button("导出为 SQL INSERT…") {
                        Task { await appState.exportTableData(connectionID: profile.id, database: db.name, schema: schema, tableName: item.name, format: .sqlInsert) }
                    }
                }
                Menu("转储 SQL 文件") {
                    Button("结构和数据…") {
                        Task { await appState.dumpSQLFile(connectionID: profile.id, database: db.name, schema: schema, tableName: item.name, includeData: true) }
                    }
                    Button("仅结构…") {
                        Task { await appState.dumpSQLFile(connectionID: profile.id, database: db.name, schema: schema, tableName: item.name, includeData: false) }
                    }
                }
                Divider()
                Button("清空表 (DELETE)", role: .destructive) {
                    appState.requestClearTable(connectionID: profile.id, database: db.name, schema: schema, tableName: item.name)
                }
                Button("截断表 (TRUNCATE)", role: .destructive) {
                    appState.requestTruncateTable(connectionID: profile.id, database: db.name, schema: schema, tableName: item.name)
                }
                Button("删除表 (DROP)", role: .destructive) {
                    appState.requestDropTable(connectionID: profile.id, database: db.name, schema: schema, tableName: item.name)
                }
            } else {
                Button("查看 DDL 定义") {
                    Task { await appState.openObjectDDL(connectionID: profile.id, database: db.name, schema: schema, object: item) }
                }
                Divider()
                Button("删除\(item.kind.displayName) (DROP)", role: .destructive) {
                    appState.requestDropObject(connectionID: profile.id, database: db.name, schema: schema, object: item)
                }
            }
        }
    }

    // MARK: - 主工作区

    @ViewBuilder
    private var workspaceView: some View {
        if let profile = appState.activeProfile {
            if profile.engine.isSQL {
                sqlWorkspace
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
            Text("原生 macOS 26 数据库客户端，支持 MySQL、MariaDB、PostgreSQL 与 Redis")
                .foregroundStyle(.secondary)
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
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 多标签页 SQL 工作区

    private var sqlWorkspace: some View {
        VStack(spacing: 0) {
            sqlTabBar
            Divider()

            if appState.showingObjectBrowser {
                ObjectBrowserView(appState: appState)
            } else if let designerID = appState.activeDesignerID,
                      let dIdx = appState.designerTabs.firstIndex(where: { $0.id == designerID }) {
                TableDesignerView(appState: appState, draft: $appState.designerTabs[dIdx])
            } else if let tab = appState.activeTab {
                if tab.tableName != nil {
                    tableModeStrip(tab: tab)
                    Divider()
                }

                if tab.tableName != nil && tab.viewMode == .structure {
                    TableStructureView(appState: appState)
                } else if tab.tableName != nil && tab.viewMode == .ddl {
                    TableDDLView(appState: appState)
                } else if tab.tableName != nil {
                    // Navicat 风格完整数据窗口：100% 展示数据网格，不占用上方 SQL 编辑器空间
                    resultGridArea(tab: tab, showExecuteButton: false)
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
                                completionItems: appState.sqlCompletionItems,
                                columnsByTable: appState.columnsByTableForCurrentContext,
                                onRequestTableColumns: { tableName in
                                    Task { await appState.ensureColumnsLoadedForCompletion(tableName: tableName) }
                                },
                                onSelectionChange: { sel in
                                    appState.activeEditorSelectedSQL = sel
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
                        .onChange(of: appState.activeTabID) { _, _ in
                            editorController.selectedText = ""
                            if editorController.isFindBarVisible {
                                editorController.recomputeMatches(selectNearest: false)
                            }
                        }

                        resultGridArea(tab: tab, showExecuteButton: true)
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
        let hasContent = !tab.sqlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
                    editorController.formatSelectionOrAll()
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
        .padding(.vertical, 6)
        .background(.bar)
    }

    @ViewBuilder
    private func resultGridArea(tab: SQLWorkspaceTab, showExecuteButton: Bool) -> some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let error = tab.errorMessage {
                    VStack(spacing: 14) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 32))
                            .foregroundStyle(.red)
                        Text("查询执行失败")
                            .font(.headline)
                        ScrollView {
                            Text(error)
                                .font(.callout.monospaced())
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                        }
                        .frame(maxWidth: 640, maxHeight: 160)
                        .background(Color.red.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.red.opacity(0.28), lineWidth: 1))

                        HStack(spacing: 10) {
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(error, forType: .string)
                                appState.statusMessage = "已复制错误信息"
                            } label: {
                                Label("复制错误信息", systemImage: "doc.on.doc")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            if tab.result != nil, let idx = appState.activeTabIndex {
                                Button("返回数据视图") {
                                    appState.sqlTabs[idx].errorMessage = nil
                                    appState.errorMessage = nil
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let result = appState.queryResult {
                    VStack(spacing: 0) {
                        if tab.resultSets.count > 1 {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(Array(tab.resultSets.enumerated()), id: \.element.id) { idx, item in
                                        let isActive = idx == tab.activeResultIndex
                                        Button {
                                            appState.selectResultSet(index: idx)
                                        } label: {
                                            HStack(spacing: 5) {
                                                Image(systemName: item.result.columns.isEmpty ? "checkmark.circle" : "tablecells")
                                                    .font(.system(size: 10.5))
                                                    .foregroundStyle(isActive ? Color.accentColor : .secondary)
                                                Text(item.title)
                                                    .font(.system(size: 11.5, weight: isActive ? .semibold : .regular))
                                                Text(
                                                    item.result.columns.isEmpty
                                                        ? "影响 \(item.result.affectedRows) 行"
                                                        : "\(item.result.rows.count) 行"
                                                )
                                                .font(.system(size: 10.5).monospacedDigit())
                                                .foregroundStyle(.secondary)
                                            }
                                            .padding(.horizontal, 9)
                                            .frame(height: 24)
                                            .background(
                                                isActive ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08),
                                                in: RoundedRectangle(cornerRadius: 6)
                                            )
                                        }
                                        .buttonStyle(.plain)
                                        .help(item.sql)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                            }
                            .background(.bar)
                            Divider()
                        }

                        VirtualizedDataGrid(
                            result: result,
                            pendingEdits: appState.pendingEdits,
                            isEditable: appState.canEditCurrentGrid,
                            tableName: tab.tableName,
                            sortColumn: tab.sortColumn,
                            sortAscending: tab.sortAscending,
                            selectedRowIndex: $appState.selectedRowIndex,
                            onCellEdited: { row, col, newValue in
                                appState.recordCellEdit(row: row, col: col, newValue: newValue)
                            },
                            onDeleteRows: { rows in
                                Task { await appState.deleteRows(at: rows) }
                            },
                            onGenerateSQL: { kind, rowIndices in
                                let selectedRows: [[String?]] = rowIndices.compactMap { rowIdx in
                                    guard rowIdx >= 0, rowIdx < result.rows.count else { return nil }
                                    return (0..<result.columns.count).map { colIdx in
                                        let coord = CellCoordinate(row: rowIdx, col: colIdx)
                                        if appState.pendingEdits.keys.contains(coord) {
                                            return appState.pendingEdits[coord] ?? nil
                                        }
                                        return colIdx < result.rows[rowIdx].count ? result.rows[rowIdx][colIdx] : nil
                                    }
                                }
                                let connProfile = appState.profiles.first(where: { $0.id == tab.connectionID })
                                generatedSQLRequest = GeneratedSQLRequest(
                                    kind: kind,
                                    connectionTitle: connProfile?.name ?? tab.database ?? "SQL",
                                    isPostgreSQL: connProfile?.engine == .postgresql,
                                    database: tab.database,
                                    schema: tab.schema,
                                    tableName: tab.tableName ?? "table_name",
                                    columns: result.columns,
                                    columnTypes: result.columnTypes,
                                    primaryKeyColumns: tab.columns.filter(\.isPrimaryKey).map(\.name),
                                    rows: selectedRows
                                )
                            },
                            onSortColumn: tab.tableName != nil ? { col in
                                Task { await appState.toggleSort(column: col) }
                            } : nil
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView(
                        "暂无查询结果",
                        systemImage: "tablecells",
                        description: Text("点击左侧数据表，或在上方输入 SQL 后按 ⌘↩ 执行。")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    if !appState.pendingEdits.isEmpty {
                        Button {
                            appState.discardPendingEdits()
                        } label: {
                            Text("放弃修改")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)

                        Button {
                            Task { await appState.commitPendingEdits() }
                        } label: {
                            Label("提交修改 (\(appState.pendingEdits.count))", systemImage: "checkmark.circle.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                        .buttonStyle(.plain)

                        Divider()
                            .frame(height: 14)
                    }

                    if appState.isBusy {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(appState.statusMessage)
                        .font(.caption.monospacedDigit().weight(tab.errorMessage != nil ? .semibold : .regular))
                        .foregroundStyle(tab.errorMessage != nil ? Color.red : Color.secondary)

                    if showExecuteButton {
                        Divider()
                            .frame(height: 14)

                        Button {
                            let override = editorController.hasSelection ? editorController.selectedText : nil
                            Task { await appState.runCurrentSQL(overrideSQL: override) }
                        } label: {
                            Label(
                                editorController.hasSelection ? "执行选中 (⌘↩)" : "执行 (⌘↩)",
                                systemImage: "play.fill"
                            )
                            .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassEffect(.regular, in: .capsule)
            }
            .padding(14)
        }
    }

    private func tableModeStrip(tab: SQLWorkspaceTab) -> some View {
        let barFont = Font.system(size: 11.5, weight: .medium)
        return HStack(spacing: 8) {
            Picker("", selection: Binding(
                get: { tab.viewMode },
                set: { newMode in
                    Task { await appState.switchTableViewMode(newMode) }
                }
            )) {
                ForEach(TableTabMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .font(barFont)
            .fixedSize()

            if tab.viewMode == .data {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    TextField(
                        "快速 WHERE 筛选（例如 status = 1）",
                        text: Binding(
                            get: { appState.activeTab?.filterWhere ?? "" },
                            set: { val in
                                if let idx = appState.activeTabIndex {
                                    appState.sqlTabs[idx].filterWhere = val
                                }
                            }
                        )
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5, design: .monospaced))
                    .onSubmit {
                        Task { await appState.applyTableFilter(appState.activeTab?.filterWhere ?? "") }
                    }
                }
                .padding(.horizontal, 8)
                .frame(maxWidth: 300, minHeight: 25, maxHeight: 25)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))

                Spacer()

                if let conn = appState.profile(for: tab.connectionID),
                   let db = tab.database,
                   let tbl = tab.tableName {
                    Button {
                        Task {
                            await appState.openEditTableDesigner(
                                connection: conn,
                                database: db,
                                schema: tab.schema,
                                tableName: tbl
                            )
                        }
                    } label: {
                        Label("设计表", systemImage: "pencil.and.list.clipboard")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .font(barFont)
                }

                Button {
                    appState.showInsertRowSheet = true
                } label: {
                    Label("新增行", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .font(barFont)

                Button {
                    Task { await appState.refreshCurrentTableData() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .font(barFont)
                .help("刷新当前表数据")

                Divider()
                    .frame(height: 16)

                HStack(spacing: 4) {
                    if let total = tab.totalRowCount {
                        let totalPages = max(1, Int(ceil(Double(total) / Double(max(1, tab.pageSize)))))
                        Text("共 \(total) 行 · 第 \(tab.pageIndex + 1)/\(totalPages) 页")
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.trailing, 4)
                    } else {
                        Text("第 \(tab.pageIndex + 1) 页")
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 48)
                    }

                    Button {
                        Task { await appState.prevPage() }
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .font(barFont)
                    .disabled(tab.pageIndex == 0 || appState.isBusy)

                    Button {
                        Task { await appState.nextPage() }
                    } label: {
                        Image(systemName: "chevron.right")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .font(barFont)
                    .disabled(appState.isBusy || (tab.result?.rows.count ?? 0) < tab.pageSize)

                    Picker("", selection: Binding(
                        get: { tab.pageSize },
                        set: { newSize in
                            Task { await appState.setPageSize(newSize) }
                        }
                    )) {
                        Text("100条").tag(100)
                        Text("500条").tag(500)
                        Text("1000条").tag(1000)
                        Text("2000条").tag(2000)
                    }
                    .frame(width: 82)
                    .controlSize(.small)
                    .font(barFont)
                }
            } else {
                Spacer()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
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

                ForEach(appState.sqlTabs) { tab in
                    let isActive = !appState.showingObjectBrowser && appState.activeDesignerID == nil && appState.activeTabID == tab.id
                    HStack(spacing: 6) {
                        Image(systemName: tab.tableName != nil ? "tablecells" : "terminal")
                            .font(.system(size: 11.5))
                            .foregroundStyle(isActive ? Color.accentColor : .secondary)
                        Text(tab.title)
                            .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                            .lineLimit(1)
                        if !tab.pendingEdits.isEmpty {
                            Circle()
                                .fill(.orange)
                                .frame(width: 6, height: 6)
                        }
                        Button {
                            appState.closeTab(tab.id)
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
                        Task { await appState.selectTab(tab.id) }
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

    // MARK: - 右侧检查器

    private var inspectorView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Picker("", selection: $inspectorTab) {
                    ForEach(InspectorTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
            .background(.bar)

            Divider()

            switch inspectorTab {
            case .rowDetail:
                inspectorRowDetailView
            case .structure:
                inspectorStructureView
            case .ddl:
                inspectorDDLView
            case .history:
                inspectorHistoryView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var inspectorRowDetailView: some View {
        if let result = appState.queryResult,
           let rowIdx = appState.selectedRowIndex,
           rowIdx < result.rows.count {
            List {
                Section("第 #\(rowIdx + 1) 行（共 \(result.columns.count) 列）") {
                    ForEach(Array(result.columns.enumerated()), id: \.offset) { idx, colName in
                        let rawVal = idx < result.rows[rowIdx].count ? result.rows[rowIdx][idx] : nil
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(colName)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(rawVal ?? "NULL", forType: .string)
                                    appState.statusMessage = "已复制字段「\(colName)」"
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                .buttonStyle(.plain)
                                .help("复制字段值")
                            }
                            if let val = rawVal {
                                Text(val)
                                    .font(.callout.monospaced())
                                    .textSelection(.enabled)
                            } else {
                                Text("NULL")
                                    .font(.callout.monospaced().italic())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.vertical, 1)
                    }
                }
            }
            .listStyle(.inset)
        } else {
            ContentUnavailableView(
                "未选中数据行",
                systemImage: "list.bullet.rectangle",
                description: Text("点击左侧数据表中的任意一行，即可在此查看完整字段值。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var inspectorStructureView: some View {
        if !appState.columns.isEmpty && appState.activeProfile?.engine.isSQL == true {
            List {
                Section("表结构（\(appState.selectedTable ?? "") · \(appState.columns.count) 列）") {
                    ForEach(appState.columns) { col in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 4) {
                                if col.isPrimaryKey {
                                    Image(systemName: "key.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                                Text(col.name)
                                    .font(.callout.monospaced().weight(.medium))
                                Spacer()
                                Text(col.isNullable ? "NULL" : "NOT NULL")
                                    .font(.caption2)
                                    .foregroundStyle(col.isNullable ? Color.secondary : Color.orange)
                            }
                            Text(col.dataType)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            if let comment = col.comment, !comment.isEmpty {
                                Text(comment)
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(2)
                            }
                        }
                        .padding(.vertical, 1)
                    }
                }
            }
            .listStyle(.inset)
        } else {
            ContentUnavailableView(
                "暂无表结构",
                systemImage: "tablecells",
                description: Text("打开任意数据表后，可在此快速查看字段与类型。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var inspectorDDLView: some View {
        if let tab = appState.activeTab, let table = tab.tableName {
            VStack(spacing: 0) {
                HStack {
                    Text(table)
                        .font(.caption.monospaced().weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(tab.tableDDL, forType: .string)
                        appState.statusMessage = "已复制 DDL 建表语句"
                    } label: {
                        Label("复制", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(tab.tableDDL.isEmpty)
                }
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(.bar)

                Divider()

                ScrollView {
                    Text(tab.tableDDL.isEmpty ? "正在加载 DDL…" : tab.tableDDL)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .background(Color(nsColor: .textBackgroundColor))
            }
            .task(id: tab.id) {
                if tab.tableDDL.isEmpty {
                    await appState.loadCurrentTabIndexesAndDDL()
                }
            }
        } else {
            ContentUnavailableView(
                "暂无 DDL",
                systemImage: "doc.plaintext",
                description: Text("打开任意数据表后，可在此查看完整建表语句。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var inspectorHistoryView: some View {
        if !appState.queryHistory.isEmpty {
            List {
                Section {
                    ForEach(appState.queryHistory.prefix(30)) { item in
                        Button {
                            appState.loadHistoryIntoEditor(item)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(item.succeeded ? .green : .red)
                                        .frame(width: 6, height: 6)
                                    Text(item.database ?? "SQL")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text("\(item.durationMs) ms")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                                Text(item.sql.replacingOccurrences(of: "\n", with: " "))
                                    .font(.caption.monospaced())
                                    .lineLimit(2)
                                    .foregroundStyle(.primary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    HStack {
                        Text("最近查询历史（\(min(appState.queryHistory.count, 30))）")
                        Spacer()
                        Button("清空") {
                            appState.clearQueryHistory()
                        }
                        .font(.caption2)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.inset)
        } else {
            ContentUnavailableView(
                "暂无查询历史",
                systemImage: "clock",
                description: Text("执行 SQL 后会记录在这里，点击即可回填到编辑器。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct SidebarRowView<Label: View>: View {
    let depth: Int
    let hasChevron: Bool
    var isExpanded: Bool = false
    let isSelected: Bool
    var onToggleExpand: (() -> Void)? = nil
    let onSingleClick: () -> Void
    var onDoubleClick: (() -> Void)? = nil
    @ViewBuilder let label: (Bool) -> Label

    @State private var isHovered: Bool = false
    @State private var lastClickTime: Date? = nil

    var body: some View {
        HStack(spacing: 3) {
            if hasChevron {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.white.opacity(0.9) : Color.secondary)
                    .frame(width: 14, height: 22)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        onToggleExpand?()
                    }
            } else {
                Spacer()
                    .frame(width: 14)
            }

            label(isSelected)
        }
        .padding(.leading, CGFloat(depth) * 14 + 4)
        .padding(.trailing, 8)
        .frame(height: 22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isSelected
                ? Color.accentColor
                : (isHovered ? Color.primary.opacity(0.06) : Color.clear),
            in: RoundedRectangle(cornerRadius: 5)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
        .onTapGesture {
            let clickCount = NSApp.currentEvent?.clickCount ?? 1
            let now = Date()
            let isDouble = clickCount >= 2 || (lastClickTime.map { now.timeIntervalSince($0) < 0.28 } ?? false)
            lastClickTime = isDouble ? nil : now
            if isDouble, let onDoubleClick {
                onDoubleClick()
            } else {
                onSingleClick()
            }
        }
    }
}
