import SwiftUI

/// 新建数据库向导
struct CreateDatabaseSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState
    let connection: ConnectionProfile

    @State private var dbName: String = ""
    @State private var charset: String = "utf8mb4"
    @State private var collation: String = "utf8mb4_general_ci"
    @State private var isCreating: Bool = false
    @State private var errorText: String? = nil

    private let mysqlCharsets = ["utf8mb4", "utf8mb3", "latin1", "gbk"]
    private var availableCollations: [String] {
        TableDesignerDraft.collationsByCharset[charset] ?? ["utf8mb4_general_ci"]
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("新建数据库 — \(connection.name)", systemImage: "cylinder.split.1x2")
                    .font(.title3.weight(.semibold))
                Spacer()
            }
            .padding(18)

            Form {
                TextField("数据库名称", text: $dbName, prompt: Text("例如：app_analytics"))
                    .onChange(of: dbName) { _, _ in
                        if errorText != nil { errorText = nil }
                    }
                if connection.engine == .mysql || connection.engine == .mariadb {
                    Picker("字符集", selection: $charset) {
                        ForEach(mysqlCharsets, id: \.self) { Text($0).tag($0) }
                    }
                    .onChange(of: charset) { _, newCharset in
                        let valid = TableDesignerDraft.collationsByCharset[newCharset] ?? []
                        if !valid.contains(collation), let first = valid.first {
                            collation = first
                        }
                    }
                    Picker("排序规则", selection: $collation) {
                        ForEach(availableCollations, id: \.self) { Text($0).tag($0) }
                    }
                }
                if let errorText {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(errorText)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isCreating)
                Button(isCreating ? "创建中…" : "创建数据库") {
                    Task {
                        isCreating = true
                        errorText = nil
                        await appState.createDatabase(
                            connection: connection,
                            name: dbName,
                            charset: charset,
                            collation: collation
                        )
                        isCreating = false
                        if let err = appState.errorMessage, !err.isEmpty {
                            errorText = err
                        } else {
                            dismiss()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isCreating || dbName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(14)
        }
        .frame(minWidth: 440, idealWidth: 440, minHeight: connection.engine == .postgresql ? 230 : 290)
    }
}

struct EditDatabaseTarget: Identifiable, Hashable, Sendable {
    var id: String { "\(connection.id)::\(database)" }
    let connection: ConnectionProfile
    let database: String
}

/// 编辑数据库属性（MySQL/MariaDB：字符集与排序规则；PostgreSQL：编码信息、注释与连接数限制）
struct EditDatabaseSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState
    let target: EditDatabaseTarget

    @State private var isLoading: Bool = true
    @State private var isSaving: Bool = false
    @State private var errorText: String? = nil

    // MySQL / MariaDB
    @State private var charset: String = "utf8mb4"
    @State private var collation: String = "utf8mb4_general_ci"
    @State private var originalCharset: String = ""
    @State private var originalCollation: String = ""

    // PostgreSQL
    @State private var pgEncoding: String = ""
    @State private var pgCollate: String = ""
    @State private var pgCtype: String = ""
    @State private var pgComment: String = ""
    @State private var pgConnectionLimitText: String = "-1"

    private var isPG: Bool { target.connection.engine == .postgresql }

    private var mysqlCharsets: [String] {
        var list = ["utf8mb4", "utf8mb3", "utf8", "latin1", "gbk", "gb18030", "ascii", "binary"]
        if !charset.isEmpty && !list.contains(charset) {
            list.insert(charset, at: 0)
        }
        return list
    }

    private var availableCollations: [String] {
        var list = TableDesignerDraft.collationsByCharset[charset] ?? []
        if list.isEmpty {
            switch charset {
            case "utf8":
                list = ["utf8_general_ci", "utf8_unicode_ci", "utf8_bin"]
            case "gb18030":
                list = ["gb18030_chinese_ci", "gb18030_bin"]
            case "ascii":
                list = ["ascii_general_ci", "ascii_bin"]
            case "binary":
                list = ["binary"]
            default:
                list = ["\(charset)_general_ci", "\(charset)_bin"]
            }
        }
        if !collation.isEmpty && !list.contains(collation) {
            list.insert(collation, at: 0)
        }
        return list
    }

    private var previewSQL: String {
        if isPG {
            let q = SQLBuilder.quoteIdent(target.database, isPG: true)
            var parts: [String] = []
            let trimmed = pgComment.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                parts.append("COMMENT ON DATABASE \(q) IS NULL;")
            } else {
                parts.append("COMMENT ON DATABASE \(q) IS \(SQLBuilder.sqlLiteral(trimmed, isPG: true));")
            }
            if let limit = Int(pgConnectionLimitText.trimmingCharacters(in: .whitespaces)) {
                parts.append("ALTER DATABASE \(q) WITH CONNECTION LIMIT \(limit);")
            }
            return parts.joined(separator: "\n")
        } else {
            let q = SQLBuilder.quoteIdent(target.database, isPG: false)
            let collatePart = collation.isEmpty ? "" : " COLLATE \(collation)"
            return "ALTER DATABASE \(q) CHARACTER SET \(charset)\(collatePart);"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("编辑数据库 — \(target.database)", systemImage: "cylinder.split.1x2")
                    .font(.title3.weight(.semibold))
                Spacer()
                Text(target.connection.name)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(18)

            if isLoading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在读取数据库属性…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Form {
                    LabeledContent("数据库名称") {
                        Text(target.database)
                            .fontWeight(.medium)
                    }

                    if isPG {
                        LabeledContent("字符编码 (Encoding)") {
                            Text(pgEncoding.isEmpty ? "—" : pgEncoding)
                                .foregroundStyle(.secondary)
                        }
                        LabeledContent("排序规则 (LC_COLLATE)") {
                            Text(pgCollate.isEmpty ? "—" : pgCollate)
                                .foregroundStyle(.secondary)
                        }
                        LabeledContent("字符分类 (LC_CTYPE)") {
                            Text(pgCtype.isEmpty ? "—" : pgCtype)
                                .foregroundStyle(.secondary)
                        }
                        Text("PostgreSQL 不支持对已存在的数据库直接修改编码或排序规则。")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        TextField("连接数限制（-1 表示无限制）", text: $pgConnectionLimitText)
                        TextField("数据库注释", text: $pgComment, prompt: Text("可选注释…"))
                    } else {
                        Picker("字符集", selection: $charset) {
                            ForEach(mysqlCharsets, id: \.self) { Text($0).tag($0) }
                        }
                        .onChange(of: charset) { _, newCharset in
                            let valid = TableDesignerDraft.collationsByCharset[newCharset] ?? []
                            if !valid.contains(collation), let first = availableCollations.first {
                                collation = first
                            }
                        }

                        Picker("排序规则", selection: $collation) {
                            ForEach(availableCollations, id: \.self) { Text($0).tag($0) }
                        }

                        Text("注意：修改数据库默认字符集和排序规则仅对后续新建的表生效，不会自动转换已有表的数据。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Section("将执行的 SQL") {
                        Text(previewSQL)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .foregroundStyle(.secondary)
                    }

                    if let errorText {
                        Text(errorText)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .formStyle(.grouped)
            }

            Divider()

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isSaving ? "保存中…" : "保存修改") {
                    Task { await saveChanges() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isLoading || isSaving)
            }
            .padding(14)
        }
        .frame(width: 480, height: isPG ? 410 : 370)
        .task {
            await loadDatabaseProperties()
        }
    }

    private func loadDatabaseProperties() async {
        isLoading = true
        errorText = nil
        do {
            if isPG {
                let literal = SQLBuilder.sqlLiteral(target.database, isPG: true)
                let sql = """
                    SELECT pg_encoding_to_char(encoding), datcollate, datctype, datconnlimit::text, COALESCE(shobj_description(oid, 'pg_database'), '')
                    FROM pg_database
                    WHERE datname = \(literal)
                    LIMIT 1
                    """
                let res = try await appState.backend.executeSQL(
                    connectionId: target.connection.id,
                    sql: sql,
                    database: target.database,
                    schema: nil,
                    queryId: nil,
                    maxRows: 1
                )
                if let row = res.rows.first {
                    pgEncoding = (row.indices.contains(0) ? row[0] : nil) ?? ""
                    pgCollate = (row.indices.contains(1) ? row[1] : nil) ?? ""
                    pgCtype = (row.indices.contains(2) ? row[2] : nil) ?? ""
                    pgConnectionLimitText = (row.indices.contains(3) ? row[3] : nil) ?? "-1"
                    pgComment = (row.indices.contains(4) ? row[4] : nil) ?? ""
                }
            } else {
                let literal = SQLBuilder.sqlLiteral(target.database, isPG: false)
                let sql = """
                    SELECT DEFAULT_CHARACTER_SET_NAME, DEFAULT_COLLATION_NAME
                    FROM information_schema.SCHEMATA
                    WHERE SCHEMA_NAME = \(literal)
                    LIMIT 1
                    """
                let res = try await appState.backend.executeSQL(
                    connectionId: target.connection.id,
                    sql: sql,
                    database: nil,
                    schema: nil,
                    queryId: nil,
                    maxRows: 1
                )
                if let row = res.rows.first {
                    if let cs = row.indices.contains(0) ? row[0] : nil, !cs.isEmpty {
                        charset = cs
                        originalCharset = cs
                    }
                    if let col = row.indices.contains(1) ? row[1] : nil, !col.isEmpty {
                        collation = col
                        originalCollation = col
                    }
                }
            }
        } catch {
            errorText = "读取数据库属性失败：\(appState.formatError(error))"
        }
        isLoading = false
    }

    private func saveChanges() async {
        isSaving = true
        errorText = nil
        do {
            if isPG {
                let limit = Int(pgConnectionLimitText.trimmingCharacters(in: .whitespaces))
                try await appState.alterPostgreSQLDatabase(
                    connection: target.connection,
                    database: target.database,
                    comment: pgComment,
                    connectionLimit: limit
                )
            } else {
                if charset != originalCharset || collation != originalCollation {
                    try await appState.alterMySQLDatabase(
                        connection: target.connection,
                        database: target.database,
                        charset: charset,
                        collation: collation
                    )
                }
            }
            dismiss()
        } catch {
            errorText = appState.formatError(error)
        }
        isSaving = false
    }
}

