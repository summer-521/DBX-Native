import AppKit
import SwiftUI

/// 表结构与索引视图（支持新增列、删除列、查看索引）
struct TableStructureView: View {
    @Bindable var appState: AppState
    @State private var showAddColumnSheet: Bool = false
    @State private var newColName: String = ""
    @State private var newColBaseType: String = "varchar"
    @State private var newColLength: String = "255"
    @State private var newColDecimals: String = ""
    @State private var newColUnsigned: Bool = false
    @State private var newColCustomType: String = ""
    @State private var newColNullable: Bool = true
    @State private var newColDefault: String = ""
    @State private var newColComment: String = ""
    @State private var selectedColumnID: String?
    @State private var pendingDropColumnName: String? = nil

    private static let customTypeTag = "__custom__"

    private var isPostgreSQL: Bool {
        guard let connID = appState.activeTab?.connectionID ?? appState.selectedProfileID else { return false }
        return appState.isPostgreSQL(connectionID: connID)
    }

    private var isSQLite: Bool {
        guard let connID = appState.activeTab?.connectionID ?? appState.selectedProfileID else { return false }
        return appState.isSQLite(connectionID: connID)
    }

    private var presetTypes: [String] {
        if isSQLite {
            return ["INTEGER", "TEXT", "REAL", "BLOB", "NUMERIC", "BOOLEAN", "DATETIME", "DATE"]
        }
        if isPostgreSQL {
            return [
                "varchar", "text", "char",
                "bigint", "integer", "smallint", "serial", "bigserial",
                "numeric", "real", "double precision",
                "boolean", "timestamp", "timestamptz", "date", "time",
                "jsonb", "json", "uuid", "bytea",
            ]
        }
        return [
            "varchar", "text", "char", "mediumtext", "longtext",
            "bigint", "int", "smallint", "tinyint",
            "decimal", "double", "float",
            "datetime", "timestamp", "date", "time",
            "json", "boolean", "blob",
        ]
    }

