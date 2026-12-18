import SwiftUI

struct QuickSwitchEntry: Identifiable {
    enum Kind {
        case action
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
    let action: (() -> Void)?
}

struct QuickSwitcherSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState
    var onOpenProcessMonitor: () -> Void

    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @FocusState private var isSearchFocused: Bool

    private var allEntries: [QuickSwitchEntry] {
        var list: [QuickSwitchEntry] = []

        // 1. Quick Actions
        if let connID = appState.selectedProfileID, appState.engine(for: connID).isSQL {
            list.append(QuickSwitchEntry(
                id: "act::new_query",
                title: "新建 SQL 查询",
                subtitle: "在当前连接与数据库上下文中新建查询标签页",
                badge: "操作",
                systemImage: "terminal",
                tint: .accentColor,
                kind: .action,
                action: {
                    appState.openNewQuery(
                        connectionID: connID,
                        database: appState.selectedDatabase ?? "",
                        schema: appState.selectedSchema
                    )
                }
            ))
        }
        if appState.activeProfile != nil {
            list.append(QuickSwitchEntry(
                id: "act::process_monitor",
                title: "活动进程与慢查询监控",
                subtitle: "查看当前连接会话列表并支持中止慢查询",
                badge: "监控",
                systemImage: "waveform.path.ecg",
                tint: .orange,
                kind: .action,
                action: {
                    onOpenProcessMonitor()
                }
            ))
        }
        list.append(QuickSwitchEntry(
            id: "act::new_conn",
            title: "新建数据库连接…",
            subtitle: "添加 MySQL / MariaDB / PostgreSQL / Redis 连接",
            badge: "操作",
            systemImage: "plus.circle",
            tint: .green,
            kind: .action,
            action: {
                appState.beginCreateConnection()
            }
        ))

        // 2. Saved Queries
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
                action: nil
            ))
        }

        // 3. Connections
        for profile in appState.profiles {
            let env = profile.environment != .none ? " [\(profile.environment.displayName)]" : ""
            list.append(QuickSwitchEntry(
                id: "conn::\(profile.id)",
                title: profile.name,
                subtitle: "\(profile.engine.displayName) · \(profile.host):\(profile.port)\(env)",
                badge: "连接",
                systemImage: profile.engine.systemImage,
                tint: profile.engine.accentColor,
                kind: .connection(profile),
                action: nil
            ))
        }

        // 4. Loaded Databases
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
                    kind: .database(connectionID: profile.id, database: db.name),
                    action: nil
                ))
            }
        }

        // 5. Loaded Tables & Views
        for (scopeKey, objs) in appState.objectsByDatabase {
            let parts = scopeKey.components(separatedBy: "::")
            guard parts.count >= 2 else { continue }
            let connID = parts[0]
            let dbName = parts[1]
            let schemaName: String? = parts.count >= 3 ? parts[2] : nil
            let connName = appState.profile(for: connID)?.name ?? ""
            let ctxPrefix = [connName, dbName, schemaName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " / ")

            for obj in objs where obj.kind == .table || obj.kind == .view {
                let commentPart = (obj.comment?.isEmpty == false) ? " — \(obj.comment!)" : ""
                list.append(QuickSwitchEntry(
                    id: "obj::\(scopeKey)::\(obj.kind.rawValue)::\(obj.name)",
                    title: obj.name,
                    subtitle: "\(ctxPrefix)\(commentPart)",
                    badge: obj.kind == .table ? "表" : "视图",
                    systemImage: obj.kind.systemImage,
                    tint: obj.kind.tintColor,
                    kind: .table(
                        connectionID: connID,
                        database: dbName,
                        schema: schemaName,
                        name: obj.name,
                        isView: obj.kind == .view
                    ),
                    action: nil
                ))
            }
        }

        return list
    }

    private var filteredEntries: [QuickSwitchEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else {
            return Array(allEntries.prefix(30))
        }
        let tokens = q.split(separator: " ").map(String.init)
        let scored: [(entry: QuickSwitchEntry, score: Int)] = allEntries.compactMap { entry in
            let titleLower = entry.title.lowercased()
            let subLower = entry.subtitle.lowercased()
            let badgeLower = entry.badge.lowercased()
            for tok in tokens {
                if !titleLower.contains(tok) && !subLower.contains(tok) && !badgeLower.contains(tok) {
                    return nil
                }
            }
            var score = 0
            if titleLower == q { score += 100 }
            else if titleLower.hasPrefix(q) { score += 60 }
            else if titleLower.contains(q) { score += 30 }
            else { score += 10 }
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
                TextField("搜索表、视图、数据库、连接、已保存查询或操作…", text: $query)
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
