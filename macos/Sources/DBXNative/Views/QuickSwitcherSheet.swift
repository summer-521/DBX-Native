import AppKit
import SwiftUI

struct QuickSwitchEntry: Identifiable {
    enum Kind {
        case action
        case openTab(UUID)
        case connection(ConnectionProfile)
        case database(connectionID: String, database: String)
        case table(connectionID: String, database: String, schema: String?, name: String, isView: Bool)
        case savedQuery(SavedQueryItem)
    }

    let id: String
    let title: String
    let subtitle: String
    let badge: String
    let systemImage: String
    let tint: Color
    let kind: Kind
    let keywords: String
    let priorityBoost: Int
    let action: (() -> Void)?

    init(
        id: String,
        title: String,
        subtitle: String,
        badge: String,
        systemImage: String,
        tint: Color,
        kind: Kind,
        keywords: String = "",
        priorityBoost: Int = 0,
        action: (() -> Void)? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.badge = badge
        self.systemImage = systemImage
        self.tint = tint
        self.kind = kind
        self.keywords = keywords
        self.priorityBoost = priorityBoost
        self.action = action
    }
}

struct QuickSwitcherSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    @Bindable var appState: AppState
    var onOpenProcessMonitor: () -> Void

    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @FocusState private var isSearchFocused: Bool

    private var allEntries: [QuickSwitchEntry] {
        var list: [QuickSwitchEntry] = []

        // 1. Quick Actions & Tool Commands
        if let connID = appState.selectedProfileID, appState.engine(for: connID).isSQL {
            let db = appState.selectedDatabase ?? ""
            let sch = appState.selectedSchema
            list.append(QuickSwitchEntry(
                id: "act::new_query",
                title: "新建 SQL 查询",
                subtitle: "在当前连接与数据库上下文中新建查询标签页",
                badge: "命令",
                systemImage: "terminal",
                tint: .accentColor,
                kind: .action,
                keywords: "new query sql tab",
                priorityBoost: 15,
                action: {
                    appState.openNewQuery(connectionID: connID, database: db, schema: sch)
                }
            ))
            if let profile = appState.profile(for: connID), !db.isEmpty {
                list.append(QuickSwitchEntry(
                    id: "act::new_table",
                    title: "新建数据表 (表设计器)…",
                    subtitle: "在 \(profile.name) / \(db) 中可视化创建表结构",
                    badge: "工具",
                    systemImage: "tablecells.badge.ellipsis",
                    tint: .blue,
                    kind: .action,
                    keywords: "create table designer ddl",
                    action: {
                        appState.openNewTableDesigner(connection: profile, database: db, schema: sch)
                    }
                ))
                list.append(QuickSwitchEntry(
                    id: "act::erd",
                    title: "查看 ER 关系图 (ERD)…",
                    subtitle: "可视化查看 \(db) 的表结构与外键/逻辑关系",
                    badge: "工具",
                    systemImage: "point.3.connected.trianglepath.dotted",
                    tint: .purple,
                    kind: .action,
                    keywords: "erd diagram relation schema",
                    action: {
                        appState.erDiagramTarget = ERDiagramTarget(connectionID: connID, database: db, schema: sch)
                    }
                ))
                list.append(QuickSwitchEntry(
                    id: "act::backup",
                    title: "整库 / 多表逻辑备份…",
                    subtitle: "将 \(db) 导出为单事务 SQL 备份文件",
                    badge: "工具",
                    systemImage: "externaldrive.badge.checkmark",
                    tint: .teal,
                    kind: .action,
                    keywords: "backup dump export sql",
                    action: {
                        appState.databaseBackupTarget = DatabaseBackupTarget(connectionID: connID, database: db, schema: sch)
                    }
                ))
                list.append(QuickSwitchEntry(
                    id: "act::transfer",
                    title: "跨连接表数据传输…",
                    subtitle: "从 \(profile.name) / \(db) 迁移表数据到目标库",
                    badge: "工具",
                    systemImage: "arrow.left.arrow.right.square",
                    tint: .cyan,
                    kind: .action,
                    keywords: "transfer migrate copy sync",
                    action: {
                        appState.dataTransferTarget = DataTransferTarget(
                            sourceConnectionID: connID,
                            sourceDatabase: db,
                            sourceSchema: sch,
                            sourceTableName: nil
                        )
                    }
                ))
                list.append(QuickSwitchEntry(
                    id: "act::doc_export",
                    title: "生成数据库文档 (Markdown / HTML)…",
                    subtitle: "导出 \(db) 的字段字典、外键表与 Mermaid ERD",
                    badge: "工具",
                    systemImage: "doc.richtext",
                    tint: .indigo,
                    kind: .action,
                    keywords: "doc documentation markdown html",
                    action: {
                        appState.databaseDocTarget = DatabaseDocTarget(connectionID: connID, database: db, schema: sch)
                    }
                ))
            }
        }
        if appState.activeProfile != nil {
            list.append(QuickSwitchEntry(
                id: "act::process_monitor",
                title: "活动进程与慢查询监控",
                subtitle: "查看当前连接会话、锁阻塞并支持中止慢查询",
                badge: "监控",
                systemImage: "waveform.path.ecg",
                tint: .orange,
                kind: .action,
                keywords: "process monitor slow query kill lock",
                priorityBoost: 10,
                action: {
                    onOpenProcessMonitor()
                }
            ))
        }
        list.append(QuickSwitchEntry(
            id: "act::new_conn",
            title: "新建数据库连接…",
            subtitle: "添加 MySQL / MariaDB / PostgreSQL / SQLite / Redis 连接",
            badge: "命令",
            systemImage: "plus.circle",
            tint: .green,
            kind: .action,
            keywords: "new connection add profile",
            action: {
                appState.beginCreateConnection()
            }
        ))
        list.append(QuickSwitchEntry(
            id: "act::shortcuts",
            title: "快捷键速查表 (⌥⌘/)",
            subtitle: "查看导航、标签页、SQL 编辑与数据网格的全部快捷键",
            badge: "命令",
            systemImage: "keyboard",
            tint: .secondary,
            kind: .action,
            keywords: "shortcuts keys hotkeys help cheat sheet",
            action: {
                appState.showShortcutCheatSheet = true
            }
        ))
        list.append(QuickSwitchEntry(
            id: "act::settings",
            title: "打开偏好设置…",
            subtitle: "外观、SQL 编辑器、代码片段、SSH 指纹与备份",
            badge: "命令",
            systemImage: "gearshape",
            tint: .secondary,
            kind: .action,
            keywords: "settings preferences ssh known_hosts snippets",
            action: {
                openSettings()
            }
        ))

        // 2. Open SQL Tabs
        for tab in appState.sqlTabs {
            let connName = appState.profile(for: tab.connectionID)?.name ?? "连接"
            let ctx = [connName, tab.database, tab.schema].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " / ")
            list.append(QuickSwitchEntry(
                id: "tab::\(tab.id.uuidString)",
                title: tab.title,
                subtitle: ctx.isEmpty ? "已打开的 SQL 标签页" : ctx,
                badge: tab.id == appState.activeTabID ? "当前标签" : "已打开 Tab",
                systemImage: "doc.text",
                tint: .accentColor,
                kind: .openTab(tab.id),
                keywords: "tab open",
                priorityBoost: 12
            ))
        }

        // 3. Saved Queries
        for sq in appState.savedQueries {
            let connName = appState.profile(for: sq.connectionID)?.name ?? "连接"
            let ctx = [connName, sq.database, sq.schema].compactMap { $0 }.joined(separator: " / ")
            list.append(QuickSwitchEntry(
                id: "sq::\(sq.id.uuidString)",
                title: sq.name,
                subtitle: ctx,
                badge: "已保存查询",
                systemImage: "bookmark.fill",
                tint: .indigo,
                kind: .savedQuery(sq),
                keywords: "saved query bookmark",
                priorityBoost: 8
            ))
        }

        // 4. Connections
        for profile in appState.profiles {
            let env = profile.environment != .none ? " [\(profile.environment.displayName)]" : ""
            list.append(QuickSwitchEntry(
                id: "conn::\(profile.id)",
                title: profile.name,
                subtitle: "\(profile.engine.displayName) · \(profile.displayAddress)\(env)",
                badge: appState.connectedIDs.contains(profile.id) ? "已连接" : "连接",
                systemImage: profile.engine.systemImage,
                tint: profile.engine.accentColor,
                kind: .connection(profile),
                keywords: "\(profile.engine.rawValue) \(profile.host)",
                priorityBoost: appState.connectedIDs.contains(profile.id) ? 6 : 0
            ))
        }

        // 5. Loaded Databases
        for profile in appState.profiles {
            let dbs = appState.databasesByConnection[profile.id] ?? []
            for db in dbs {
                list.append(QuickSwitchEntry(
                    id: "db::\(profile.id)::\(db.name)",
                    title: db.name,
                    subtitle: "\(profile.name) · \(profile.engine.displayName)",
                    badge: "数据库",
                    systemImage: "cylinder.split.1x2",
                    tint: profile.engine.isSQL ? .orange : .green,
                    kind: .database(connectionID: profile.id, database: db.name)
                ))
            }
        }

        // 6. Loaded Tables & Views (boost pinned favorites)
        for (scopeKey, objs) in appState.objectsByDatabase {
            let parts = scopeKey.components(separatedBy: "::")
            guard parts.count >= 2 else { continue }
            let connID = parts[0]
            let dbName = parts[1]
            let schemaName: String? = parts.count >= 3 && !parts[2].isEmpty ? parts[2] : nil
            let connName = appState.profile(for: connID)?.name ?? ""
            let ctxPrefix = [connName, dbName, schemaName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " / ")
            let pinnedSet = Set(appState.pinnedTables(for: connID, database: dbName, schema: schemaName).map(\.tableName))

            for obj in objs where obj.kind == .table || obj.kind == .view {
                let isPinned = pinnedSet.contains(obj.name)
                let commentPart = (obj.comment?.isEmpty == false) ? " — \(obj.comment!)" : ""
                list.append(QuickSwitchEntry(
                    id: "obj::\(scopeKey)::\(obj.kind.rawValue)::\(obj.name)",
                    title: obj.name,
                    subtitle: "\(ctxPrefix)\(commentPart)",
                    badge: isPinned ? "收藏表" : (obj.kind == .table ? "表" : "视图"),
                    systemImage: isPinned ? "star.fill" : obj.kind.systemImage,
                    tint: isPinned ? .yellow : obj.kind.tintColor,
                    kind: .table(
                        connectionID: connID,
                        database: dbName,
                        schema: schemaName,
                        name: obj.name,
                        isView: obj.kind == .view
                    ),
                    priorityBoost: isPinned ? 14 : 0
                ))
            }
        }

        return list
    }

    private static func fuzzySubsequenceScore(pattern: String, target: String) -> Int? {
        guard !pattern.isEmpty else { return 0 }
        var pIdx = pattern.startIndex
        var tIdx = target.startIndex
        var consecutive = 0
        var score = 0
        while pIdx < pattern.endIndex && tIdx < target.endIndex {
            if pattern[pIdx] == target[tIdx] {
                consecutive += 1
                score += 4 + consecutive * 2
                if tIdx == target.startIndex { score += 8 }
                pIdx = pattern.index(after: pIdx)
            } else {
                consecutive = 0
            }
            tIdx = target.index(after: tIdx)
        }
        return pIdx == pattern.endIndex ? score : nil
    }

    private var filteredEntries: [QuickSwitchEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else {
            return Array(
                allEntries
                    .sorted { lhs, rhs in
                        if lhs.priorityBoost != rhs.priorityBoost { return lhs.priorityBoost > rhs.priorityBoost }
                        return false
                    }
                    .prefix(35)
            )
        }
        let tokens = q.split(separator: " ").map(String.init)
        let scored: [(entry: QuickSwitchEntry, score: Int)] = allEntries.compactMap { entry in
            let titleLower = entry.title.lowercased()
            let subLower = entry.subtitle.lowercased()
            let badgeLower = entry.badge.lowercased()
            let kwLower = entry.keywords.lowercased()
            let haystack = "\(titleLower) \(subLower) \(badgeLower) \(kwLower)"

            var score = entry.priorityBoost
            for tok in tokens {
                if titleLower == tok {
                    score += 120
                } else if titleLower.hasPrefix(tok) {
                    score += 75
                } else if titleLower.contains(tok) {
                    score += 45
                } else if subLower.contains(tok) || badgeLower.contains(tok) || kwLower.contains(tok) {
                    score += 20
                } else if let fuzzyTitle = Self.fuzzySubsequenceScore(pattern: tok, target: titleLower) {
                    score += min(38, fuzzyTitle)
                } else if let fuzzyAny = Self.fuzzySubsequenceScore(pattern: tok, target: haystack) {
                    score += min(18, fuzzyAny / 2)
                } else {
                    return nil
                }
            }
            return (entry, score)
        }
        return Array(
            scored
                .sorted { lhs, rhs in
                    if lhs.score != rhs.score { return lhs.score > rhs.score }
                    return lhs.entry.title.localizedCaseInsensitiveCompare(rhs.entry.title) == .orderedAscending
                }
                .prefix(40)
                .map(\.entry)
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("搜索表、视图、Tab、连接、ERD / 备份 / 传输命令…（支持模糊匹配）", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .focused($isSearchFocused)
                    .onSubmit {
                        activateSelected()
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                Text("ESC")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)

            Divider()

            let results = filteredEntries
            if results.isEmpty {
                ContentUnavailableView(
                    "无匹配项",
                    systemImage: "magnifyingglass",
                    description: Text("请尝试其他关键词，或先展开连接加载对应数据库的表列表。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(results.enumerated()), id: \.element.id) { idx, entry in
                                let isSelected = idx == selectedIndex
                                Button {
                                    activate(entry)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: entry.systemImage)
                                            .font(.system(size: 13))
                                            .foregroundStyle(isSelected ? .white : entry.tint)
                                            .frame(width: 22, height: 22)
                                            .background(
                                                (isSelected ? Color.white.opacity(0.22) : entry.tint.opacity(0.14)),
                                                in: RoundedRectangle(cornerRadius: 6)
                                            )

                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(entry.title)
                                                .font(.system(size: 13, weight: .medium))
                                                .foregroundStyle(isSelected ? .white : .primary)
                                                .lineLimit(1)
                                            Text(entry.subtitle)
                                                .font(.system(size: 11))
                                                .foregroundStyle(isSelected ? Color.white.opacity(0.8) : .secondary)
                                                .lineLimit(1)
                                        }

                                        Spacer()

                                        Text(entry.badge)
                                            .font(.system(size: 10.5, weight: .medium))
                                            .foregroundStyle(isSelected ? .white : .secondary)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(
                                                (isSelected ? Color.white.opacity(0.2) : Color.secondary.opacity(0.12)),
                                                in: Capsule()
                                            )
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(
                                        isSelected ? Color.accentColor : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 8)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(entry.id)
                            }
                        }
                        .padding(8)
                    }
                    .onChange(of: selectedIndex) { _, newIdx in
                        if newIdx >= 0 && newIdx < results.count {
                            proxy.scrollTo(results[newIdx].id, anchor: .center)
                        }
                    }
                }
            }

            Divider()

            HStack(spacing: 14) {
                Text("↑↓ 选择")
                Text("↩ 打开")
                Text("Esc 关闭")
                Spacer()
                Text("共 \(filteredEntries.count) 项")
                    .monospacedDigit()
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(.bar)
        }
        .frame(width: 580, height: 420)
        .background(.regularMaterial)
        .onAppear {
            isSearchFocused = true
            selectedIndex = 0
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onKeyPress(.downArrow) {
            let count = filteredEntries.count
            if count > 0 {
                selectedIndex = (selectedIndex + 1) % count
            }
            return .handled
        }
        .onKeyPress(.upArrow) {
            let count = filteredEntries.count
            if count > 0 {
                selectedIndex = (selectedIndex - 1 + count) % count
            }
            return .handled
        }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
    }

    private func activateSelected() {
        let results = filteredEntries
        guard selectedIndex >= 0, selectedIndex < results.count else { return }
        activate(results[selectedIndex])
    }

    private func activate(_ entry: QuickSwitchEntry) {
        dismiss()
        if let action = entry.action {
            action()
            return
        }
        switch entry.kind {
        case .action:
            break
        case .openTab(let tabID):
            appState.activeTabID = tabID
            appState.activeDesignerID = nil
            appState.showingObjectBrowser = false
        case .connection(let profile):
            Task { await appState.selectAndConnect(profile: profile) }
        case .database(let connID, let db):
            if appState.engine(for: connID).isSQL {
                Task {
                    await appState.expandAndLoadDatabase(connectionID: connID, database: db)
                    await appState.showObjectBrowser(
                        connectionID: connID,
                        database: db,
                        schema: appState.isPostgreSQL(connectionID: connID) ? (appState.selectedSchema ?? "public") : nil,
                        filter: .all
                    )
                }
            } else {
                Task { await appState.openRedisDatabase(connectionID: connID, database: db) }
            }
        case .table(let connID, let db, let schema, let name, _):
            Task {
                await appState.selectTable(connectionID: connID, database: db, schema: schema, tableName: name)
            }
        case .savedQuery(let sq):
            appState.openSavedQuery(sq)
        }
    }
}
