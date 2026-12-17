import AppKit
import SwiftUI

/// 表结构与索引视图（支持新增列、删除列、查看索引）
struct TableStructureView: View {
    @Bindable var appState: AppState
    @State private var showAddColumnSheet: Bool = false
    @State private var newColName: String = ""
    @State private var newColType: String = "VARCHAR(255)"
    @State private var newColNullable: Bool = true
    @State private var newColDefault: String = ""
    @State private var newColComment: String = ""
    @State private var selectedColumnID: String?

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
                        newColType = "VARCHAR(255)"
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
                            Task { await appState.dropColumn(name: name) }
                        }
                    }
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
        VStack(spacing: 0) {
            HStack {
                Label("新增数据列", systemImage: "plus.rectangle")
                    .font(.title3.weight(.semibold))
                Spacer()
            }
            .padding(18)

            Form {
                TextField("列名", text: $newColName, prompt: Text("例如：remark"))
                TextField("数据类型", text: $newColType, prompt: Text("例如：VARCHAR(255) / INT / TIMESTAMP"))
                Toggle("允许为 NULL", isOn: $newColNullable)
                TextField("默认值（可选）", text: $newColDefault, prompt: Text("例如：'' 或 0"))
                TextField("注释（可选）", text: $newColComment)
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                Button("取消") { showAddColumnSheet = false }
                    .keyboardShortcut(.cancelAction)
                Button("执行 ALTER TABLE") {
                    Task {
                        await appState.addColumn(
                            name: newColName,
                            dataType: newColType,
                            isNullable: newColNullable,
                            defaultValue: newColDefault,
                            comment: newColComment
                        )
                        showAddColumnSheet = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(newColName.trimmingCharacters(in: .whitespaces).isEmpty || newColType.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(14)
        }
        .frame(width: 440, height: 320)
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