    private var resolvedSQLType: String {
        if newColBaseType == Self.customTypeTag {
            return newColCustomType.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let spec = SQLTypeSpec.spec(for: newColBaseType)
        let len = spec.supportsLength ? newColLength.trimmingCharacters(in: .whitespaces) : ""
        let dec = spec.supportsDecimals ? newColDecimals.trimmingCharacters(in: .whitespaces) : ""
        var result = newColBaseType
        if !len.isEmpty && !result.contains("(") {
            result += dec.isEmpty ? "(\(len))" : "(\(len),\(dec))"
        }
        if !isPostgreSQL && newColUnsigned && spec.supportsUnsigned {
            result += " UNSIGNED"
        }
        return result
    }

    private func applyNewColTypeChange(_ nextType: String) {
        newColBaseType = nextType
        guard nextType != Self.customTypeTag else { return }
        let spec = SQLTypeSpec.spec(for: nextType)
        newColLength = spec.defaultLength
        newColDecimals = spec.defaultDecimals
        if !spec.supportsUnsigned {
            newColUnsigned = false
        }
    }

    var body: some View {
        VSplitView {
            // 上半区：字段列表
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Label("字段结构（\(appState.columns.count)）", systemImage: "list.bullet.rectangle")
                        .font(.callout.weight(.semibold))
                    Spacer()
                    Button {
                        newColName = ""
                        applyNewColTypeChange("varchar")
                        newColCustomType = ""
                        newColNullable = true
                        newColDefault = ""
                        newColComment = ""
                        showAddColumnSheet = true
                    } label: {
                        Label("新增列", systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        if let tab = appState.activeTab,
                           let tableName = tab.tableName,
                           let profile = appState.profile(for: tab.connectionID)
                        {
                            Task {
                                await appState.openEditTableDesigner(
                                    connection: profile,
                                    database: tab.database,
                                    schema: tab.schema,
                                    tableName: tableName
                                )
                            }
                        }
                    } label: {
                        Label("设计表", systemImage: "square.and.pencil")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(appState.activeTab?.tableName == nil)
                    .help("在表设计器中编辑字段、索引与外键")

                    Button {
                        Task { await appState.refreshCurrentTableStructure() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("刷新表结构与索引")
                }
                .padding(.horizontal, 12)
                .frame(height: 36)
                .background(.bar)

                Divider()

                Table(appState.columns, selection: $selectedColumnID) {
                    TableColumn("列名") { col in
                        HStack(spacing: 6) {
                            if col.isPrimaryKey {
                                Image(systemName: "key.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                            Text(col.name)
                                .font(.callout.monospaced().weight(.medium))
                        }
                    }
                    .width(min: 140, ideal: 200)

                    TableColumn("数据类型") { col in
                        Text(col.dataType)
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 110, ideal: 150)

                    TableColumn("可为空") { col in
                        Text(col.isNullable ? "是" : "否")
                            .font(.callout)
                            .foregroundStyle(col.isNullable ? Color.secondary : Color.orange)
                    }
                    .width(min: 55, ideal: 68, max: 80)

                    TableColumn("默认值") { col in
                        Text(col.columnDefault ?? "")
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 90, ideal: 140)

                    TableColumn("注释") { col in
                        Text(col.comment ?? "")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .width(min: 120, ideal: 220)
                }
                .tableStyle(.inset(alternatesRowBackgrounds: true))
                .contextMenu(forSelectionType: ColumnMetadata.ID.self) { ids in
                    if let name = ids.first {
                        Button("复制列名") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(name, forType: .string)
                        }
                        Divider()
                        Button("删除列「\(name)」", role: .destructive) {
                            pendingDropColumnName = name
                        }
                        .disabled(appState.activeTab.map { appState.isReadOnlyConnection($0.connectionID) } ?? false)
                    }
                }
                .alert(
                    "确认删除列？",
                    isPresented: Binding(
                        get: { pendingDropColumnName != nil },
                        set: { if !$0 { pendingDropColumnName = nil } }
                    ),
                    presenting: pendingDropColumnName
                ) { colName in
                    Button("取消", role: .cancel) {
                        pendingDropColumnName = nil
                    }
                    Button("确认删除列 (DROP COLUMN)", role: .destructive) {
                        pendingDropColumnName = nil
                        Task { await appState.dropColumn(name: colName) }
                    }
                } message: { colName in
                    Text("将从表「\(appState.activeTab?.tableName ?? "")」中永久删除列「\(colName)」及其全部数据，此操作不可撤销。")
                }
            }
            .frame(minHeight: 200)

            // 下半区：索引列表
            VStack(spacing: 0) {
                HStack {
                    Label("索引（\(appState.activeTab?.indexes.count ?? 0)）", systemImage: "bolt.shield")
                        .font(.callout.weight(.semibold))
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.bar)

                Divider()

                let indexes = appState.activeTab?.indexes ?? []
                if indexes.isEmpty {
                    ContentUnavailableView("暂无索引信息", systemImage: "magnifyingglass")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Table(indexes) {
                        TableColumn("索引名") { idx in
                            HStack(spacing: 6) {
                                if idx.isPrimary {
                                    Text("PK")
                                        .font(.caption2.weight(.bold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(.orange.opacity(0.18), in: Capsule())
                                        .foregroundStyle(.orange)
                                } else if idx.isUnique {
                                    Text("UNIQUE")
                                        .font(.caption2.weight(.bold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(.blue.opacity(0.16), in: Capsule())
                                        .foregroundStyle(.blue)
                                }
                                Text(idx.name)
                                    .font(.callout.monospaced())
                            }
                        }
                        .width(min: 160, ideal: 220)

                        TableColumn("包含字段") { idx in
                            Text(idx.columns.joined(separator: ", "))
                                .font(.callout.monospaced())
                        }
                        .width(min: 180, ideal: 280)

                        TableColumn("索引类型") { idx in
                            Text(idx.indexType ?? "")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        .width(min: 80, ideal: 110)
                    }
                    .tableStyle(.inset(alternatesRowBackgrounds: true))
                }
            }
            .frame(minHeight: 130, idealHeight: 180)
        }
        .sheet(isPresented: $showAddColumnSheet) {
            addColumnSheet
        }
    }

    private var addColumnSheet: some View {
        let isCustom = newColBaseType == Self.customTypeTag
        let spec = SQLTypeSpec.spec(for: newColBaseType)

        return VStack(spacing: 0) {
            HStack {
                Label("新增数据列", systemImage: "plus.rectangle")
                    .font(.title3.weight(.semibold))
                Spacer()
                if !resolvedSQLType.isEmpty {
                    Text(resolvedSQLType)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                }
            }
            .padding(18)

            Form {
                TextField("列名", text: $newColName, prompt: Text("例如：remark"))

                Picker("数据类型", selection: Binding(
                    get: { newColBaseType },
                    set: { applyNewColTypeChange($0) }
                )) {
                    ForEach(presetTypes, id: \.self) { t in
                        Text(t).tag(t)
                    }
                    Divider()
                    Text("自定义类型…").tag(Self.customTypeTag)
                }

                if isCustom {
                    TextField("自定义 SQL 类型", text: $newColCustomType, prompt: Text("例如：ENUM('a','b') / VARCHAR(64)"))
                } else {
                    if spec.supportsLength {
                        HStack(spacing: 10) {
                            TextField("长度", text: $newColLength, prompt: Text(spec.defaultLength.isEmpty ? "可选" : spec.defaultLength))
                            if spec.supportsDecimals {
                                TextField("小数位", text: $newColDecimals, prompt: Text(spec.defaultDecimals.isEmpty ? "可选" : spec.defaultDecimals))
                            }
                        }
                    }
                    if !isPostgreSQL && !isSQLite && spec.supportsUnsigned {
                        Toggle("无符号 (UNSIGNED)", isOn: $newColUnsigned)
                    }
                }

                Toggle("允许为 NULL", isOn: $newColNullable)
                TextField("默认值（可选）", text: $newColDefault, prompt: Text("例如：'' 或 0"))
                if !isSQLite {
                    TextField("注释（可选）", text: $newColComment)
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                Button("取消") { showAddColumnSheet = false }
                    .keyboardShortcut(.cancelAction)
                Button("执行 ALTER TABLE") {
                    let finalType = resolvedSQLType
                    Task {
                        await appState.addColumn(
                            name: newColName,
                            dataType: finalType,
                            isNullable: newColNullable,
                            defaultValue: newColDefault,
                            comment: newColComment
                        )
                        if appState.errorMessage == nil {
                            showAddColumnSheet = false
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(newColName.trimmingCharacters(in: .whitespaces).isEmpty || resolvedSQLType.isEmpty)
            }
            .padding(14)
        }
        .frame(width: 460, height: 390)
    }
}

/// 建表 DDL 视图
struct TableDDLView: View {
    @Bindable var appState: AppState

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("建表语句 (DDL)", systemImage: "doc.plaintext")
                    .font(.callout.weight(.semibold))
                Spacer()
                Button {
                    let ddl = appState.activeTab?.tableDDL ?? ""
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(ddl, forType: .string)
                    appState.statusMessage = "已复制 DDL 建表语句"
                } label: {
                    Label("复制 DDL", systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled((appState.activeTab?.tableDDL ?? "").isEmpty)
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(.bar)

            Divider()

            ScrollView {
                Text((appState.activeTab?.tableDDL ?? "").isEmpty ? "正在加载 DDL…" : (appState.activeTab?.tableDDL ?? ""))
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
    }
}
