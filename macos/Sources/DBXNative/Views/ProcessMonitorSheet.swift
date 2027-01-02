import SwiftUI

struct ProcessEntry: Identifiable {
    let id: String
    let user: String
    let host: String
    let database: String
    let command: String
    let timeSeconds: Int
    let state: String
    let info: String
}

struct ProcessMonitorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState
    let connection: ConnectionProfile

    @State private var entries: [ProcessEntry] = []
    @State private var selectedEntryID: ProcessEntry.ID? = nil
    @State private var searchText: String = ""
    @State private var onlyActive: Bool = false
    @State private var autoRefresh: Bool = false
    @State private var isLoading: Bool = false
    @State private var errorText: String? = nil
    @State private var statusText: String = "就绪"
    @State private var refreshTimer: Task<Void, Never>? = nil
    @State private var pendingKillEntry: ProcessEntry? = nil
    @State private var sortOrder: [KeyPathComparator<ProcessEntry>] = [
        KeyPathComparator(\.timeSeconds, order: .reverse)
    ]

    private func isIdleSession(_ item: ProcessEntry) -> Bool {
        let cmdLower = item.command.lowercased()
        let stateLower = item.state.lowercased()
        return cmdLower == "sleep"
            || cmdLower == "idle"
            || stateLower == "idle"
            || stateLower.hasPrefix("idle ")
    }

    private var filteredEntries: [ProcessEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matched = entries.filter { item in
            if onlyActive && isIdleSession(item) {
                return false
            }
            guard !q.isEmpty else { return true }
            return item.id.lowercased().contains(q)
                || item.user.lowercased().contains(q)
                || item.database.lowercased().contains(q)
                || item.host.lowercased().contains(q)
                || item.state.lowercased().contains(q)
                || item.info.lowercased().contains(q)
        }
        return matched.sorted(using: sortOrder)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "waveform.path.ecg")
                    .font(.title3)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("活动进程与慢查询监控 — \(connection.name)")
                        .font(.headline)
                    Text("\(connection.engine.displayName) · \(connection.host):\(connection.port) · \(statusText)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()

                Toggle("仅看活跃", isOn: $onlyActive)
                    .toggleStyle(.checkbox)
                    .font(.callout)

                Toggle("自动刷新 (3s)", isOn: $autoRefresh)
                    .toggleStyle(.checkbox)
                    .font(.callout)

                Button {
                    Task { await reloadProcesses() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isLoading)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)

            Divider()

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("搜索进程 ID、用户、库名、状态或 SQL…", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 9)
                .frame(maxWidth: 360, minHeight: 26, maxHeight: 26)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))

                Spacer()

                if connection.isReadOnly {
                    Label("只读连接已禁用 KILL 操作", systemImage: "lock.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                Text("显示 \(filteredEntries.count) / \(entries.count) 个会话")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            Divider()

            if let errorText {
                ContentUnavailableView(
                    "获取进程列表失败",
                    systemImage: "exclamationmark.triangle",
                    description: Text(errorText)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredEntries.isEmpty {
                ContentUnavailableView(
                    isLoading ? "正在加载进程列表…" : "暂无匹配的会话",
                    systemImage: "waveform.path.ecg",
                    description: Text(onlyActive ? "当前没有正在执行的活跃查询。" : "点击刷新重新获取。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(filteredEntries, selection: $selectedEntryID, sortOrder: $sortOrder) {
                    TableColumn("ID", value: \.id) { item in
                        Text(item.id)
                            .font(.callout.monospacedDigit())
                    }
                    .width(min: 52, ideal: 68)

                    TableColumn("用户", value: \.user) { item in
                        Text(item.user)
                            .font(.callout)
                            .lineLimit(1)
                            .help(item.user)
                    }
                    .width(min: 70, ideal: 95)

                    TableColumn("库", value: \.database) { item in
                        Text(item.database)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help(item.database)
                    }
                    .width(min: 64, ideal: 95)

                    TableColumn(connection.engine == .redis ? "空闲" : "耗时", value: \.timeSeconds) { item in
                        let isSystem = item.user.lowercased() == "system user" || item.command.lowercased().contains("binlog")
                        let isSlow = connection.engine != .redis && !isSystem && item.timeSeconds >= 5 && !isIdleSession(item)
                        Text("\(item.timeSeconds)s")
                            .font(.callout.monospacedDigit().weight(isSlow ? .semibold : .regular))
                            .foregroundStyle(isSlow ? (item.timeSeconds >= 30 ? Color.red : Color.orange) : Color.secondary)
                    }
                    .width(min: 58, ideal: 76)

                    TableColumn("状态") { item in
                        let statusVal = item.state.isEmpty ? item.command : item.state
                        Text(statusVal)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help(statusVal)
                    }
                    .width(min: 110, ideal: 210)

                    TableColumn("SQL / 命令") { item in
                        Text(item.info)
                            .font(.system(size: 11.5, design: .monospaced))
                            .lineLimit(2)
                            .help(item.info)
                    }
                    .width(min: 140, ideal: 220)

                    TableColumn("操作") { item in
                        if connection.engine.isSQL || connection.engine == .redis {
                            HStack(spacing: 4) {
                                if connection.engine.isSQL {
                                    Button("取消") {
                                        Task { await cancelQuery(item) }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .disabled(connection.isReadOnly || isLoading)
                                    .help(connection.engine == .postgresql ? "温和取消当前查询 (pg_cancel_backend)" : "温和取消当前查询 (KILL QUERY)")
                                }
                                Button("KILL", role: .destructive) {
                                    pendingKillEntry = item
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .disabled(connection.isReadOnly || isLoading)
                            }
                        } else {
                            Text("—")
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .width(min: 96, ideal: 112)
                }
                .tableStyle(.inset(alternatesRowBackgrounds: true))

                if let selID = selectedEntryID,
                   let selected = filteredEntries.first(where: { $0.id == selID }) {
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text("会话 #\(selected.id) · \(selected.user)\(selected.host.isEmpty ? "" : "@\(selected.host)")")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            if connection.engine.isSQL && !selected.info.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Button {
                                    appState.openSQLInNewTab(
                                        title: "慢查询 #\(selected.id)",
                                        sql: selected.info,
                                        connectionID: connection.id,
                                        database: selected.database.isEmpty ? nil : selected.database,
                                        schema: nil
                                    )
                                    dismiss()
                                } label: {
                                    Label("发送到查询 Tab", systemImage: "square.and.pencil")
                                        .font(.caption)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)

                                Button {
                                    let prefix = connection.engine == .postgresql ? "EXPLAIN (FORMAT JSON)\n" : "EXPLAIN\n"
                                    appState.openSQLInNewTab(
                                        title: "EXPLAIN #\(selected.id)",
                                        sql: prefix + selected.info,
                                        connectionID: connection.id,
                                        database: selected.database.isEmpty ? nil : selected.database,
                                        schema: nil
                                    )
                                    dismiss()
                                } label: {
                                    Label("一键 EXPLAIN", systemImage: "bolt.magnifyingglass")
                                        .font(.caption)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                            Button {
                                let detail = "ID: \(selected.id)\nState: \(selected.state.isEmpty ? selected.command : selected.state)\nSQL: \(selected.info)"
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(detail, forType: .string)
                                statusText = "已复制会话 #\(selected.id) 详情"
                            } label: {
                                Label("复制详情", systemImage: "doc.on.doc")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        Text("状态：\(selected.state.isEmpty ? selected.command : selected.state)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        if !selected.info.isEmpty {
                            Text(selected.info)
                                .font(.system(size: 11.5, design: .monospaced))
                                .textSelection(.enabled)
                                .lineLimit(4)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))
                }
            }

            Divider()

            HStack {
                if isLoading {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                Button("关闭") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .frame(minWidth: 820, idealWidth: 920, minHeight: 480, idealHeight: 560)
        .task {
            await reloadProcesses()
        }
        .onChange(of: autoRefresh) { _, enabled in
            refreshTimer?.cancel()
            if enabled {
                refreshTimer = Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(3))
                        guard !Task.isCancelled else { break }
                        await reloadProcesses()
                    }
                }
            }
        }
        .onDisappear {
            refreshTimer?.cancel()
        }
        .alert(
            "确认中止会话？",
            isPresented: Binding(
                get: { pendingKillEntry != nil },
                set: { if !$0 { pendingKillEntry = nil } }
            ),
            presenting: pendingKillEntry
        ) { item in
            Button("确认 KILL", role: .destructive) {
                let target = item
                pendingKillEntry = nil
                Task { await killProcess(target) }
            }
            Button("取消", role: .cancel) {
                pendingKillEntry = nil
            }
        } message: { item in
            Text("即将终止会话 #\(item.id)（用户：\(item.user)，库：\(item.database.isEmpty ? "—" : item.database)）。此操作可能中断正在执行的事务。")
        }
    }

    private var targetPostgreSQLDatabase: String? {
        if appState.selectedProfileID == connection.id,
           let db = appState.selectedDatabase,
           !db.isEmpty {
            return db
        }
        return connection.database.isEmpty ? nil : connection.database
    }

    private func reloadProcesses() async {
        isLoading = true
        errorText = nil
        defer { isLoading = false }

        if !appState.connectedIDs.contains(connection.id) {
            await appState.selectAndConnect(profile: connection)
        }

        do {
            switch connection.engine {
            case .mysql, .mariadb:
                let res = try await appState.backend.executeSQL(
                    connectionId: connection.id,
                    sql: "SHOW FULL PROCESSLIST",
                    database: nil,
                    schema: nil
                )
                let colMap = Dictionary(res.columns.enumerated().map { ($0.element.lowercased(), $0.offset) }, uniquingKeysWith: { first, _ in first })
                entries = res.rows.map { row in
                    func val(_ key: String) -> String {
                        guard let idx = colMap[key], idx < row.count else { return "" }
                        return row[idx] ?? ""
                    }
                    return ProcessEntry(
                        id: val("id"),
                        user: val("user"),
                        host: val("host"),
                        database: val("db"),
                        command: val("command"),
                        timeSeconds: Int(val("time")) ?? 0,
                        state: val("state"),
                        info: val("info")
                    )
                }
            case .postgresql:
                let sql = """
                SELECT pid::text, COALESCE(usename,''), COALESCE(client_addr::text,'local'),
                       COALESCE(datname,''), COALESCE(state,''),
                       COALESCE(EXTRACT(EPOCH FROM (now() - query_start))::bigint, 0)::text,
                       COALESCE(wait_event_type,''), COALESCE(query,''),
                       COALESCE(array_to_string(pg_blocking_pids(pid), ','), '')
                FROM pg_stat_activity
                ORDER BY query_start ASC NULLS LAST;
                """
                let res = try await appState.backend.executeSQL(
                    connectionId: connection.id,
                    sql: sql,
                    database: targetPostgreSQLDatabase,
                    schema: nil
                )
                entries = res.rows.map { row in
                    func at(_ i: Int) -> String { i < row.count ? (row[i] ?? "") : "" }
                    let blocking = at(8)
                    let baseState = at(6).isEmpty ? at(4) : "\(at(4)) (\(at(6)))"
                    let fullState = blocking.isEmpty ? baseState : "\(baseState) [被阻塞: PID \(blocking)]"
                    return ProcessEntry(
                        id: at(0),
                        user: at(1),
                        host: at(2),
                        database: at(3),
                        command: at(4),
                        timeSeconds: max(0, Int(at(5)) ?? 0),
                        state: fullState,
                        info: at(7)
                    )
                }
            case .redis:
                let raw = try await appState.backend.executeRedisCommand(
                    connectionId: connection.id,
                    dbIndex: 0,
                    command: "CLIENT LIST"
                )
                entries = raw
                    .components(separatedBy: .newlines)
                    .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                    .enumerated()
                    .map { idx, line in
                        var kv: [String: String] = [:]
                        for part in line.split(separator: " ") {
                            let pair = part.split(separator: "=", maxSplits: 1)
                            if pair.count == 2 {
                                kv[String(pair[0])] = String(pair[1])
                            }
                        }
                        return ProcessEntry(
                            id: kv["id"] ?? "client-\(idx)",
                            user: kv["user"] ?? "default",
                            host: kv["addr"] ?? "",
                            database: "db\(kv["db"] ?? "0")",
                            command: kv["cmd"] ?? "",
                            timeSeconds: Int(kv["idle"] ?? "0") ?? 0,
                            state: kv["flags"] ?? "",
                            info: "cmd=\(kv["cmd"] ?? "") age=\(kv["age"] ?? "0")s idle=\(kv["idle"] ?? "0")s"
                        )
                    }
            case .sqlite:
                entries = []
                statusText = "SQLite 为本地嵌入式数据库，无远程进程列表"
                return
            }
            statusText = "已刷新 · 共 \(entries.count) 个连接"
        } catch {
            errorText = appState.formatError(error)
            statusText = "获取失败"
        }
    }

    private func cancelQuery(_ item: ProcessEntry) async {
        guard !connection.isReadOnly, let pid = Int64(item.id) else { return }
        do {
            switch connection.engine {
            case .mysql, .mariadb:
                _ = try await appState.backend.executeSQL(
                    connectionId: connection.id,
                    sql: "KILL QUERY \(pid)",
                    database: nil,
                    schema: nil
                )
            case .postgresql:
                _ = try await appState.backend.executeSQL(
                    connectionId: connection.id,
                    sql: "SELECT pg_cancel_backend(\(pid))",
                    database: targetPostgreSQLDatabase,
                    schema: nil
                )
            default:
                return
            }
            statusText = "已发送温和取消信号至会话 #\(pid)"
            await reloadProcesses()
        } catch {
            errorText = "取消查询失败：\(appState.formatError(error))"
        }
    }

    private func killProcess(_ item: ProcessEntry) async {
        guard !connection.isReadOnly, let pid = Int64(item.id) else { return }
        do {
            switch connection.engine {
            case .mysql, .mariadb:
                _ = try await appState.backend.executeSQL(
                    connectionId: connection.id,
                    sql: "KILL \(pid)",
                    database: nil,
                    schema: nil
                )
            case .postgresql:
                _ = try await appState.backend.executeSQL(
                    connectionId: connection.id,
                    sql: "SELECT pg_terminate_backend(\(pid))",
                    database: targetPostgreSQLDatabase,
                    schema: nil
                )
            case .redis:
                _ = try await appState.backend.executeRedisCommand(
                    connectionId: connection.id,
                    dbIndex: 0,
                    command: "CLIENT KILL ID \(pid)"
                )
            case .sqlite:
                return
            }
            statusText = "已中止会话 #\(pid)"
            await reloadProcesses()
        } catch {
            errorText = "中止会话失败：\(appState.formatError(error))"
        }
    }
}
