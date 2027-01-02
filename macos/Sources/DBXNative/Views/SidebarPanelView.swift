import AppKit
import SwiftUI

private struct RenameTableTarget: Identifiable {
    let id = UUID()
    let connectionID: String
    let database: String
    let schema: String?
    let oldName: String
}

private struct CreatePGSchemaTarget: Identifiable {
    let id = UUID()
    let connectionID: String
    let database: String
}

private struct RenamePGSchemaTarget: Identifiable {
    let id = UUID()
    let connectionID: String
    let database: String
    let oldName: String
}

private struct SidebarFlushRedisTarget: Identifiable {
    let id = UUID()
    let connectionID: String
    let connectionName: String
    let database: String
}

/// 左侧连接与对象树形侧边栏（独立 View 结构体，隔离 @Observable 重绘范围）
struct SidebarPanelView: View {
    @Bindable var appState: AppState

    @State private var showCreateGroupSheet: Bool = false
    @State private var renamingGroup: ConnectionGroup? = nil
    @State private var groupNameInput: String = ""
    @State private var dropTargetConnectionID: String? = nil
    @State private var dropTargetGroupID: String? = nil
    @State private var renameTableTarget: RenameTableTarget? = nil
    @State private var renameTableInput: String = ""
    @State private var createPGSchemaTarget: CreatePGSchemaTarget? = nil
    @State private var createPGSchemaInput: String = ""
    @State private var createPGSchemaError: String? = nil
    @State private var renamePGSchemaTarget: RenamePGSchemaTarget? = nil
    @State private var renamePGSchemaInput: String = ""
    @State private var renamePGSchemaError: String? = nil
    @State private var pendingSidebarFlushRedisTarget: SidebarFlushRedisTarget? = nil
    @State private var pendingDeleteConnection: ConnectionProfile? = nil
    @FocusState private var isSidebarSearchFocused: Bool
    @FocusState private var isSidebarTreeFocused: Bool

