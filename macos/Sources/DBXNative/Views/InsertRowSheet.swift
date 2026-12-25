import SwiftUI

/// 可视化新增行表单（按当前表结构动态生成输入字段）
struct InsertRowSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState

    @State private var fieldValues: [String: String] = [:]
    @State private var nullColumns: Set<String> = []

    private var canPrefillFromSelectedRow: Bool {
        guard let result = appState.queryResult,
              let rowIdx = appState.selectedRowIndex
        else { return false }
        return rowIdx >= 0 && rowIdx < result.rows.count
    }

    private func prefillFromSelectedRow() {
        guard let result = appState.queryResult,
              let rowIdx = appState.selectedRowIndex,
              rowIdx >= 0, rowIdx < result.rows.count
        else { return }
        let row = result.rows[rowIdx]
        let metaByName = Dictionary(
            appState.columns.map { ($0.name, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var nextValues: [String: String] = [:]
        var nextNulls: Set<String> = []
        for (colIdx, colName) in result.columns.enumerated() where colName != "__dbx_ctid" {
            if metaByName[colName]?.isAutoIncrement == true {
                continue
            }
            let coord = CellCoordinate(row: rowIdx, col: colIdx)
            let value: String?
            if appState.pendingEdits.keys.contains(coord) {
                value = appState.pendingEdits[coord] ?? nil
            } else {
                value = colIdx < row.count ? row[colIdx] : nil
            }
            if let value {
                nextValues[colName] = value
            } else if metaByName[colName]?.isNullable == true {
                nextNulls.insert(colName)
            }
        }
        fieldValues = nextValues
        nullColumns = nextNulls
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("新增行 — \(appState.selectedTable ?? "")", systemImage: "plus.square.on.square")
                    .font(.title3.weight(.semibold))
                Spacer()
                if canPrefillFromSelectedRow {
                    Button {
                        prefillFromSelectedRow()
                    } label: {
                        Label("从选中行预填", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("将当前选中行的字段值预填到表单（自动跳过自增主键）")
                }
            }
            .padding(18)

            if appState.columns.isEmpty {
                ContentUnavailableView("未获取到表结构", systemImage: "exclamationmark.triangle")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Form {
                    ForEach(appState.columns) { col in
                        let isMarkedNull = nullColumns.contains(col.name)
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 4) {
                                    if col.isPrimaryKey {
                                        Image(systemName: "key.fill")
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                    }
                                    Text(col.name)
                                        .font(.callout.monospaced().weight(.medium))
                                }
                                Text("\(col.dataType)\(col.isNullable ? "" : " · 非空")")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(width: 170, alignment: .leading)

                            TextField(
                                isMarkedNull ? "NULL" : (col.columnDefault.map { "默认：\($0)" } ?? (col.isNullable ? "留空将使用默认值" : "请输入")),
                                text: Binding(
                                    get: { isMarkedNull ? "" : (fieldValues[col.name] ?? "") },
                                    set: { newVal in
                                        nullColumns.remove(col.name)
                                        fieldValues[col.name] = newVal
                                    }
                                )
                            )
                            .textFieldStyle(.roundedBorder)
                            .font(.callout.monospaced())
                            .disabled(isMarkedNull)

                            if col.isNullable {
                                Toggle("NULL", isOn: Binding(
                                    get: { isMarkedNull },
                                    set: { on in
                                        if on {
                                            nullColumns.insert(col.name)
                                            fieldValues.removeValue(forKey: col.name)
                                        } else {
                                            nullColumns.remove(col.name)
                                        }
                                    }
                                ))
                                .toggleStyle(.button)
                                .controlSize(.small)
                                .font(.caption.monospaced())
                                .help("显式插入 SQL NULL")
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            }

            Divider()

            HStack {
                Text("留空跳过（用默认值）；勾选 NULL 显式插入 NULL")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("插入数据") {
                    Task {
                        await appState.insertRow(values: fieldValues, nullColumns: nullColumns)
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(width: 580, height: 480)
    }
}
