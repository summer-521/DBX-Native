import SwiftUI

struct JumpToTableRequest: Identifiable, Sendable {
    let id = UUID()
    let connectionID: String
    let database: String
    let schema: String?
    let sourceColumnName: String
    let value: String
}

struct JumpToTableSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState
    let request: JumpToTableRequest

    @State private var searchText: String = ""
    @State private var allTables: [TableNode] = []
    @State private var isLoadingTables: Bool = true
    @State private var loadTablesError: String? = nil
    @State private var selectedTableName: String = ""
    @State private var targetColumns: [ColumnMetadata] = []
    @State private var isLoadingColumns: Bool = false
    @State private var selectedColumnName: String = "id"
    @State private var filterValue: String = ""
    @FocusState private var isSearchFocused: Bool

    private var isPG: Bool {
        appState.isPostgreSQL(connectionID: request.connectionID)
    }

    /// 从源列名提取可能的业务表词干（如 user_id -> user, order_no -> order）
    private var inferredTableStem: String {
        let low = request.sourceColumnName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let suffixes = ["_id", "_uid", "_no", "_code", "_key", "_uuid", "id"]
        for suffix in suffixes {
            if low.hasSuffix(suffix), low.count > suffix.count {
                let stem = String(low.dropLast(suffix.count)).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
                if stem.count >= 2 { return stem }
            }
        }
        return low
    }

    private func relevanceScore(for tableName: String) -> Int {
        let stem = inferredTableStem
        guard !stem.isEmpty, stem != "id" else { return 0 }
        let t = tableName.lowercased()
        if t == stem || t == "\(stem)s" || t == "\(stem)es" { return 100 }
        if t.hasSuffix("_\(stem)") || t.hasSuffix("_\(stem)s") { return 85 }
        if t.contains(stem) { return 60 }
        return 0
    }

    private var filteredTables: [TableNode] {
        let kw = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matched = allTables.filter { tbl in
            if kw.isEmpty { return true }
            return tbl.name.lowercased().contains(kw)
                || (tbl.comment?.lowercased().contains(kw) ?? false)
        }
        return matched.sorted { a, b in
            let sa = relevanceScore(for: a.name)
            let sb = relevanceScore(for: b.name)
            if sa != sb { return sa > sb }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    private var previewWhereSQL: String {
        let col = selectedColumnName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveCol = col.isEmpty ? "id" : col
        return "WHERE \(SQLBuilder.quoteIdent(effectiveCol, isPG: isPG)) = \(SQLBuilder.sqlLiteral(filterValue, isPG: isPG))"
    }

    var body: some View {
        VStack(spacing: 0) {
            // 顶部标题与当前值摘要
            HStack(spacing: 10) {
                Image(systemName: "arrow.up.right.square.fill")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("按值跳转筛选其他表")
                        .font(.headline)
                    HStack(spacing: 6) {
                        Text("来源字段：\(request.sourceColumnName)")
                        Text("·")
                        Text("库：\(request.database)\(request.schema.map { ".\($0)" } ?? "")")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)

            Divider()

            // 搜索栏
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索目标表名或注释…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .focused($isSearchFocused)
                    .onSubmit {
                        if !selectedTableName.isEmpty,
                           filteredTables.contains(where: { $0.name == selectedTableName })
                        {
                            performJump()
                        } else if let first = filteredTables.first {
                            selectedTableName = first.name
                            performJump()
                        }
                    }
                    .onKeyPress(.downArrow) {
                        stepSelection(delta: 1)
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        stepSelection(delta: -1)
                        return .handled
                    }
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color(nsColor: .textBackgroundColor))

            Divider()

            // 表列表
            if isLoadingTables {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("正在加载数据表列表…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let loadTablesError {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.title2)
                        .foregroundStyle(.orange)
                    Text("加载数据表失败")
                        .font(.callout.weight(.medium))
                    Text(loadTablesError)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Button("重试") {
                        Task { await loadTables() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredTables.isEmpty {
                ContentUnavailableView(
                    "未找到匹配的数据表",
                    systemImage: "tablecells",
                    description: Text("请尝试修改搜索关键词。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filteredTables, selection: $selectedTableName) { tbl in
                    let isRecommended = relevanceScore(for: tbl.name) >= 60
                    let isSelected = selectedTableName == tbl.name
                    HStack(spacing: 8) {
                        Image(systemName: "tablecells")
                            .font(.caption)
                            .foregroundStyle(isSelected ? .white : .green)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(tbl.name)
                                    .font(.callout.weight(isSelected ? .semibold : .regular))
                                    .lineLimit(1)
                                if isRecommended {
                                    Text("推荐")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(
                                            isSelected ? Color.white.opacity(0.22) : Color.accentColor.opacity(0.14),
                                            in: Capsule()
                                        )
                                        .foregroundStyle(isSelected ? .white : Color.accentColor)
                                }
                            }
                            if let comment = tbl.comment, !comment.isEmpty {
                                Text(comment)
                                    .font(.caption2)
                                    .foregroundStyle(isSelected ? .white.opacity(0.8) : .secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                    }
                    .padding(.vertical, 2)
                    .tag(tbl.name)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        selectedTableName = tbl.name
                        performJump()
                    }
                    .onTapGesture(count: 1) {
                        selectedTableName = tbl.name
                    }
                }
                .listStyle(.inset)
            }

            Divider()

            // 目标字段与筛选值配置区
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Text("筛选字段")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        if !targetColumns.isEmpty {
                            Picker("", selection: $selectedColumnName) {
                                ForEach(targetColumns) { col in
                                    Text(col.isPrimaryKey ? "\(col.name) (PK)" : col.name)
                                        .tag(col.name)
                                }
                            }
                            .labelsHidden()
                            .frame(minWidth: 140, maxWidth: 190)
                        } else {
                            TextField("列名（默认 id）", text: $selectedColumnName)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 150)
                        }
                        if isLoadingColumns {
                            ProgressView().controlSize(.mini)
                        }
                    }

                    HStack(spacing: 6) {
                        Text("=")
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                        TextField("筛选值", text: $filterValue)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                    }
                }
                .controlSize(.small)

                HStack(spacing: 6) {
                    Text(previewWhereSQL)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("取消") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button("跳转并筛选") {
                        performJump()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedTableName.isEmpty || selectedColumnName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(14)
            .background(.bar)
        }
        .frame(width: 540, height: 480)
        .onAppear {
            filterValue = request.value
            isSearchFocused = true
        }
        .task(id: request.id) {
            await loadTables()
        }
        .onChange(of: searchText) { _, _ in
            let matches = filteredTables
            if !matches.contains(where: { $0.name == selectedTableName }) {
                selectedTableName = matches.first?.name ?? ""
            }
        }
        .onChange(of: selectedTableName) { _, newTable in
            guard !newTable.isEmpty else { return }
            Task { await loadColumns(for: newTable) }
        }
    }

    private func stepSelection(delta: Int) {
        let matches = filteredTables
        guard !matches.isEmpty else {
            selectedTableName = ""
            return
        }
        if let idx = matches.firstIndex(where: { $0.name == selectedTableName }) {
            let nextIdx = (idx + delta + matches.count) % matches.count
            selectedTableName = matches[nextIdx].name
        } else {
            selectedTableName = matches[0].name
        }
    }

    private func loadTables() async {
        isLoadingTables = true
        loadTablesError = nil
        defer { isLoadingTables = false }

        let cachedObjects = appState.objects(
            for: request.connectionID,
            database: request.database,
            schema: request.schema,
            kind: .table
        )
        if !cachedObjects.isEmpty {
            allTables = cachedObjects.map { TableNode(name: $0.name, tableType: "BASE TABLE", comment: $0.comment) }
        } else {
            do {
                let loaded = try await appState.backend.listTables(
                    connectionId: request.connectionID,
                    database: request.database,
                    schema: request.schema
                )
                allTables = loaded.filter { !$0.tableType.uppercased().contains("VIEW") }
            } catch {
                allTables = []
                loadTablesError = error.localizedDescription
            }
        }

        if let first = filteredTables.first {
            selectedTableName = first.name
        }
    }

    private func loadColumns(for tableName: String) async {
        let key = appState.tableCacheKey(
            connectionID: request.connectionID,
            database: request.database,
            schema: request.schema,
            table: tableName
        )
        if let cached = appState.columnsByTable[key], !cached.isEmpty {
            targetColumns = cached
            selectedColumnName = pickDefaultColumn(from: cached)
            return
        }

        isLoadingColumns = true
        defer { isLoadingColumns = false }
        if let loaded = try? await appState.backend.getColumns(
            connectionId: request.connectionID,
            database: request.database,
            schema: request.schema,
            table: tableName
        ) {
            appState.cacheTableColumns(loaded, forKey: key)
            targetColumns = loaded
            selectedColumnName = pickDefaultColumn(from: loaded)
        } else {
            targetColumns = []
            selectedColumnName = "id"
        }
    }

    private func pickDefaultColumn(from cols: [ColumnMetadata]) -> String {
        // 1. 优先匹配名为 id 的主键或列
        if let idCol = cols.first(where: { $0.name.lowercased() == "id" }) {
            return idCol.name
        }
        // 2. 其次匹配表的第一个主键列
        if let pkCol = cols.first(where: \.isPrimaryKey) {
            return pkCol.name
        }
        // 3. 其次匹配与源列名同名的列（如 order_no -> order_no）
        let srcLower = request.sourceColumnName.lowercased()
        if let sameCol = cols.first(where: { $0.name.lowercased() == srcLower }) {
            return sameCol.name
        }
        return cols.first?.name ?? "id"
    }

    private func performJump() {
        let tbl = selectedTableName.trimmingCharacters(in: .whitespacesAndNewlines)
        let col = selectedColumnName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tbl.isEmpty, !col.isEmpty else { return }
        dismiss()
        Task {
            await appState.openTableWithFilter(
                connectionID: request.connectionID,
                database: request.database,
                schema: request.schema,
                tableName: tbl,
                columnName: col,
                value: filterValue
            )
        }
    }
}