/// 选择要在侧边栏显示的数据库（支持搜索、全选/清空/显示全部、显示系统库）
struct VisibleDatabasesSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState
    let connection: ConnectionProfile
    var initialVisibleDatabases: [String]? = nil
    var initialShowSystemDatabases: Bool? = nil
    var customLoader: (() async throws -> [DatabaseNode])? = nil
    var onSaveOverride: (([String]?, Bool) -> Void)? = nil

    @State private var searchText: String = ""
    @State private var showSystemDatabases: Bool = false
    /// `nil` 表示“显示全部”（不启用白名单）
    @State private var selectedNames: Set<String> = []
    @State private var isShowAllMode: Bool = true
    @State private var isLoading: Bool = false
    @State private var loadedCustomDatabases: [DatabaseNode]? = nil
    @State private var loadErrorText: String? = nil

    private var hasSystemDatabasesConcept: Bool {
        connection.engine == .mysql || connection.engine == .mariadb || connection.engine == .postgresql
    }

    private var allServerDatabases: [DatabaseNode] {
        loadedCustomDatabases ?? appState.databasesByConnection[connection.id] ?? []
    }

    private var candidateDatabases: [DatabaseNode] {
        if showSystemDatabases || !hasSystemDatabasesConcept {
            return allServerDatabases
        }
        return allServerDatabases.filter { !DatabaseEngine.isSystemDatabase($0.name, engine: connection.engine) }
    }

    private var filteredDatabases: [DatabaseNode] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return candidateDatabases }
        return candidateDatabases.filter { $0.name.lowercased().contains(q) }
    }

    private var selectedCountInCandidates: Int {
        let candidateSet = Set(candidateDatabases.map(\.name))
        if isShowAllMode {
            return candidateSet.count
        }
        return selectedNames.intersection(candidateSet).count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 标题区
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("显示数据库")
                        .font(.title3.weight(.semibold))
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                Text("选择「\(connection.name)」下要在侧边栏显示的数据库。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 14)

            // 搜索框
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                TextField("搜索数据库…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.callout)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.secondary.opacity(0.28), lineWidth: 1)
            )
            .padding(.horizontal, 20)

            // 已选择统计 + 快捷操作
            HStack(spacing: 12) {
                Text("已选择 \(selectedCountInCandidates)/\(candidateDatabases.count)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Button("全选") {
                    isShowAllMode = false
                    for db in filteredDatabases {
                        selectedNames.insert(db.name)
                    }
                }
                .buttonStyle(.plain)
                .font(.callout)
                .foregroundStyle(.secondary)

                Button("清空") {
                    isShowAllMode = false
                    for db in filteredDatabases {
                        selectedNames.remove(db.name)
                    }
                }
                .buttonStyle(.plain)
                .font(.callout)
                .foregroundStyle(.secondary)

                Button("显示全部") {
                    isShowAllMode = true
                    selectedNames = Set(candidateDatabases.map(\.name))
                }
                .buttonStyle(.plain)
                .font(.callout)
                .foregroundStyle(isShowAllMode ? Color.accentColor : .secondary)
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 8)

            // 显示系统库开关
            if hasSystemDatabasesConcept {
                Toggle(isOn: $showSystemDatabases) {
                    Text("显示系统库")
                        .font(.callout)
                }
                .toggleStyle(.checkbox)
                .padding(.horizontal, 20)
                .padding(.bottom, 10)
                .onChange(of: showSystemDatabases) { _, showSys in
                    if isShowAllMode {
                        selectedNames = Set(candidateDatabases.map(\.name))
                    } else if !showSys {
                        selectedNames = selectedNames.filter {
                            !DatabaseEngine.isSystemDatabase($0, engine: connection.engine)
                        }
                    }
                }
            }

            // 数据库勾选列表
            Group {
                if isLoading {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在加载数据库列表…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let loadErrorText {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 24))
                            .foregroundStyle(.orange)
                        Text("无法加载数据库列表")
                            .font(.callout.weight(.medium))
                        Text(loadErrorText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if filteredDatabases.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "cylinder.split.1x2")
                            .font(.system(size: 26))
                            .foregroundStyle(.tertiary)
                        Text(allServerDatabases.isEmpty ? "暂无可显示的数据库" : "没有匹配的数据库")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(filteredDatabases) { db in
                                let isChecked = isShowAllMode || selectedNames.contains(db.name)
                                let isSys = DatabaseEngine.isSystemDatabase(db.name, engine: connection.engine)
                                HStack(spacing: 10) {
                                    Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                                        .font(.system(size: 14))
                                        .foregroundStyle(isChecked ? Color.accentColor : Color.secondary.opacity(0.6))
                                    Text(db.name)
                                        .font(.system(size: 13))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    if isSys {
                                        Text("系统库")
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.secondary.opacity(0.12), in: Capsule())
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if isShowAllMode {
                                        selectedNames = Set(candidateDatabases.map(\.name))
                                        isShowAllMode = false
                                    }
                                    if selectedNames.contains(db.name) {
                                        selectedNames.remove(db.name)
                                    } else {
                                        selectedNames.insert(db.name)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 6)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.secondary.opacity(0.24), lineWidth: 1)
            )
            .padding(.horizontal, 20)

            // 底部按钮
            HStack {
                Spacer()
                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("保存") {
                    saveSelection()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isLoading)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 480, height: 500)
        .task {
            let latest = appState.profile(for: connection.id) ?? connection
            showSystemDatabases = initialShowSystemDatabases ?? latest.showSystemDatabases
            let initVisible = (onSaveOverride != nil) ? initialVisibleDatabases : latest.visibleDatabases
            if let existing = initVisible {
                isShowAllMode = false
                selectedNames = Set(existing)
            } else {
                isShowAllMode = true
                selectedNames = Set(candidateDatabases.map(\.name))
            }
            if let customLoader {
                isLoading = true
                loadErrorText = nil
                do {
                    let dbs = try await customLoader()
                    loadedCustomDatabases = dbs
                    if isShowAllMode {
                        selectedNames = Set(candidateDatabases.map(\.name))
                    }
                } catch {
                    loadErrorText = appState.formatError(error)
                }
                isLoading = false
            } else if !appState.connectedIDs.contains(connection.id) || allServerDatabases.isEmpty {
                isLoading = true
                await appState.selectAndConnect(profile: latest)
                if isShowAllMode {
                    selectedNames = Set(candidateDatabases.map(\.name))
                }
                isLoading = false
            }
        }
    }

    private func saveSelection() {
        let candidateSet = Set(candidateDatabases.map(\.name))
        let finalVisible: [String]?
        if isShowAllMode || (selectedNames.intersection(candidateSet).count == candidateSet.count && !candidateSet.isEmpty) {
            finalVisible = nil
        } else {
            finalVisible = candidateDatabases.map(\.name).filter { selectedNames.contains($0) }
        }
        if let onSaveOverride {
            onSaveOverride(finalVisible, showSystemDatabases)
        } else {
            appState.updateVisibleDatabases(
                connectionID: connection.id,
                visibleDatabases: finalVisible,
                showSystemDatabases: showSystemDatabases
            )
        }
        dismiss()
    }
}
