import AppKit
import SwiftUI

private enum InspectorTab: String, CaseIterable, Identifiable {
    case rowDetail = "行详情"
    case structure = "结构"
    case ddl = "DDL"
    case history = "历史"

    var id: String { rawValue }
}

private enum RedisInspectorTab: String, CaseIterable, Identifiable {
    case overview = "概览"
    case commandHistory = "命令历史"

    var id: String { rawValue }
}

/// 右侧检查器（行详情 / 表结构 / DDL / 查询历史；独立 View 结构体隔离重绘）
struct InspectorPanelView: View {
    @Bindable var appState: AppState
    let resultDisplayBridge: ResultDisplayBridge
    @State private var inspectorTab: InspectorTab = .rowDetail
    @State private var redisInspectorTab: RedisInspectorTab = .overview
    @State private var redisHistorySearch: String = ""
    @State private var redisHistoryCurrentConnOnly: Bool = true
    @State private var redisInfoLoadingConnID: String? = nil
    @State private var expandedJSONKeys: Set<String> = []
    @State private var expandedHexKeys: Set<String> = []
    @State private var historySearch: String = ""
    @State private var historyStatusFilter: Int = 0 // 0=全部, 1=成功, 2=失败
    @State private var historyCurrentConnectionOnly: Bool = false
    @State private var fieldSearchText: String = ""
    @State private var isEditingInspectorRow: Bool = false

    // 对象浏览器选中对象（表/视图/存储过程/函数/触发器/序列）时的右侧预览状态
    @State private var previewLoadedKey: String = ""
    @State private var previewColumns: [ColumnMetadata] = []
    @State private var previewIndexes: [IndexMetadata] = []
    @State private var previewForeignKeys: [ForeignKeyMetadata] = []
    @State private var previewDDL: String = ""
    @State private var isLoadingPreview: Bool = false
    @State private var previewError: String? = nil

    private struct InspectedObjectTarget: Equatable {
        let connectionID: String
        let database: String
        let schema: String?
        let name: String
        let kind: DatabaseObjectKind

        var cacheKey: String {
            "\(connectionID)::\(database)::\(schema ?? "")::\(kind.rawValue)::\(name)"
        }
    }

    private var inspectedObjectTarget: InspectedObjectTarget? {
        guard appState.activeProfile?.engine.isSQL == true,
              let connID = appState.selectedProfileID,
              let db = appState.selectedDatabase, !db.isEmpty
        else { return nil }

        if appState.showingObjectBrowser || appState.activeTab == nil {
            if let objID = appState.selectedObjectID,
               let obj = appState.currentBrowserObjects.first(where: { $0.id == objID })
            {
                return InspectedObjectTarget(
                    connectionID: connID,
                    database: db,
                    schema: appState.selectedSchema,
                    name: obj.name,
                    kind: obj.kind
                )
            }
            if let table = appState.selectedTable, !table.isEmpty {
                let kind = appState.currentBrowserObjects.first(where: { $0.name == table })?.kind ?? .table
                return InspectedObjectTarget(
                    connectionID: connID,
                    database: db,
                    schema: appState.selectedSchema,
                    name: table,
                    kind: kind
                )
            }
        }
        return nil
    }

    private var previewTaskID: String {
        guard inspectorTab == .structure || inspectorTab == .ddl,
              let target = inspectedObjectTarget
        else { return "" }
        return target.cacheKey
    }

    var body: some View {
        if appState.activeProfile?.engine == .redis {
            redisInspectorView
        } else {
            inspectorView
        }
    }

    // MARK: - Redis 专属右侧检查器（概览 / 命令历史）

