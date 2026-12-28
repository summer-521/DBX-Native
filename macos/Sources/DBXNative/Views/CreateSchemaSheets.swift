import SwiftUI

/// 新建数据库向导
struct CreateDatabaseSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState
    let connection: ConnectionProfile

    @State private var dbName: String = ""
    @State private var charset: String = "utf8mb4"
    @State private var collation: String = "utf8mb4_general_ci"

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
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("创建数据库") {
                    Task {
                        await appState.createDatabase(
                            connection: connection,
                            name: dbName,
                            charset: charset,
                            collation: collation
                        )
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(dbName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(14)
        }
        .frame(width: 440, height: connection.engine == .postgresql ? 220 : 280)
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