    var body: some View {
        sidebarTreeView
            .sheet(item: $createPGSchemaTarget) { target in
                VStack(spacing: 0) {
                    HStack {
                        Label("新建 Schema — \(target.database)", systemImage: "square.stack.3d.up")
                            .font(.title3.weight(.semibold))
                        Spacer()
                    }
                    .padding(18)

                    Form {
                        TextField("Schema 名称", text: $createPGSchemaInput, prompt: Text("例如：analytics"))
                            .onChange(of: createPGSchemaInput) { _, _ in
                                if createPGSchemaError != nil { createPGSchemaError = nil }
                            }
                        if let err = createPGSchemaError {
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.red)
                                Text(err)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                            }
                        }
                    }
                    .formStyle(.grouped)

                    Divider()

                    HStack {
                        Spacer()
                        Button("取消") {
                            createPGSchemaTarget = nil
                            createPGSchemaError = nil
                        }
                        .keyboardShortcut(.cancelAction)
                        Button("创建 Schema") {
                            let name = createPGSchemaInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !name.isEmpty else { return }
                            Task {
                                appState.errorMessage = nil
                                createPGSchemaError = nil
                                await appState.createPGSchema(
                                    connectionID: target.connectionID,
                                    database: target.database,
                                    schemaName: name
                                )
                                if let err = appState.errorMessage, !err.isEmpty {
                                    createPGSchemaError = err
                                } else {
                                    createPGSchemaTarget = nil
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(createPGSchemaInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .padding(14)
                }
                .frame(minWidth: 400, idealWidth: 400, minHeight: 200)
            }
            .sheet(item: $renamePGSchemaTarget) { target in
                VStack(spacing: 0) {
                    HStack {
                        Label("重命名 Schema", systemImage: "pencil")
                            .font(.title3.weight(.semibold))
                        Spacer()
                    }
                    .padding(18)

                    Form {
                        LabeledContent("原 Schema") {
                            Text(target.oldName)
                                .foregroundStyle(.secondary)
                        }
                        TextField("新 Schema 名称", text: $renamePGSchemaInput, prompt: Text("请输入新的 Schema 名称"))
                            .onChange(of: renamePGSchemaInput) { _, _ in
                                if renamePGSchemaError != nil { renamePGSchemaError = nil }
                            }
                        if let err = renamePGSchemaError {
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.red)
                                Text(err)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                            }
                        }
                    }
                    .formStyle(.grouped)

                    Divider()

                    HStack {
                        Spacer()
                        Button("取消") {
                            renamePGSchemaTarget = nil
                            renamePGSchemaError = nil
                        }
                        .keyboardShortcut(.cancelAction)
                        Button("确认重命名") {
                            let newName = renamePGSchemaInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !newName.isEmpty, newName != target.oldName else { return }
                            Task {
                                appState.errorMessage = nil
                                renamePGSchemaError = nil
                                await appState.renamePGSchema(
                                    connectionID: target.connectionID,
                                    database: target.database,
                                    oldName: target.oldName,
                                    newName: newName
                                )
                                if let err = appState.errorMessage, !err.isEmpty {
                                    renamePGSchemaError = err
                                } else {
                                    renamePGSchemaTarget = nil
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(
                            renamePGSchemaInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || renamePGSchemaInput.trimmingCharacters(in: .whitespacesAndNewlines) == target.oldName
                        )
                    }
                    .padding(14)
                }
                .frame(minWidth: 400, idealWidth: 400, minHeight: 220)
            }
            .sheet(item: $renameTableTarget) { target in
                VStack(spacing: 0) {
                    HStack {
                        Label("重命名表", systemImage: "pencil")
                            .font(.title3.weight(.semibold))
                        Spacer()
                    }
                    .padding(18)

                    Form {
                        LabeledContent("原表名") {
                            Text(target.oldName)
                                .foregroundStyle(.secondary)
                        }
                        TextField("新表名", text: $renameTableInput, prompt: Text("请输入新的表名"))
                    }
                    .formStyle(.grouped)

                    Divider()

                    HStack {
                        Spacer()
                        Button("取消") {
                            renameTableTarget = nil
                        }
                        .keyboardShortcut(.cancelAction)
                        Button("确认重命名") {
                            let newName = renameTableInput
                            renameTableTarget = nil
                            Task {
                                await appState.renameTable(
                                    connectionID: target.connectionID,
                                    database: target.database,
                                    schema: target.schema,
                                    oldName: target.oldName,
                                    newName: newName
                                )
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(renameTableInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || renameTableInput == target.oldName)
                    }
                    .padding(14)
                }
                .frame(width: 400, height: 220)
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
                "确认清空 Redis 数据库？",
                isPresented: Binding(
                    get: { pendingSidebarFlushRedisTarget != nil },
                    set: { if !$0 { pendingSidebarFlushRedisTarget = nil } }
                ),
                presenting: pendingSidebarFlushRedisTarget
            ) { target in
                Button("取消", role: .cancel) {
                    pendingSidebarFlushRedisTarget = nil
                }
                Button("确认清空 (FLUSHDB)", role: .destructive) {
                    pendingSidebarFlushRedisTarget = nil
                    Task {
                        appState.selectedProfileID = target.connectionID
                        appState.selectedDatabase = target.database
                        await appState.flushCurrentRedisDB()
                    }
                }
            } message: { target in
                Text("将清空连接「\(target.connectionName)」中 \(target.database) 的全部 Key，操作不可撤销。")
            }
            .alert(
                "确认删除连接？",
                isPresented: Binding(
                    get: { pendingDeleteConnection != nil },
                    set: { if !$0 { pendingDeleteConnection = nil } }
                ),
                presenting: pendingDeleteConnection
            ) { profile in
                Button("取消", role: .cancel) {
                    pendingDeleteConnection = nil
                }
                Button("确认删除", role: .destructive) {
                    pendingDeleteConnection = nil
                    Task { await appState.deleteConnection(profile) }
                }
            } message: { profile in
                Text("将移除连接配置「\(profile.name)」（\(profile.displayAddress)）及其保存在钥匙串中的密码/密钥，不会影响数据库本身。此操作不可撤销。")
            }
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
                TextField("过滤库、Schema 或表… (⌘0)", text: $appState.sidebarFilter)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .focused($isSidebarSearchFocused)
                    .onKeyPress(.downArrow) {
                        isSidebarTreeFocused = true
                        moveSidebarSelection(delta: 1)
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        if !appState.sidebarFilter.isEmpty {
                            appState.sidebarFilter = ""
                            return .handled
                        }
                        return .ignored
                    }
                if !appState.sidebarFilter.isEmpty {
                    Button {
                        appState.sidebarFilter = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除侧边栏过滤")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 4)
            .onChange(of: appState.sidebarSearchFocusTriggerToken) { _, _ in
                isSidebarSearchFocused = true
            }

            ScrollViewReader { scrollProxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(appState.connectionGroups) { group in
                            groupTreeNode(group, depth: 0)
                        }
                        ForEach(appState.ungroupedProfiles) { profile in
                            connectionTreeNode(profile, depth: 0)
                                .id("conn::\(profile.id)")
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .environment(\.sidebarTreeIsFocused, isSidebarTreeFocused)
                .onChange(of: appState.selectedProfileID) { _, newID in
                    if let newID {
                        withAnimation(.easeInOut(duration: 0.14)) {
                            scrollProxy.scrollTo("conn::\(newID)", anchor: .center)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
            .focusable()
            .focused($isSidebarTreeFocused)
            .focusEffectDisabled()
            .onKeyPress(.downArrow) {
                moveSidebarSelection(delta: 1)
                return .handled
            }
            .onKeyPress(.upArrow) {
                moveSidebarSelection(delta: -1)
                return .handled
            }
            .onKeyPress(.rightArrow) {
                expandOrStepIntoSelectedSidebarNode()
                return .handled
            }
            .onKeyPress(.leftArrow) {
                collapseOrStepOutSelectedSidebarNode()
                return .handled
            }
            .onKeyPress(.return) {
                activateSelectedSidebarNode()
                return .handled
            }
            .contextMenu {
                Button("新建连接") {
                    appState.beginCreateConnection()
                }
                Button("关闭所有连接") {
                    appState.requestDisconnectAllConnections()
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

    private func groupTreeNode(_ group: ConnectionGroup, depth: Int) -> some View {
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

        return VStack(alignment: .leading, spacing: 1) {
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
                        appState.requestDisconnectGroup(id: group.id)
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
        }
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
                    if profile.environment != .none {
                        Text(profile.environment.shortLabel)
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(selected ? .white : profile.environment.tintColor)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(
                                (selected ? Color.white.opacity(0.22) : profile.environment.tintColor.opacity(0.14)),
                                in: RoundedRectangle(cornerRadius: 3)
                            )
                    }
                    if profile.isReadOnly {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(selected ? .white.opacity(0.85) : .secondary)
                            .help("只读保护模式")
                    }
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
            .help("\(profile.engine.displayName) · \(profile.displayAddress)")
            .contextMenu {
                Button("刷新数据库") {
                    Task { await appState.selectAndConnect(profile: profile) }
                }
                if !profile.engine.isLocalFile {
                    Button("显示数据库…") {
                        appState.visibleDatabasesTarget = profile
                    }
                }
                if profile.engine.isSQL && !profile.engine.isLocalFile && isConnected {
                    Button("新建数据库…") {
                        appState.createDatabaseTarget = profile
                    }
                }
                Button("编辑连接…") {
                    appState.beginEditConnection(profile)
                }
                Button("克隆连接") {
                    appState.cloneConnection(profile)
                }
                Button("复制连接串 URI") {
                    let uri: String = {
                        switch profile.engine {
                        case .sqlite:
                            return "sqlite://\(profile.database)"
                        case .redis:
                            let scheme = profile.useTLS ? "rediss" : "redis"
                            let userPart = profile.username.isEmpty ? "" : "\(profile.username)@"
                            return "\(scheme)://\(userPart)\(profile.host):\(profile.port)/\(profile.database.isEmpty ? "0" : profile.database)"
                        case .postgresql:
                            let db = profile.database.isEmpty ? "postgres" : profile.database
                            return "postgres://\(profile.username)@\(profile.host):\(profile.port)/\(db)"
                        case .mysql, .mariadb:
                            let dbPart = profile.database.isEmpty ? "" : "/\(profile.database)"
                            return "mysql://\(profile.username)@\(profile.host):\(profile.port)\(dbPart)"
                        }
                    }()
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(uri, forType: .string)
                    appState.statusMessage = "已复制连接串 URI（已脱敏密码）"
                }
                if !profile.engine.isLocalFile {
                    Button("活动进程监控…") {
                        appState.processMonitorConnection = profile
                    }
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
                        appState.requestDisconnect(profile: profile)
                    }
                }
                Divider()
                Button("删除连接…", role: .destructive) {
                    pendingDeleteConnection = profile
                }
            }

            if isExpanded {
                let dbs = appState.databases(for: profile.id)
                if dbs.isEmpty {
                    let hasHidden = isConnected && !(appState.databasesByConnection[profile.id] ?? []).isEmpty
                    emptyCategoryLeaf(
                        hasHidden ? "已隐藏全部数据库（右键连接选择显示）" : (isConnected ? "暂无匹配数据库" : "正在连接…"),
                        depth: depth + 1
                    )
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
                        appState.selectedProfileID = profile.id
                        appState.selectedDatabase = db.name
                        if profile.engine != .postgresql {
                            appState.selectedSchema = nil
                        }
                        let shouldShowBrowser = appState.showingObjectBrowser
                            || (appState.sqlTabs.filter { !appState.detachedTabIDs.contains($0.id) }.isEmpty && appState.activeDesignerID == nil)
                        if shouldShowBrowser {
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
                            appState.requestCloseDatabase(connectionID: profile.id, database: db.name)
                        }
                    } else {
                        Button("打开数据库") {
                            Task { await appState.expandAndLoadDatabase(connectionID: profile.id, database: db.name) }
                        }
                    }
                    if !profile.engine.isLocalFile {
                        Divider()
                        Button("新建数据库…") {
                            appState.createDatabaseTarget = profile
                        }
                        .disabled(profile.isReadOnly)
                        Button("编辑数据库…") {
                            appState.editDatabaseTarget = EditDatabaseTarget(connection: profile, database: db.name)
                        }
                        .disabled(profile.isReadOnly)
                        Button("删除数据库 (DROP)", role: .destructive) {
                            appState.requestDropDatabase(connection: profile, database: db.name)
                        }
                        .disabled(profile.isReadOnly)
                    }
                    Divider()
                    if profile.engine == .postgresql {
                        Button("新建 Schema…") {
                            createPGSchemaInput = ""
                            createPGSchemaError = nil
                            createPGSchemaTarget = CreatePGSchemaTarget(
                                connectionID: profile.id,
                                database: db.name
                            )
                        }
                        .disabled(profile.isReadOnly)
                    }
                    Button("新建表") {
                        appState.openNewTableDesigner(connection: profile, database: db.name, schema: targetSchema)
                    }
                    .disabled(profile.isReadOnly)
                    Button("新建 SQL 查询") {
                        appState.openNewQuery(connectionID: profile.id, database: db.name, schema: targetSchema)
                    }
                    Divider()
                    Button("运行 SQL 文件…") {
                        Task { await appState.runSQLFile(connectionID: profile.id, database: db.name, schema: targetSchema) }
                    }
                    .disabled(profile.isReadOnly)
                    Menu("转储 SQL 文件") {
                        Button("结构和数据…") {
                            Task { await appState.dumpSQLFile(connectionID: profile.id, database: db.name, schema: targetSchema, tableName: nil, includeData: true) }
                        }
                        Button("仅结构…") {
                            Task { await appState.dumpSQLFile(connectionID: profile.id, database: db.name, schema: targetSchema, tableName: nil, includeData: false) }
                        }
                    }
                    Button("生成数据库文档 (Markdown / HTML)…") {
                        appState.databaseDocTarget = DatabaseDocTarget(
                            connectionID: profile.id,
                            database: db.name,
                            schema: targetSchema
                        )
                    }
                    Button("查看 ER 关系图 (ERD)…") {
                        appState.erDiagramTarget = ERDiagramTarget(
                            connectionID: profile.id,
                            database: db.name,
                            schema: targetSchema
                        )
                    }
                    Button("整库 / 多表逻辑备份…") {
                        appState.databaseBackupTarget = DatabaseBackupTarget(
                            connectionID: profile.id,
                            database: db.name,
                            schema: targetSchema
                        )
                    }
                    Button("跨连接表数据传输…") {
                        appState.dataTransferTarget = DataTransferTarget(
                            sourceConnectionID: profile.id,
                            sourceDatabase: db.name,
                            sourceSchema: targetSchema,
                            sourceTableName: nil
                        )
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
                    pendingSidebarFlushRedisTarget = SidebarFlushRedisTarget(
                        connectionID: profile.id,
                        connectionName: profile.name,
                        database: db.name
                    )
                }
                .disabled(profile.isReadOnly)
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
                    appState.selectedProfileID = profile.id
                    appState.selectedDatabase = db.name
                    appState.selectedSchema = schema
                    let shouldShowBrowser = appState.showingObjectBrowser
                        || (appState.sqlTabs.filter { !appState.detachedTabIDs.contains($0.id) }.isEmpty && appState.activeDesignerID == nil)
                    if shouldShowBrowser {
                        Task {
                            await appState.showObjectBrowser(
                                connectionID: profile.id,
                                database: db.name,
                                schema: schema,
                                filter: .all
                            )
                        }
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
                .disabled(profile.isReadOnly)
                Menu("新建对象模板") {
                    Button("新建视图 (CREATE VIEW)") {
                        appState.openNewObjectTemplate(connectionID: profile.id, database: db.name, schema: schema, kind: .view)
                    }
                    Button("新建函数 (CREATE FUNCTION)") {
                        appState.openNewObjectTemplate(connectionID: profile.id, database: db.name, schema: schema, kind: .function)
                    }
                    Button("新建触发器 (CREATE TRIGGER)") {
                        appState.openNewObjectTemplate(connectionID: profile.id, database: db.name, schema: schema, kind: .trigger)
                    }
                    Button("新建序列 (CREATE SEQUENCE)") {
                        appState.openNewObjectTemplate(connectionID: profile.id, database: db.name, schema: schema, kind: .sequence)
                    }
                }
                .disabled(profile.isReadOnly)
                Button("新建 SQL 查询") {
                    appState.openNewQuery(connectionID: profile.id, database: db.name, schema: schema)
                }
                Divider()
                Button("运行 SQL 文件…") {
                    Task { await appState.runSQLFile(connectionID: profile.id, database: db.name, schema: schema) }
                }
                .disabled(profile.isReadOnly)
                Menu("转储 SQL 文件") {
                    Button("结构和数据…") {
                        Task { await appState.dumpSQLFile(connectionID: profile.id, database: db.name, schema: schema, tableName: nil, includeData: true) }
                    }
                    Button("仅结构…") {
                        Task { await appState.dumpSQLFile(connectionID: profile.id, database: db.name, schema: schema, tableName: nil, includeData: false) }
                    }
                }
                Button("生成数据库文档 (Markdown / HTML)…") {
                    appState.databaseDocTarget = DatabaseDocTarget(
                        connectionID: profile.id,
                        database: db.name,
                        schema: schema
                    )
                }
                Button("查看 ER 关系图 (ERD)…") {
                    appState.erDiagramTarget = ERDiagramTarget(
                        connectionID: profile.id,
                        database: db.name,
                        schema: schema
                    )
                }
                Button("整库 / 多表逻辑备份…") {
                    appState.databaseBackupTarget = DatabaseBackupTarget(
                        connectionID: profile.id,
                        database: db.name,
                        schema: schema
                    )
                }
                Button("跨连接表数据传输…") {
                    appState.dataTransferTarget = DataTransferTarget(
                        sourceConnectionID: profile.id,
                        sourceDatabase: db.name,
                        sourceSchema: schema,
                        sourceTableName: nil
                    )
                }
                Divider()
                Button("新建 Schema…") {
                    createPGSchemaInput = ""
                    createPGSchemaError = nil
                    createPGSchemaTarget = CreatePGSchemaTarget(
                        connectionID: profile.id,
                        database: db.name
                    )
                }
                .disabled(profile.isReadOnly)
                Button("刷新 Schema 对象") {
                    Task { await appState.loadDatabaseObjects(connectionID: profile.id, database: db.name, schema: schema, forceRefresh: true) }
                }
                if schema != "public" {
                    Divider()
                    Button("重命名 Schema…") {
                        renamePGSchemaInput = schema
                        renamePGSchemaError = nil
                        renamePGSchemaTarget = RenamePGSchemaTarget(
                            connectionID: profile.id,
                            database: db.name,
                            oldName: schema
                        )
                    }
                    .disabled(profile.isReadOnly)
                    Button("删除 Schema (DROP)", role: .destructive) {
                        appState.requestDropPGSchema(connectionID: profile.id, database: db.name, schemaName: schema, cascade: false)
                    }
                    .disabled(profile.isReadOnly)
                    Button("级联删除 Schema (CASCADE)", role: .destructive) {
                        appState.requestDropPGSchema(connectionID: profile.id, database: db.name, schemaName: schema, cascade: true)
                    }
                    .disabled(profile.isReadOnly)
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
        let pinnedList = appState.pinnedTables(for: profile.id, database: db.name, schema: schema)
        let tableItems = appState.objects(for: profile.id, database: db.name, schema: schema, kind: .table)
        let viewItems = appState.objects(for: profile.id, database: db.name, schema: schema, kind: .view)
        let procItems = appState.objects(for: profile.id, database: db.name, schema: schema, kind: .procedure)
        let funcItems = appState.objects(for: profile.id, database: db.name, schema: schema, kind: .function)
        let sequenceItems = appState.objects(for: profile.id, database: db.name, schema: schema, kind: .sequence)
        let triggerItems = appState.objects(for: profile.id, database: db.name, schema: schema, kind: .trigger)
        let eventItems = appState.objects(for: profile.id, database: db.name, schema: schema, kind: .event)
        let savedList = appState.savedQueries(for: profile.id, database: db.name, schema: schema)

        if !pinnedList.isEmpty {
            let isPinnedExpanded = !appState.collapsedPinnedScopeKeys.contains(scopePrefix)
            let togglePinnedExpand = {
                if appState.collapsedPinnedScopeKeys.contains(scopePrefix) {
                    appState.collapsedPinnedScopeKeys.remove(scopePrefix)
                } else {
                    appState.collapsedPinnedScopeKeys.insert(scopePrefix)
                }
            }

            LazyVStack(alignment: .leading, spacing: 1) {
                SidebarRowView(
                    depth: depth,
                    hasChevron: true,
                    isExpanded: isPinnedExpanded,
                    isSelected: false,
                    onToggleExpand: togglePinnedExpand,
                    onSingleClick: togglePinnedExpand,
                    onDoubleClick: togglePinnedExpand
                ) { _ in
                    HStack(spacing: 6) {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                            .frame(width: 14)
                        Text("已收藏")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text("\(pinnedList.count)")
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                }

                if isPinnedExpanded {
                    ForEach(pinnedList) { entry in
                        let isSelected = appState.selectedProfileID == profile.id
                            && appState.selectedDatabase == db.name
                            && appState.selectedSchema == schema
                            && appState.selectedTable == entry.tableName

                        SidebarRowView(
                            depth: depth + 1,
                            hasChevron: false,
                            isSelected: isSelected,
                            onSingleClick: {
                                appState.selectedProfileID = profile.id
                                appState.selectedDatabase = db.name
                                appState.selectedSchema = schema
                                appState.selectedTable = entry.tableName
                                appState.selectedObjectID = "\(entry.kind.rawValue):\(entry.tableName)"
                            },
                            onDoubleClick: {
                                Task {
                                    await appState.selectTable(
                                        connectionID: profile.id,
                                        database: db.name,
                                        schema: schema,
                                        tableName: entry.tableName
                                    )
                                }
                            }
                        ) { selected in
                            HStack(spacing: 6) {
                                Image(systemName: entry.kind.systemImage)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(selected ? .white : entry.kind.tintColor)
                                    .frame(width: 14)
                                Text(entry.tableName)
                                    .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                                    .foregroundStyle(selected ? .white : .primary)
                                    .lineLimit(1)
                                Spacer()
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 9))
                                    .foregroundStyle(selected ? .white.opacity(0.8) : .orange.opacity(0.85))
                            }
                        }
                        .contextMenu {
                            Button("打开数据") {
                                Task { await appState.selectTable(connectionID: profile.id, database: db.name, schema: schema, tableName: entry.tableName) }
                            }
                            if entry.kind == .table {
                                Button("设计表（编辑表结构）") {
                                    Task { await appState.openEditTableDesigner(connection: profile, database: db.name, schema: schema, tableName: entry.tableName) }
                                }
                                .disabled(profile.isReadOnly)
                            }
                            Divider()
                            Button("取消收藏") {
                                appState.togglePinTable(
                                    connectionID: profile.id,
                                    database: db.name,
                                    schema: schema,
                                    tableName: entry.tableName,
                                    kind: entry.kind
                                )
                            }
                        }
                    }
                }
            }
        }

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

        if profile.engine != .sqlite {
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
        }

        if profile.engine == .postgresql {
            objectCategoryNode(
                key: "\(scopePrefix)::sequences",
                depth: depth,
                connectionID: profile.id,
                database: db.name,
                schema: schema,
                filter: .kind(.sequence),
                title: "序列",
                count: sequenceItems.count,
                systemImage: "list.number",
                color: .teal
            ) {
                if sequenceItems.isEmpty {
                    emptyCategoryLeaf("暂无序列", depth: depth + 1)
                } else {
                    ForEach(sequenceItems) { item in
                        objectLeafNode(profile: profile, db: db, schema: schema, item: item, depth: depth + 1)
                    }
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
            && appState.selectedObjectID == nil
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

        return LazyVStack(alignment: .leading, spacing: 1) {
            SidebarRowView(
                depth: depth,
                hasChevron: true,
                isExpanded: isExpanded,
                isSelected: isSelected,
                onToggleExpand: toggleExpand,
                onSingleClick: {
                    if let filter {
                        appState.selectedObjectID = nil
                        appState.selectedTable = nil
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
                    .disabled(conn.isReadOnly)
                    Divider()
                    Button("运行 SQL 文件…") {
                        Task { await appState.runSQLFile(connectionID: connectionID, database: database, schema: schema) }
                    }
                    .disabled(conn.isReadOnly)
                    Menu("转储 SQL 文件") {
                        Button("结构和数据…") {
                            Task { await appState.dumpSQLFile(connectionID: connectionID, database: database, schema: schema, tableName: nil, includeData: true) }
                        }
                        Button("仅结构…") {
                            Task { await appState.dumpSQLFile(connectionID: connectionID, database: database, schema: schema, tableName: nil, includeData: false) }
                        }
                    }
                    Button("生成数据库文档 (Markdown / HTML)…") {
                        appState.databaseDocTarget = DatabaseDocTarget(
                            connectionID: connectionID,
                            database: database,
                            schema: schema
                        )
                    }
                    Button("查看 ER 关系图 (ERD)…") {
                        appState.erDiagramTarget = ERDiagramTarget(
                            connectionID: connectionID,
                            database: database,
                            schema: schema
                        )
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
        let isSelected = appState.selectedProfileID == profile.id
            && appState.selectedDatabase == db.name
            && appState.selectedSchema == schema
            && (appState.selectedObjectID == item.id || (!appState.showingObjectBrowser && appState.selectedTable == item.name))
        let canPin = item.kind == .table || item.kind == .view
        let isPinned = canPin && appState.isTablePinned(
            connectionID: profile.id,
            database: db.name,
            schema: schema,
            tableName: item.name
        )

        return SidebarRowView(
            depth: depth,
            hasChevron: false,
            isSelected: isSelected,
            onSingleClick: {
                appState.selectedProfileID = profile.id
                appState.selectedDatabase = db.name
                appState.selectedSchema = schema
                appState.selectedTable = item.name
                appState.selectedObjectID = item.id
            },
            onDoubleClick: {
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
                if isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(selected ? .white.opacity(0.8) : .orange.opacity(0.85))
                }
            }
        }
        .contextMenu {
            if item.kind == .table || item.kind == .view {
                Button("打开数据") {
                    Task { await appState.selectTable(connectionID: profile.id, database: db.name, schema: schema, tableName: item.name) }
                }
                Button(isPinned ? "取消收藏" : "收藏（置顶）") {
                    appState.togglePinTable(
                        connectionID: profile.id,
                        database: db.name,
                        schema: schema,
                        tableName: item.name,
                        kind: item.kind
                    )
                }
            }
            if item.kind == .table {
                Button("设计表（编辑表结构）") {
                    Task { await appState.openEditTableDesigner(connection: profile, database: db.name, schema: schema, tableName: item.name) }
                }
                .disabled(profile.isReadOnly)
                Button("重命名表…") {
                    renameTableInput = item.name
                    renameTableTarget = RenameTableTarget(
                        connectionID: profile.id,
                        database: db.name,
                        schema: schema,
                        oldName: item.name
                    )
                }
                .disabled(profile.isReadOnly)
                Button("复制表名") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(item.name, forType: .string)
                    appState.statusMessage = "已复制表名 \(item.name)"
                }
                Button("复制 SELECT 查询语句") {
                    let qualified = SQLBuilder.qualifiedTableTarget(
                        engine: profile.engine,
                        database: db.name,
                        schema: schema,
                        tableName: item.name
                    )
                    let selectSQL = "SELECT * FROM \(qualified) LIMIT 100;"
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(selectSQL, forType: .string)
                    appState.statusMessage = "已复制 SELECT 查询语句"
                }
                Menu("复制表") {
                    Button("仅结构") {
                        Task { await appState.duplicateTable(connectionID: profile.id, database: db.name, schema: schema, tableName: item.name, includeData: false) }
                    }
                    Button("结构和数据") {
                        Task { await appState.duplicateTable(connectionID: profile.id, database: db.name, schema: schema, tableName: item.name, includeData: true) }
                    }
                }
                .disabled(profile.isReadOnly)
                Button("跨连接数据传输到其他库…") {
                    appState.dataTransferTarget = DataTransferTarget(
                        sourceConnectionID: profile.id,
                        sourceDatabase: db.name,
                        sourceSchema: schema,
                        sourceTableName: item.name
                    )
                }
                Divider()
                Button("生成 Mock 测试数据…") {
                    appState.mockDataTarget = MockDataTarget(connectionID: profile.id, database: db.name, schema: schema, tableName: item.name)
                }
                .disabled(profile.isReadOnly)
                Button("导入向导 (CSV / Excel / JSON / TXT)…") {
                    guard !appState.blockIfSQLReadOnly(profile.id, action: "导入数据") else { return }
                    appState.importTarget = ImportTarget(connectionID: profile.id, database: db.name, schema: schema, tableName: item.name)
                }
                .disabled(profile.isReadOnly)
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
                .disabled(profile.isReadOnly)
                if profile.engine != .sqlite {
                    Button("截断表 (TRUNCATE)", role: .destructive) {
                        appState.requestTruncateTable(connectionID: profile.id, database: db.name, schema: schema, tableName: item.name)
                    }
                    .disabled(profile.isReadOnly)
                }
                Button("删除表 (DROP)", role: .destructive) {
                    appState.requestDropTable(connectionID: profile.id, database: db.name, schema: schema, tableName: item.name)
                }
                .disabled(profile.isReadOnly)
            } else {
                Button("查看 DDL 定义") {
                    Task { await appState.openObjectDDL(connectionID: profile.id, database: db.name, schema: schema, object: item) }
                }
                Divider()
                Button("删除\(item.kind.displayName) (DROP)", role: .destructive) {
                    appState.requestDropObject(connectionID: profile.id, database: db.name, schema: schema, object: item)
                }
                .disabled(profile.isReadOnly)
            }
        }
    }

}

private struct SidebarTreeFocusedKey: EnvironmentKey {
    static let defaultValue: Bool = true
}

private extension EnvironmentValues {
    var sidebarTreeIsFocused: Bool {
        get { self[SidebarTreeFocusedKey.self] }
        set { self[SidebarTreeFocusedKey.self] = newValue }
    }
}

private struct SidebarRowView<Label: View>: View {
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.sidebarTreeIsFocused) private var isTreeFocused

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

    private var isEmphasizedSelection: Bool {
        isSelected && isTreeFocused && controlActiveState == .key
    }

    var body: some View {
        HStack(spacing: 3) {
            if hasChevron {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(isEmphasizedSelection ? Color.white.opacity(0.9) : Color.secondary)
                    .frame(width: 20, height: 22)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        onToggleExpand?()
                    }
            } else {
                Spacer()
                    .frame(width: 20)
            }

            label(isEmphasizedSelection)
        }
        .padding(.leading, CGFloat(depth) * 14 + 2)
        .padding(.trailing, 8)
        .frame(height: 22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isSelected
                ? (isEmphasizedSelection ? Color.accentColor : Color(nsColor: .unemphasizedSelectedContentBackgroundColor))
                : (isHovered ? Color.primary.opacity(0.06) : Color.clear),
            in: RoundedRectangle(cornerRadius: 5)
        )
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityValue(hasChevron ? (isExpanded ? "已展开" : "已折叠") : "")
        .onHover { hovering in
            isHovered = hovering
        }
        .onTapGesture {
            let clickCount = NSApp.currentEvent?.clickCount ?? 1
            let now = Date()
            let isDouble = clickCount >= 2 || (lastClickTime.map { now.timeIntervalSince($0) < NSEvent.doubleClickInterval } ?? false)
            lastClickTime = isDouble ? nil : now
            if isDouble, let onDoubleClick {
                onDoubleClick()
            } else {
                onSingleClick()
            }
        }
    }
}

private enum SidebarNavNode: Equatable {
    case connection(ConnectionProfile)
    case database(ConnectionProfile, DatabaseNode)
    case schema(ConnectionProfile, DatabaseNode, String)
    case table(ConnectionProfile, DatabaseNode, String?, String)
}

private extension SidebarPanelView {
    func visibleSidebarNodes() -> [SidebarNavNode] {
        var nodes: [SidebarNavNode] = []

        func appendConnection(_ profile: ConnectionProfile) {
            nodes.append(.connection(profile))
            guard appState.expandedConnectionIDs.contains(profile.id) else { return }
            let dbs = appState.databases(for: profile.id)
            for db in dbs {
                nodes.append(.database(profile, db))
                let dbKey = appState.databaseKey(connectionID: profile.id, database: db.name)
                guard appState.expandedDatabaseKeys.contains(dbKey) else { continue }
                if profile.engine == .postgresql {
                    let schemas = appState.schemasByDatabase[dbKey] ?? []
                    for schema in schemas {
                        nodes.append(.schema(profile, db, schema))
                        let schemaKey = "\(dbKey)::\(schema)"
                        guard appState.expandedSchemaKeys.contains(schemaKey) else { continue }
                        appendTables(profile: profile, db: db, schema: schema)
                    }
                } else if profile.engine.isSQL {
                    appendTables(profile: profile, db: db, schema: nil)
                }
            }
        }

        func appendTables(profile: ConnectionProfile, db: DatabaseNode, schema: String?) {
            let scopePrefix = appState.objectCacheKey(connectionID: profile.id, database: db.name, schema: schema)
            if appState.expandedCategoryKeys.contains("\(scopePrefix)::tables") {
                for item in appState.objects(for: profile.id, database: db.name, schema: schema, kind: .table) {
                    nodes.append(.table(profile, db, schema, item.name))
                }
            }
            if appState.expandedCategoryKeys.contains("\(scopePrefix)::views") {
                for item in appState.objects(for: profile.id, database: db.name, schema: schema, kind: .view) {
                    nodes.append(.table(profile, db, schema, item.name))
                }
            }
        }

        for group in appState.connectionGroups {
            if appState.expandedGroupIDs.contains(group.id) {
                for profile in appState.profiles(inGroup: group.id) {
                    appendConnection(profile)
                }
            }
        }
        for profile in appState.ungroupedProfiles {
            appendConnection(profile)
        }
        return nodes
    }

    func currentSelectedSidebarNodeIndex(in nodes: [SidebarNavNode]) -> Int? {
        guard let connID = appState.selectedProfileID else { return nil }
        if let table = appState.selectedTable, let db = appState.selectedDatabase {
            if let idx = nodes.firstIndex(where: {
                if case .table(let p, let d, let s, let t) = $0 {
                    return p.id == connID && d.name == db && s == appState.selectedSchema && t == table
                }
                return false
            }) {
                return idx
            }
        }
        if let schema = appState.selectedSchema, let db = appState.selectedDatabase {
            if let idx = nodes.firstIndex(where: {
                if case .schema(let p, let d, let s) = $0 {
                    return p.id == connID && d.name == db && s == schema
                }
                return false
            }) {
                return idx
            }
        }
        if let db = appState.selectedDatabase {
            if let idx = nodes.firstIndex(where: {
                if case .database(let p, let d) = $0 {
                    return p.id == connID && d.name == db
                }
                return false
            }) {
                return idx
            }
        }
        return nodes.firstIndex(where: {
            if case .connection(let p) = $0 {
                return p.id == connID
            }
            return false
        })
    }

    func applySidebarNodeSelection(_ node: SidebarNavNode) {
        switch node {
        case .connection(let profile):
            appState.selectedProfileID = profile.id
            appState.selectedDatabase = nil
            appState.selectedSchema = nil
            appState.selectedTable = nil
            appState.showingObjectBrowser = false
        case .database(let profile, let db):
            appState.selectedProfileID = profile.id
            appState.selectedDatabase = db.name
            appState.selectedSchema = nil
            appState.selectedTable = nil
        case .schema(let profile, let db, let schema):
            appState.selectedProfileID = profile.id
            appState.selectedDatabase = db.name
            appState.selectedSchema = schema
            appState.selectedTable = nil
        case .table(let profile, let db, let schema, let tableName):
            appState.selectedProfileID = profile.id
            appState.selectedDatabase = db.name
            appState.selectedSchema = schema
            appState.selectedTable = tableName
        }
    }

    func moveSidebarSelection(delta: Int) {
        let nodes = visibleSidebarNodes()
        guard !nodes.isEmpty else { return }
        if let current = currentSelectedSidebarNodeIndex(in: nodes) {
            let next = max(0, min(nodes.count - 1, current + delta))
            applySidebarNodeSelection(nodes[next])
        } else {
            applySidebarNodeSelection(delta >= 0 ? nodes[0] : nodes[nodes.count - 1])
        }
    }

    func expandOrStepIntoSelectedSidebarNode() {
        let nodes = visibleSidebarNodes()
        guard let idx = currentSelectedSidebarNodeIndex(in: nodes) else { return }
        switch nodes[idx] {
        case .connection(let profile):
            if !appState.expandedConnectionIDs.contains(profile.id) {
                appState.expandedConnectionIDs.insert(profile.id)
                Task { await appState.selectAndConnect(profile: profile) }
            } else if idx + 1 < nodes.count {
                applySidebarNodeSelection(nodes[idx + 1])
            }
        case .database(let profile, let db):
            let dbKey = appState.databaseKey(connectionID: profile.id, database: db.name)
            if !appState.expandedDatabaseKeys.contains(dbKey) {
                appState.expandedDatabaseKeys.insert(dbKey)
                Task { await appState.expandAndLoadDatabase(connectionID: profile.id, database: db.name) }
            } else if idx + 1 < nodes.count {
                applySidebarNodeSelection(nodes[idx + 1])
            }
        case .schema(let profile, let db, let schema):
            let dbKey = appState.databaseKey(connectionID: profile.id, database: db.name)
            let schemaKey = "\(dbKey)::\(schema)"
            if !appState.expandedSchemaKeys.contains(schemaKey) {
                appState.expandedSchemaKeys.insert(schemaKey)
                Task { await appState.loadDatabaseObjects(connectionID: profile.id, database: db.name, schema: schema) }
            } else if idx + 1 < nodes.count {
                applySidebarNodeSelection(nodes[idx + 1])
            }
        case .table(let profile, let db, let schema, let tableName):
            Task { await appState.selectTable(connectionID: profile.id, database: db.name, schema: schema, tableName: tableName) }
        }
    }

    func collapseOrStepOutSelectedSidebarNode() {
        let nodes = visibleSidebarNodes()
        guard let idx = currentSelectedSidebarNodeIndex(in: nodes) else { return }
        switch nodes[idx] {
        case .connection(let profile):
            appState.expandedConnectionIDs.remove(profile.id)
        case .database(let profile, let db):
            let dbKey = appState.databaseKey(connectionID: profile.id, database: db.name)
            if appState.expandedDatabaseKeys.contains(dbKey) {
                appState.expandedDatabaseKeys.remove(dbKey)
            } else {
                applySidebarNodeSelection(.connection(profile))
            }
        case .schema(let profile, let db, let schema):
            let dbKey = appState.databaseKey(connectionID: profile.id, database: db.name)
            let schemaKey = "\(dbKey)::\(schema)"
            if appState.expandedSchemaKeys.contains(schemaKey) {
                appState.expandedSchemaKeys.remove(schemaKey)
            } else {
                applySidebarNodeSelection(.database(profile, db))
            }
        case .table(let profile, let db, let schema, _):
            if let schema {
                applySidebarNodeSelection(.schema(profile, db, schema))
            } else {
                applySidebarNodeSelection(.database(profile, db))
            }
        }
    }

    func activateSelectedSidebarNode() {
        let nodes = visibleSidebarNodes()
        guard let idx = currentSelectedSidebarNodeIndex(in: nodes) else { return }
        switch nodes[idx] {
        case .connection(let profile):
            appState.expandedConnectionIDs.insert(profile.id)
            Task { await appState.selectAndConnect(profile: profile) }
        case .database(let profile, let db):
            let dbKey = appState.databaseKey(connectionID: profile.id, database: db.name)
            appState.expandedDatabaseKeys.insert(dbKey)
            if profile.engine == .redis {
                Task { await appState.openRedisDatabase(connectionID: profile.id, database: db.name) }
            } else {
                Task {
                    await appState.expandAndLoadDatabase(connectionID: profile.id, database: db.name)
                    await appState.showObjectBrowser(
                        connectionID: profile.id,
                        database: db.name,
                        schema: profile.engine == .postgresql ? (appState.selectedSchema ?? "public") : nil,
                        filter: .all
                    )
                }
            }
        case .schema(let profile, let db, let schema):
            let dbKey = appState.databaseKey(connectionID: profile.id, database: db.name)
            appState.expandedSchemaKeys.insert("\(dbKey)::\(schema)")
            Task {
                await appState.showObjectBrowser(
                    connectionID: profile.id,
                    database: db.name,
                    schema: schema,
                    filter: .all
                )
            }
        case .table(let profile, let db, let schema, let tableName):
            Task { await appState.selectTable(connectionID: profile.id, database: db.name, schema: schema, tableName: tableName) }
        }
    }
}
