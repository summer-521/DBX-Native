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
    @State private var searchText: String = ""
    @State private var onlyActive: Bool = false
    @State private var autoRefresh: Bool = false
    @State private var isLoading: Bool = false
    @State private var errorText: String? = nil
    @State private var statusText: String = "就绪"
    @State private var refreshTimer: Task<Void, Never>? = nil

    private var filteredEntries: [ProcessEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return entries.filter { item in
            if onlyActive {
                let cmdLower = item.command.lowercased()
                let stateLower = item.state.lowercased()
                if cmdLower == "sleep" || stateLower == "idle" {
                    return false
                }
            }
            guard !q.isEmpty else { return true }
            return item.id.lowercased().contains(q)
                || item.user.lowercased().contains(q)
                || item.database.lowercased().contains(q)
                || item.host.lowercased().contains(q)
                || item.state.lowercased().contains(q)
                || item.info.lowercased().contains(q)
        }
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
                Table(filteredEntries) {
                    TableColumn("ID") { item in
                        Text(item.id)
                            .font(.callout.monospacedDigit())
                    }
                    .width(min: 58, ideal: 72, max: 96)

                    TableColumn("用户") { item in
                        Text(item.user)
                            .font(.callout)
                            .lineLimit(1)
                    }
                    .width(min: 70, ideal: 95, max: 140)

                    TableColumn("库") { item in
                        Text(item.database)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .width(min: 70, ideal: 100, max: 150)

                    TableColumn("耗时") { item in
                        let isSlow = item.timeSeconds >= 5 && item.command.lowercased() != "sleep" && item.state.lowercased() != "idle"
                        Text("\(item.timeSeconds)s")
                            .font(.callout.monospacedDigit().weight(isSlow ? .semibold : .regular))
                            .foregroundStyle(isSlow ? (item.timeSeconds >= 30 ? Color.red : Color.orange) : Color.secondary)
                    }
                    .width(min: 52, ideal: 64, max: 80)

                    TableColumn("状态") { item in
                        Text(item.state.isEmpty ? item.command : item.state)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .width(min: 80, ideal: 110, max: 150)

                    TableColumn("SQL / 命令") { item in
                        Text(item.info)
                            .font(.system(size: 11.5, design: .monospaced))
                            .lineLimit(2)
                            .help(item.info)
                    }
                    .width(min: 200, ideal: 340)

                    TableColumn("操作") { item in
                        if connection.engine.isSQL {
                            Button("KILL", role: .destructive) {
                                Task { await killProcess(item) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .disabled(connection.isReadOnly || isLoading)
                        } else {
                            Text("—")
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .width(min: 54, ideal: 60, max: 72)
                }
                .tableStyle(.inset(alternatesRowBackgrounds: true))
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
                let colMap = Dictionary(uniqueKeysWithValues: res.columns.enumerated().map { ($0.element.lowercased(), $0.offset) })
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
                       COALESCE(wait_event_type,''), COALESCE(query,'')
                FROM pg_stat_activity
                ORDER BY query_start ASC NULLS LAST;
                """
                let res = try await appState.backend.executeSQL(
                    connectionId: connection.id,
                    sql: sql,
                    database: appState.selectedDatabase ?? connection.database,
                    schema: nil
                )
                entries = res.rows.map { row in
                    func at(_ i: Int) -> String { i < row.count ? (row[i] ?? "") : "" }
                    return ProcessEntry(
                        id: at(0),
                        user: at(1),
                        host: at(2),
                        database: at(3),
                        command: at(4),
                        timeSeconds: max(0, Int(at(5)) ?? 0),
                        state: at(6).isEmpty ? at(4) : "\(at(4)) (\(at(6)))",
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
                    .map { line in
                        var kv: [String: String] = [:]
                        for part in line.split(separator: " ") {
                            let pair = part.split(separator: "=", maxSplits: 1)
                            if pair.count == 2 {
                                kv[String(pair[0])] = String(pair[1])
                            }
                        }
                        return ProcessEntry(
                            id: kv["id"] ?? "-",
                            user: kv["user"] ?? "default",
                            host: kv["addr"] ?? "",
                            database: "db\(kv["db"] ?? "0")",
                            command: kv["cmd"] ?? "",
                            timeSeconds: Int(kv["idle"] ?? "0") ?? 0,
                            state: kv["flags"] ?? "",
                            info: "cmd=\(kv["cmd"] ?? "") age=\(kv["age"] ?? "0")s idle=\(kv["idle"] ?? "0")s"
                        )
                    }
            }
            statusText = "已刷新 · 共 \(entries.count) 个连接"
        } catch {
            errorText = error.localizedDescription
            statusText = "获取失败"
        }
    }

    private func killProcess(_ item: ProcessEntry) async {
        guard !connection.isReadOnly, let pid = Int64(item.id) else { return }
        do {
            let killSQL: String
            switch connection.engine {
            case .mysql, .mariadb:
                killSQL = "KILL \(pid)"
            case .postgresql:
                killSQL = "SELECT pg_terminate_backend(\(pid))"
            case .redis:
                return
            }
            _ = try await appState.backend.executeSQL(
                connectionId: connection.id,
                sql: killSQL,
                database: nil,
                schema: nil
            )
            statusText = "已中止会话 #\(pid)"
            await reloadProcesses()
        } catch {
            errorText = "中止会话失败：\(error.localizedDescription)"
        }
    }
}