    private var redisInspectorView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Picker("", selection: $redisInspectorTab) {
                    ForEach(RedisInspectorTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34)
            .background(.bar)

            Divider()

            switch redisInspectorTab {
            case .overview:
                redisOverviewInspectorView
            case .commandHistory:
                redisCommandHistoryInspectorView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func parsedRedisInfoMap() -> [String: String] {
        var map: [String: String] = [:]
        for line in appState.redisServerInfoRaw.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
            let val = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if !key.isEmpty {
                map[key] = val
            }
        }
        return map
    }

    private func parsedRedisKeyspace(_ info: [String: String], connID: String?) -> [(dbName: String, keys: Int, expires: Int)] {
        var byIndex: [Int: (dbName: String, keys: Int, expires: Int)] = [:]
        for (rawK, v) in info {
            let k = rawK.lowercased()
            guard k.hasPrefix("db"), let dbNum = Int(k.dropFirst(2)) else { continue }
            var keysCount = 0
            var expiresCount = 0
            for part in v.split(separator: ",") {
                let kv = part.split(separator: "=", maxSplits: 1)
                guard kv.count == 2 else { continue }
                let field = kv[0].trimmingCharacters(in: .whitespaces)
                let valStr = kv[1].trimmingCharacters(in: .whitespaces)
                if field == "keys", let n = Int(valStr) { keysCount = n }
                if field == "expires", let n = Int(valStr) { expiresCount = n }
            }
            if keysCount > 0 {
                byIndex[dbNum] = ("db\(dbNum)", keysCount, expiresCount)
            }
        }
        // 同步合并侧边栏 listDatabases (INFO keyspace) 的非空库计数，防止部分代理/环境 INFO 省略 keyspace
        if let connID, let dbs = appState.databasesByConnection[connID] {
            for db in dbs {
                guard let count = db.sizeBytes, count > 0 else { continue }
                let lower = db.name.lowercased()
                guard lower.hasPrefix("db"), let dbNum = Int(lower.dropFirst(2)) else { continue }
                if byIndex[dbNum] == nil {
                    byIndex[dbNum] = (db.name, Int(count), 0)
                }
            }
        }
        return byIndex.keys.sorted().compactMap { byIndex[$0] }
    }

    private func formatRedisUptime(_ secondsStr: String?) -> String {
        guard let secondsStr, let total = Int(secondsStr) else { return "—" }
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let mins = (total % 3_600) / 60
        if days > 0 { return "\(days) 天 \(hours) 小时" }
        if hours > 0 { return "\(hours) 小时 \(mins) 分钟" }
        return "\(max(1, mins)) 分钟"
    }

    @ViewBuilder
    private var redisOverviewInspectorView: some View {
        let info = parsedRedisInfoMap()
        let connID = appState.selectedProfileID
        let keyspace = parsedRedisKeyspace(info, connID: connID)
        let isConnected = connID.map { appState.connectedIDs.contains($0) } ?? false
        let isLoadingInfo = (redisInfoLoadingConnID != nil && redisInfoLoadingConnID == connID)

        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(appState.activeProfile?.name ?? "Redis")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button {
                    Task {
                        redisInfoLoadingConnID = connID
                        await appState.loadRedisServerInfo()
                        redisInfoLoadingConnID = nil
                    }
                } label: {
                    if isLoadingInfo {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!isConnected || isLoadingInfo)
                .help("刷新 Redis 服务器概览 (INFO)")
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(.bar)

            Divider()

            if !isConnected {
                ContentUnavailableView(
                    "尚未连接 Redis",
                    systemImage: "bolt.horizontal.circle",
                    description: Text("连接 Redis 实例后，可在此查看实例运行概览与库分布。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if info.isEmpty && isLoadingInfo {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在读取 Redis 实例概览…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if info.isEmpty {
                ContentUnavailableView(
                    "暂无服务器概览",
                    systemImage: "gauge.with.dots.needle.67percent",
                    description: Text(appState.redisServerInfoRaw.isEmpty ? "点击右上角刷新按钮加载 Redis 实例信息。" : appState.redisServerInfoRaw)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let hits = Double(info["keyspace_hits"] ?? "") ?? 0
                let misses = Double(info["keyspace_misses"] ?? "") ?? 0
                let hitRateText: String = (hits + misses) > 0
                    ? String(format: "%.1f%%", (hits / (hits + misses)) * 100)
                    : "—"

                List {
                    Section("实例信息") {
                        LabeledContent("版本") {
                            Text(info["redis_version"] ?? "—")
                                .font(.caption.monospaced())
                        }
                        LabeledContent("模式 / 角色") {
                            Text("\(info["redis_mode"] ?? "standalone") · \(info["role"] ?? "master")")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        LabeledContent("运行时长") {
                            Text(formatRedisUptime(info["uptime_in_seconds"]))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Section("性能与内存") {
                        LabeledContent("已用内存") {
                            Text(info["used_memory_human"] ?? "—")
                                .font(.caption.monospaced().weight(.medium))
                        }
                        LabeledContent("峰值内存") {
                            Text(info["used_memory_peak_human"] ?? "—")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        LabeledContent("内存碎片率") {
                            Text(info["mem_fragmentation_ratio"] ?? "—")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        LabeledContent("连接客户端") {
                            Text(info["connected_clients"] ?? "—")
                                .font(.caption.monospaced())
                        }
                        LabeledContent("实时 QPS") {
                            Text(info["instantaneous_ops_per_sec"].map { "\($0) ops/s" } ?? "—")
                                .font(.caption.monospaced())
                        }
                        LabeledContent("缓存命中率") {
                            Text(hitRateText)
                                .font(.caption.monospaced())
                        }
                    }

                    Section("数据库分布（\(keyspace.count) 个非空库）") {
                        if keyspace.isEmpty {
                            Text("当前实例所有库均为空")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        } else {
                            ForEach(keyspace, id: \.dbName) { item in
                                let isCurrentDB = (appState.selectedDatabase == item.dbName)
                                Button {
                                    if let connID {
                                        Task { await appState.openRedisDatabase(connectionID: connID, database: item.dbName) }
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: isCurrentDB ? "cylinder.split.1x2.fill" : "cylinder.split.1x2")
                                            .font(.caption)
                                            .foregroundStyle(isCurrentDB ? Color.accentColor : .secondary)
                                        Text(item.dbName)
                                            .font(.caption.monospaced().weight(isCurrentDB ? .semibold : .regular))
                                        Spacer()
                                        Text("\(item.keys) 键")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        if item.expires > 0 {
                                            Text("(\(item.expires) 设TTL)")
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.orange)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
        .task(id: "\(connID ?? "")::\(isConnected)") {
            guard isConnected, let connID else { return }
            redisInfoLoadingConnID = connID
            await appState.loadRedisServerInfo()
            if redisInfoLoadingConnID == connID {
                redisInfoLoadingConnID = nil
            }
        }
    }

    @ViewBuilder
    private var redisCommandHistoryInspectorView: some View {
        let kw = redisHistorySearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = appState.redisCommandLogs.filter { entry in
            if redisHistoryCurrentConnOnly, let cid = appState.selectedProfileID, entry.connectionID != cid {
                return false
            }
            if !kw.isEmpty {
                return entry.command.lowercased().contains(kw)
                    || entry.outputPreview.lowercased().contains(kw)
            }
            return true
        }

        VStack(spacing: 0) {
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        TextField("搜索命令或返回内容…", text: $redisHistorySearch)
                            .textFieldStyle(.plain)
                            .font(.caption)
                        if !redisHistorySearch.isEmpty {
                            Button {
                                redisHistorySearch = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))

                    Button {
                        appState.redisCommandLogs.removeAll()
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(appState.redisCommandLogs.isEmpty)
                    .help("清空 Redis 命令历史")
                }

                HStack {
                    Toggle("仅当前连接", isOn: $redisHistoryCurrentConnOnly)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.caption2)
                    Spacer()
                    Text("\(filtered.count) 条")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(8)
            .background(.bar)

            Divider()

            if filtered.isEmpty {
                ContentUnavailableView(
                    appState.redisCommandLogs.isEmpty ? "暂无命令历史" : "无匹配命令",
                    systemImage: "terminal",
                    description: Text(appState.redisCommandLogs.isEmpty ? "在 Redis 命令行中执行命令后，将自动记录在此。" : "请尝试其他搜索关键词。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filtered) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(entry.succeeded ? Color.green : Color.red)
                                .frame(width: 6, height: 6)
                            Text("db\(entry.dbIndex)")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 3))
                            Text(Self.historyTimeFormatter.string(from: entry.executedAt))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                            Spacer()
                            Text("\(entry.durationMs) ms")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }

                        Text(entry.command)
                            .font(.caption.monospaced())
                            .lineLimit(3)
                            .textSelection(.enabled)

                        if !entry.outputPreview.isEmpty {
                            Text(entry.outputPreview)
                                .font(.caption2.monospaced())
                                .foregroundStyle(entry.succeeded ? Color.secondary : Color.red)
                                .lineLimit(2)
                        }

                        HStack(spacing: 8) {
                            Button("复制") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(entry.command, forType: .string)
                                appState.statusMessage = "已复制 Redis 命令"
                            }
                            .buttonStyle(.borderless)
                            .font(.caption2)

                            Button("填入命令行") {
                                appState.redisCLIInput = entry.command
                            }
                            .buttonStyle(.borderless)
                            .font(.caption2)

                            Button("重新执行") {
                                appState.redisCLIInput = entry.command
                                Task { await appState.runRedisCLI() }
                            }
                            .buttonStyle(.borderless)
                            .font(.caption2)
                            .disabled(appState.selectedProfileID != entry.connectionID)
                        }
                        .foregroundStyle(Color.accentColor)
                    }
                    .padding(.vertical, 3)
                }
                .listStyle(.inset)
            }
        }
    }

    // MARK: - 右侧检查器

    private var hasQueryResult: Bool {
        !appState.showingObjectBrowser
            && appState.activeDesignerID == nil
            && appState.queryResult != nil
    }

    private var availableInspectorTabs: [InspectorTab] {
        // 表浏览模式的主区域已内置「数据 / 结构 / DDL」切换，右侧检查器自动隐藏重复项
        if !appState.showingObjectBrowser,
           appState.activeDesignerID == nil,
           appState.activeTab?.tableName != nil
        {
            return hasQueryResult ? [.rowDetail, .history] : [.history]
        }
        return hasQueryResult ? [.rowDetail, .structure, .ddl, .history] : [.structure, .ddl, .history]
    }

    private var inspectorView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Picker("", selection: $inspectorTab) {
                    ForEach(availableInspectorTabs) { tab in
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
        .onAppear {
            if !availableInspectorTabs.contains(inspectorTab), let first = availableInspectorTabs.first {
                inspectorTab = first
            }
        }
        .onChange(of: availableInspectorTabs) { _, newTabs in
            if !newTabs.contains(inspectorTab), let first = newTabs.first {
                inspectorTab = first
            }
        }
        .task(id: previewTaskID) {
            await loadPreviewForInspectedObject()
        }
    }

    private func loadPreviewForInspectedObject(force: Bool = false) async {
        guard let target = inspectedObjectTarget else { return }
        if !force && previewLoadedKey == target.cacheKey && (!previewColumns.isEmpty || !previewDDL.isEmpty) {
            return
        }
        isLoadingPreview = true
        previewError = nil
        previewLoadedKey = target.cacheKey
        previewColumns = []
        previewIndexes = []
        previewForeignKeys = []
        previewDDL = ""

        let backend = appState.backend
        let connID = target.connectionID
        let db = target.database
        let schema = target.schema
        let name = target.name
        let kind = target.kind

        do {
            if kind == .table || kind == .view {
                async let colsTask = backend.getColumns(connectionId: connID, database: db, schema: schema, table: name)
                async let idxsTask: [IndexMetadata] = kind == .table
                    ? ((try? await backend.listTableIndexes(connectionId: connID, database: db, schema: schema, table: name)) ?? [])
                    : []
                async let fksTask: [ForeignKeyMetadata] = kind == .table
                    ? ((try? await backend.listTableForeignKeys(connectionId: connID, database: db, schema: schema, table: name)) ?? [])
                    : []
                async let ddlTask: String = {
                    if kind == .table {
                        return (try? await backend.getTableDDL(connectionId: connID, database: db, schema: schema, table: name)) ?? ""
                    } else {
                        return (try? await backend.getObjectDDL(connectionId: connID, database: db, schema: schema, objectName: name, objectType: kind.rawValue)) ?? ""
                    }
                }()
                let (cols, idxs, fks, ddl) = try await (colsTask, idxsTask, fksTask, ddlTask)
                guard !Task.isCancelled, inspectedObjectTarget?.cacheKey == target.cacheKey else { return }
                previewColumns = cols
                previewIndexes = idxs
                previewForeignKeys = fks
                previewDDL = ddl
            } else {
                let ddl = try await backend.getObjectDDL(
                    connectionId: connID,
                    database: db,
                    schema: schema,
                    objectName: name,
                    objectType: kind.rawValue
                )
                guard !Task.isCancelled, inspectedObjectTarget?.cacheKey == target.cacheKey else { return }
                previewDDL = ddl
            }
        } catch {
            guard !Task.isCancelled, inspectedObjectTarget?.cacheKey == target.cacheKey else { return }
            previewError = error.localizedDescription
        }
        if inspectedObjectTarget?.cacheKey == target.cacheKey {
            isLoadingPreview = false
        }
    }

    @ViewBuilder
    private var inspectorRowDetailView: some View {
        if let result = resultDisplayBridge.displayResult(for: appState.queryResult),
           let rowIdx = appState.selectedRowIndex,
           let activeTab = appState.activeTab,
           let draftCount = (resultDisplayBridge.filteredCache == nil ? activeTab.pendingInserts.count : 0) as Int?,
           rowIdx >= 0, rowIdx < result.rows.count + draftCount {
            let isDraft = rowIdx >= result.rows.count
            let draftIdx = rowIdx - result.rows.count
            let srcRow = isDraft ? rowIdx : resultDisplayBridge.sourceRowIndex(forDisplayRow: rowIdx, source: appState.queryResult)
            let canEdit = appState.canEditCurrentGrid
            let totalDisplayRows = result.rows.count + draftCount
            let visibleCols: [(Int, String)] = result.columns.enumerated().compactMap { idx, colName in
                guard colName != "__dbx_ctid" && colName != "__dbx_rowid" else { return nil }
                let kw = fieldSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !kw.isEmpty {
                    let currentVal: String
                    if isDraft {
                        let draftRow = activeTab.pendingInserts[draftIdx]
                        currentVal = (idx < draftRow.count ? draftRow[idx] : nil) ?? ""
                    } else {
                        let coord = CellCoordinate(row: srcRow, col: idx)
                        let baseVal = idx < result.rows[rowIdx].count ? (result.rows[rowIdx][idx] ?? "") : ""
                        currentVal = appState.pendingEdits.keys.contains(coord) ? ((appState.pendingEdits[coord] ?? nil) ?? "") : baseVal
                    }
                    if !colName.localizedCaseInsensitiveContains(kw) && !currentVal.localizedCaseInsensitiveContains(kw) {
                        return nil
                    }
                }
                return (idx, colName)
            }

            VStack(spacing: 0) {
                // Row Navigation + Edit Toggle + Field Search
                VStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Text(isDraft ? "+新行 #\(draftIdx + 1) / \(totalDisplayRows)" : "#\(srcRow + 1) / \(totalDisplayRows)")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(isDraft ? .green : .secondary)

                        Button {
                            if let tabIdx = appState.activeTabIndex, rowIdx > 0 {
                                appState.sqlTabs[tabIdx].selectedRowIndex = rowIdx - 1
                            }
                        } label: {
                            Image(systemName: "chevron.up")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(rowIdx <= 0)
                        .help("上一行")
                        .accessibilityLabel("上一行")

                        Button {
                            if let tabIdx = appState.activeTabIndex, rowIdx + 1 < totalDisplayRows {
                                appState.sqlTabs[tabIdx].selectedRowIndex = rowIdx + 1
                            }
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(rowIdx + 1 >= totalDisplayRows)
                        .help("下一行")
                        .accessibilityLabel("下一行")

                        Spacer()

                        if canEdit {
                            Toggle("编辑", isOn: $isEditingInspectorRow)
                                .toggleStyle(.button)
                                .controlSize(.small)
                                .font(.system(size: 11.5, weight: .medium))
                        }
                    }

                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        TextField("搜索字段名或值...", text: $fieldSearchText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                        if !fieldSearchText.isEmpty {
                            Button {
                                fieldSearchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 22, height: 22)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清除字段搜索")
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.2)))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))

                Divider()

                List {
                    Section(isDraft ? "新增草稿行 #\(draftIdx + 1)（显示 \(visibleCols.count) 列）" : "第 #\(srcRow + 1) 行（显示 \(visibleCols.count) 列）") {
                        ForEach(visibleCols, id: \.0) { idx, colName in
                            let coord = CellCoordinate(row: srcRow, col: idx)
                            let draftRow = isDraft ? activeTab.pendingInserts[draftIdx] : nil
                            let draftVal: String? = (draftRow != nil && idx < draftRow!.count) ? draftRow![idx] : nil
                            let isDirty = isDraft
                                ? (draftVal != nil)
                                : appState.pendingEdits.keys.contains(coord)
                            let rawVal: String? = {
                                if isDraft {
                                    return draftVal
                                }
                                let baseVal = idx < result.rows[rowIdx].count ? result.rows[rowIdx][idx] : nil
                                return isDirty ? (appState.pendingEdits[coord] ?? nil) : baseVal
                            }()
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(colName)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(isDirty ? (isDraft ? .green : .orange) : .secondary)
                                    Spacer()
                                    if canEdit && isEditingInspectorRow {
                                        Button {
                                            appState.recordCellEdit(row: srcRow, col: idx, newValue: nil)
                                        } label: {
                                            Text("NULL")
                                                .font(.system(size: 9.5, design: .monospaced))
                                                .foregroundStyle(rawVal == nil ? .orange : .secondary)
                                        }
                                        .buttonStyle(.plain)
                                        .help("设为 NULL")
                                    }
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
                                    .accessibilityLabel("复制字段 \(colName)")
                                }
                                if canEdit && isEditingInspectorRow {
                                    TextField(
                                        "NULL",
                                        text: Binding(
                                            get: { rawVal ?? "" },
                                            set: { newVal in
                                                appState.recordCellEdit(row: srcRow, col: idx, newValue: newVal)
                                            }
                                        )
                                    )
                                    .textFieldStyle(.roundedBorder)
                                    .font(.callout.monospaced())
                                } else if let val = rawVal {
                                    let colType = idx < result.columnTypes.count ? result.columnTypes[idx] : ""
                                    if val.isEmpty {
                                        Text("EMPTY")
                                            .font(.callout.italic().monospaced())
                                            .foregroundStyle(.tertiary)
                                            .help("空字符串 \"\"")
                                    } else {
                                        Text(val)
                                            .font(.callout.monospaced())
                                            .lineLimit(6)
                                            .textSelection(.enabled)
                                    }

                                    if let ts = SmartValueInspector.detectUnixTimestamp(val, columnType: colType, columnName: colName) {
                                        HStack(spacing: 5) {
                                            Image(systemName: "clock")
                                                .font(.caption2)
                                                .foregroundStyle(.blue)
                                            Text("\(ts.localFormatted) (\(ts.timeZoneLabel)) · \(ts.relativeText)")
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(.blue)
                                                .textSelection(.enabled)
                                        }
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                                    } else if let jsonNodes = SmartValueInspector.parseJSONTree(val) {
                                        let expandKey = "\(srcRow)::\(idx)::\(colName)"
                                        let isExpanded = expandedJSONKeys.contains(expandKey)
                                        VStack(alignment: .leading, spacing: 4) {
                                            Button {
                                                withAnimation(.easeInOut(duration: 0.15)) {
                                                    if isExpanded {
                                                        expandedJSONKeys.remove(expandKey)
                                                    } else {
                                                        expandedJSONKeys.insert(expandKey)
                                                    }
                                                }
                                            } label: {
                                                HStack(spacing: 5) {
                                                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                                        .font(.system(size: 9, weight: .semibold))
                                                        .frame(width: 10)
                                                    Image(systemName: "curlybraces")
                                                        .font(.caption2)
                                                    Text("JSON 树形预览 (\(jsonNodes.count) 项)")
                                                        .font(.caption.weight(.medium))
                                                    Spacer(minLength: 0)
                                                }
                                                .foregroundStyle(.purple)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 3)
                                                .background(Color.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)

                                            if isExpanded {
                                                VStack(alignment: .leading, spacing: 2) {
                                                    ForEach(jsonNodes) { node in
                                                        JSONTreeRowView(node: node, depth: 0) { copiedText, label in
                                                            NSPasteboard.general.clearContents()
                                                            NSPasteboard.general.setString(copiedText, forType: .string)
                                                            appState.statusMessage = "已复制\(label)"
                                                        }
                                                    }
                                                }
                                                .padding(6)
                                                .background(Color(nsColor: .textBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 5)
                                                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
                                                )
                                            }
                                        }
                                        .padding(.top, 2)
                                    } else if let bin = SmartValueInspector.decodeBinaryPayload(val, columnType: colType) {
                                        if bin.isImage, let nsImage = NSImage(data: bin.data) {
                                            VStack(alignment: .leading, spacing: 4) {
                                                Image(nsImage: nsImage)
                                                    .resizable()
                                                    .aspectRatio(contentMode: .fit)
                                                    .frame(maxWidth: 240, maxHeight: 120, alignment: .leading)
                                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                                    .overlay(
                                                        RoundedRectangle(cornerRadius: 6)
                                                            .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.7)
                                                    )
                                                Text("\(bin.detectedFormat) · \(Int(nsImage.size.width))×\(Int(nsImage.size.height)) · \(ByteCountFormatter.string(fromByteCount: Int64(bin.data.count), countStyle: .file))")
                                                    .font(.caption2.monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                            }
                                            .padding(.top, 2)
                                        } else {
                                            let hexKey = "\(srcRow)::\(idx)::\(colName)"
                                            let isHexExpanded = expandedHexKeys.contains(hexKey)
                                            VStack(alignment: .leading, spacing: 4) {
                                                Button {
                                                    withAnimation(.easeInOut(duration: 0.15)) {
                                                        if isHexExpanded {
                                                            expandedHexKeys.remove(hexKey)
                                                        } else {
                                                            expandedHexKeys.insert(hexKey)
                                                        }
                                                    }
                                                } label: {
                                                    HStack(spacing: 5) {
                                                        Image(systemName: isHexExpanded ? "chevron.down" : "chevron.right")
                                                            .font(.system(size: 9, weight: .semibold))
                                                            .frame(width: 10)
                                                        Image(systemName: "memorychip")
                                                            .font(.caption2)
                                                        Text("Hex 预览 · \(bin.detectedFormat) (\(ByteCountFormatter.string(fromByteCount: Int64(bin.data.count), countStyle: .file)))")
                                                            .font(.caption)
                                                        Spacer(minLength: 0)
                                                    }
                                                    .foregroundStyle(.secondary)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 3)
                                                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                                                    .contentShape(Rectangle())
                                                }
                                                .buttonStyle(.plain)

                                                if isHexExpanded {
                                                    Text(SmartValueInspector.formatHexDump(bin.data, maxBytes: 512))
                                                        .font(.system(size: 10, design: .monospaced))
                                                        .textSelection(.enabled)
                                                        .padding(6)
                                                        .background(Color(nsColor: .textBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
                                                }
                                            }
                                            .padding(.top, 2)
                                        }
                                    }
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
            }
        } else {
            ContentUnavailableView(
                "未选中数据行",
                systemImage: "list.bullet.rectangle",
                description: Text("点击左侧数据表中的任意一行，即可在此查看或编辑完整字段值。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var inspectorStructureView: some View {
        let target = inspectedObjectTarget
        let usingPreview = target != nil
        let rawColumns = usingPreview ? previewColumns : appState.columns
        let visibleColumns = rawColumns.filter { $0.name != "__dbx_ctid" && $0.name != "__dbx_rowid" }
        let indexes = usingPreview ? previewIndexes : (appState.activeTab?.indexes ?? [])
        let foreignKeys = usingPreview ? previewForeignKeys : (appState.activeTab?.foreignKeys ?? [])
        let displayTableName = target?.name ?? appState.selectedTable ?? ""

        if usingPreview && isLoadingPreview && visibleColumns.isEmpty {
            VStack(spacing: 10) {
                ProgressView()
                Text("正在加载 \(displayTableName) 表结构…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if usingPreview, let target, target.kind != .table && target.kind != .view {
            ContentUnavailableView(
                "\(target.kind.displayName)无字段结构",
                systemImage: target.kind.systemImage,
                description: Text("请切换到「DDL」标签查看「\(target.name)」的定义语句。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !visibleColumns.isEmpty && appState.activeProfile?.engine.isSQL == true {
            List {
                Section("字段（\(displayTableName) · \(visibleColumns.count) 列）") {
                    ForEach(visibleColumns) { col in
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

                if !indexes.isEmpty {
                    Section("索引（\(indexes.count)）") {
                        ForEach(indexes) { idx in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 4) {
                                    Image(systemName: idx.isPrimary ? "key.fill" : (idx.isUnique ? "sparkles" : "list.bullet"))
                                        .font(.caption2)
                                        .foregroundStyle(idx.isPrimary ? .orange : (idx.isUnique ? .blue : .secondary))
                                    Text(idx.name)
                                        .font(.caption.monospaced().weight(.medium))
                                        .lineLimit(1)
                                    Spacer()
                                    if let type = idx.indexType, !type.isEmpty {
                                        Text(type)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                Text(idx.columns.joined(separator: ", "))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 1)
                        }
                    }
                }

                if !foreignKeys.isEmpty {
                    Section("外键（\(foreignKeys.count)）") {
                        ForEach(foreignKeys) { fk in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(fk.name)
                                    .font(.caption.monospaced().weight(.medium))
                                    .lineLimit(1)
                                Text("\(fk.columns.joined(separator: ", ")) → \(fk.referencedTable)(\(fk.referencedColumns.joined(separator: ", ")))")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.blue)
                                if !fk.onDelete.isEmpty {
                                    Text("ON DELETE \(fk.onDelete)")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .padding(.vertical, 1)
                        }
                    }
                }
            }
            .listStyle(.inset)
        } else {
            ContentUnavailableView(
                "暂无表结构",
                systemImage: "tablecells",
                description: Text("在对象列表中单击或打开任意数据表后，可在此快速查看字段、索引与外键。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var inspectorDDLView: some View {
        if let target = inspectedObjectTarget {
            VStack(spacing: 0) {
                HStack {
                    Text(target.name)
                        .font(.caption.monospaced().weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        Task { await loadPreviewForInspectedObject(force: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isLoadingPreview)
                    .help("刷新 DDL")

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(previewDDL, forType: .string)
                        appState.statusMessage = "已复制 \(target.name) 的 DDL 定义"
                    } label: {
                        Label("复制", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(previewDDL.isEmpty)
                }
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(.bar)

                Divider()

                if isLoadingPreview && previewDDL.isEmpty {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在加载 \(target.name) 的 DDL…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let err = previewError, previewDDL.isEmpty {
                    ContentUnavailableView(
                        "加载 DDL 失败",
                        systemImage: "exclamationmark.triangle",
                        description: Text(err)
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        Text(previewDDL.isEmpty ? "（未返回 DDL 定义）" : previewDDL)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                    }
                    .background(Color(nsColor: .textBackgroundColor))
                }
            }
        } else if let tab = appState.activeTab, let table = tab.tableName {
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
                description: Text("在对象列表中单击或打开任意对象后，可在此查看完整 DDL 定义。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private static let historyTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    @ViewBuilder
    private var inspectorHistoryView: some View {
        let activeConnID = appState.activeTab?.connectionID ?? appState.selectedProfileID
        let filteredHistory: [QueryHistoryItem] = appState.queryHistory.filter { item in
            if historyStatusFilter == 1 && !item.succeeded { return false }
            if historyStatusFilter == 2 && item.succeeded { return false }
            if historyCurrentConnectionOnly, let activeConnID, item.connectionID != activeConnID {
                return false
            }
            let kw = historySearch.trimmingCharacters(in: .whitespacesAndNewlines)
            if !kw.isEmpty {
                let inSQL = item.sql.localizedCaseInsensitiveContains(kw)
                let inDB = item.database?.localizedCaseInsensitiveContains(kw) == true
                let inErr = item.errorMessage?.localizedCaseInsensitiveContains(kw) == true
                return inSQL || inDB || inErr
            }
            return true
        }

        VStack(spacing: 0) {
            // Search & Filter Bar
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    TextField("搜索 SQL / 数据库 / 错误...", text: $historySearch)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                    if !historySearch.isEmpty {
                        Button {
                            historySearch = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.2)))

                HStack(spacing: 8) {
                    Picker("", selection: $historyStatusFilter) {
                        Text("全部").tag(0)
                        Text("成功").tag(1)
                        Text("失败").tag(2)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .fixedSize()

                    Spacer()

                    Toggle("本连接", isOn: $historyCurrentConnectionOnly)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.system(size: 12))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))

            Divider()

            if !filteredHistory.isEmpty {
                List {
                    Section {
                        ForEach(filteredHistory.prefix(200)) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(item.succeeded ? .green : .red)
                                        .frame(width: 6, height: 6)
                                    if let connID = item.connectionID,
                                       let prof = appState.profile(for: connID) {
                                        Text(prof.name)
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(prof.engine.accentColor)
                                            .lineLimit(1)
                                    }
                                    if let db = item.database, !db.isEmpty {
                                        Text(item.schema.map { "\(db).\($0)" } ?? db)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Text("\(item.durationMs) ms")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }

                                Text(item.sql.replacingOccurrences(of: "\n", with: " "))
                                    .font(.caption.monospaced())
                                    .lineLimit(2)
                                    .foregroundStyle(.primary)

                                if let err = item.errorMessage, !err.isEmpty {
                                    Text(err)
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                        .lineLimit(2)
                                }

                                HStack(spacing: 8) {
                                    Text(Self.historyTimeFormatter.string(from: item.executedAt))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                    if item.succeeded {
                                        Text("\(item.rowCount) 行")
                                            .font(.system(size: 10))
                                            .foregroundStyle(.tertiary)
                                    }
                                    Spacer()
                                    Button {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(item.sql, forType: .string)
                                        appState.statusMessage = "已复制历史 SQL"
                                    } label: {
                                        Image(systemName: "doc.on.doc")
                                            .font(.system(size: 10.5))
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(.secondary)
                                    .help("复制 SQL")

                                    Button {
                                        appState.loadHistoryIntoNewTab(item)
                                    } label: {
                                        Image(systemName: "plus.square")
                                            .font(.system(size: 10.5))
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(.secondary)
                                    .help("在新查询标签页中打开")
                                }
                            }
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) {
                                appState.loadHistoryIntoEditor(item)
                            }
                            .help("双击回填到当前编辑器，或点击右侧按钮在新标签页打开")
                            .contextMenu {
                                Button("回填到当前编辑器") {
                                    appState.loadHistoryIntoEditor(item)
                                }
                                Button("在新查询标签页打开") {
                                    appState.loadHistoryIntoNewTab(item)
                                }
                                Button("复制 SQL") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(item.sql, forType: .string)
                                }
                            }
                        }
                    } header: {
                        HStack {
                            Text("匹配 \(filteredHistory.count) / 共 \(appState.queryHistory.count) 条")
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
                    appState.queryHistory.isEmpty ? "暂无查询历史" : "无匹配的历史记录",
                    systemImage: "clock",
                    description: Text(appState.queryHistory.isEmpty ? "执行 SQL 后会记录在这里，双击或右键可回填到编辑器。" : "尝试调整搜索关键词或筛选条件。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}
