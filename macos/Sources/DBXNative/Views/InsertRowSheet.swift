import SwiftUI

/// 可视化新增行表单（按当前表结构动态生成输入字段）
struct InsertRowSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState

    @State private var fieldValues: [String: String] = [:]
    @State private var nullColumns: Set<String> = []
    @State private var expressionColumns: Set<String> = []
    @State private var explicitEmptyColumns: Set<String> = []
    @State private var submitError: String? = nil
    @State private var isSubmitting: Bool = false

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
        var nextEmpty: Set<String> = []
        for (colIdx, colName) in result.columns.enumerated() where colName != "__dbx_ctid" && colName != "__dbx_rowid" {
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
                if value.isEmpty { nextEmpty.insert(colName) }
            } else if metaByName[colName]?.isNullable == true {
                nextNulls.insert(colName)
            }
        }
        fieldValues = nextValues
        nullColumns = nextNulls
        expressionColumns = []
        explicitEmptyColumns = nextEmpty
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
                Divider()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(appState.columns) { col in
                            let isMarkedNull = nullColumns.contains(col.name)
                            let isExpr = expressionColumns.contains(col.name)
                            let isExplicitEmpty = explicitEmptyColumns.contains(col.name)
                            let placeholderText = isMarkedNull
                                ? "NULL"
                                : (isExpr
                                    ? "SQL 表达式，如 NOW() / DEFAULT"
                                    : (isExplicitEmpty
                                        ? "显式空字符串 \"\""
                                        : (col.columnDefault.map { "默认：\($0)" } ?? (col.isNullable ? "留空将使用默认值" : "请输入"))))
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 4) {
                                        if col.isPrimaryKey {
                                            Image(systemName: "key.fill")
                                                .font(.caption2)
                                                .foregroundStyle(.orange)
                                        }
                                        Text(col.name)
                                            .font(.callout.monospaced().weight(.medium))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    Text("\(col.dataType)\(col.isNullable ? "" : " · 非空")")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .frame(width: 170, alignment: .leading)

                                TextField(
                                    "",
                                    text: Binding(
                                        get: { isMarkedNull ? "" : (fieldValues[col.name] ?? "") },
                                        set: { newVal in
                                            nullColumns.remove(col.name)
                                            fieldValues[col.name] = newVal
                                            if !newVal.isEmpty {
                                                explicitEmptyColumns.remove(col.name)
                                            }
                                        }
                                    ),
                                    prompt: Text(placeholderText)
                                )
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .font(.callout.monospaced())
                                .disabled(isMarkedNull)

                                HStack(spacing: 4) {
                                    Toggle("SQL", isOn: Binding(
                                        get: { isExpr },
                                        set: { on in
                                            if on {
                                                expressionColumns.insert(col.name)
                                                nullColumns.remove(col.name)
                                                explicitEmptyColumns.remove(col.name)
                                            } else {
                                                expressionColumns.remove(col.name)
                                            }
                                        }
                                    ))
                                    .toggleStyle(.button)
                                    .controlSize(.small)
                                    .font(.caption2.monospaced())
                                    .help("作为原始 SQL 表达式插入（如 NOW()、UUID()、DEFAULT）")

                                    Toggle("\"\"", isOn: Binding(
                                        get: { isExplicitEmpty },
                                        set: { on in
                                            if on {
                                                explicitEmptyColumns.insert(col.name)
                                                nullColumns.remove(col.name)
                                                expressionColumns.remove(col.name)
                                                fieldValues[col.name] = ""
                                            } else {
                                                explicitEmptyColumns.remove(col.name)
                                            }
                                        }
                                    ))
                                    .toggleStyle(.button)
                                    .controlSize(.small)
                                    .font(.caption2.monospaced())
                                    .help("显式插入空字符串 ''（而非跳过使用默认值）")

                                    Toggle("NULL", isOn: Binding(
                                        get: { isMarkedNull },
                                        set: { on in
                                            if on {
                                                nullColumns.insert(col.name)
                                                expressionColumns.remove(col.name)
                                                explicitEmptyColumns.remove(col.name)
                                                fieldValues.removeValue(forKey: col.name)
                                            } else {
                                                nullColumns.remove(col.name)
                                            }
                                        }
                                    ))
                                    .toggleStyle(.button)
                                    .controlSize(.small)
                                    .font(.caption2.monospaced())
                                    .disabled(!col.isNullable)
                                    .opacity(col.isNullable ? 1 : 0.35)
                                    .help(col.isNullable ? "显式插入 SQL NULL" : "该列为非空约束，不允许 NULL")
                                }
                                .fixedSize()
                            }
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                            Divider()
                                .padding(.leading, 18)
                        }
                    }
                }
            }

            if let err = submitError ?? appState.errorMessage, !err.isEmpty {
                Divider()
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        submitError = nil
                        appState.errorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.red.opacity(0.08))
            }

            Divider()

            HStack {
                Text("留空使用默认值；支持切换 SQL 表达式、显式空串 \"\" 与 NULL")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("取消") {
                    submitError = nil
                    appState.errorMessage = nil
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(isSubmitting ? "正在插入…" : "插入数据") {
                    Task {
                        isSubmitting = true
                        submitError = nil
                        appState.errorMessage = nil
                        await appState.insertRow(
                            values: fieldValues,
                            nullColumns: nullColumns,
                            expressionColumns: expressionColumns,
                            explicitEmptyColumns: explicitEmptyColumns
                        )
                        isSubmitting = false
                        if let err = appState.errorMessage, !err.isEmpty {
                            submitError = err
                        } else {
                            dismiss()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isSubmitting)
            }
            .padding(14)
        }
        .frame(width: 580, height: 480)
        .onDisappear {
            if submitError != nil {
                appState.errorMessage = nil
            }
        }
    }
}
