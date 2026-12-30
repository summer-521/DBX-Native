import SwiftUI

struct VisualFilterBarView: View {
    @Binding var rules: [TableFilterRule]
    @Binding var logic: TableFilterLogic
    let columns: [ColumnMetadata]
    let fallbackColumnNames: [String]
    let engine: DatabaseEngine
    var onApply: (String) -> Void
    var onClear: () -> Void

    private var availableColumnNames: [String] {
        let names = columns.isEmpty ? fallbackColumnNames : columns.map(\.name)
        return names.filter { $0 != "__dbx_ctid" && $0 != "__dbx_rowid" }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label("可视化多条件筛选", systemImage: "line.3.horizontal.decrease.circle.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)

                Picker("", selection: $logic) {
                    ForEach(TableFilterLogic.allCases) { item in
                        Text(item.displayName).tag(item)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(width: 132)

                Button {
                    let defaultCol = availableColumnNames.first ?? ""
                    rules.append(TableFilterRule(column: defaultCol))
                } label: {
                    Label("添加条件", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .font(.system(size: 11.5))
                .disabled(availableColumnNames.isEmpty)

                Spacer()

                if !rules.isEmpty {
                    Button("清空") {
                        rules.removeAll()
                        onClear()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .font(.system(size: 11.5))
                }

                Button {
                    let sql = Self.buildWhereSQL(
                        rules: rules,
                        logic: logic,
                        columns: columns,
                        engine: engine
                    )
                    onApply(sql)
                } label: {
                    Label("应用筛选", systemImage: "checkmark")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .font(.system(size: 11.5))
            }

            if rules.isEmpty {
                Text("点击「添加条件」构建可视化 WHERE 筛选，支持多条件 AND / OR 组合。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 2)
            } else {
                VStack(spacing: 5) {
                    ForEach($rules) { $rule in
                        HStack(spacing: 6) {
                            Toggle("", isOn: $rule.isEnabled)
                                .toggleStyle(.checkbox)
                                .labelsHidden()

                            Picker("", selection: $rule.column) {
                                ForEach(availableColumnNames, id: \.self) { colName in
                                    Text(colName).tag(colName)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .controlSize(.small)
                            .frame(width: 155)

                            Picker("", selection: $rule.op) {
                                ForEach(TableFilterOperator.allCases) { op in
                                    Text(op.rawValue).tag(op)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .controlSize(.small)
                            .frame(width: 112)

                            if rule.op.needsValue {
                                TextField(
                                    rule.op == .inList || rule.op == .notInList
                                        ? "逗号分隔，例如 1, 2, 3"
                                        : (rule.op == .between ? "起始值" : "输入筛选值…"),
                                    text: $rule.value
                                )
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                                .font(.system(size: 11.5, design: .monospaced))
                                .onSubmit {
                                    let sql = Self.buildWhereSQL(
                                        rules: rules,
                                        logic: logic,
                                        columns: columns,
                                        engine: engine
                                    )
                                    onApply(sql)
                                }
                            }

                            if rule.op.needsSecondValue {
                                Text("AND")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                TextField("结束值", text: $rule.secondValue)
                                    .textFieldStyle(.roundedBorder)
                                    .controlSize(.small)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .onSubmit {
                                        let sql = Self.buildWhereSQL(
                                            rules: rules,
                                            logic: logic,
                                            columns: columns,
                                            engine: engine
                                        )
                                        onApply(sql)
                                    }
                            }

                            Spacer(minLength: 0)

                            Button {
                                rules.removeAll { $0.id == rule.id }
                            } label: {
                                Image(systemName: "minus.circle")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("移除此条件")
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))
        .onAppear {
            if rules.isEmpty, let first = availableColumnNames.first {
                rules = [TableFilterRule(column: first)]
            }
        }
    }

    // MARK: - SQL WHERE Builder

    static func buildWhereSQL(
        rules: [TableFilterRule],
        logic: TableFilterLogic,
        columns: [ColumnMetadata],
        engine: DatabaseEngine
    ) -> String {
        let colTypeMap = Dictionary(columns.map { ($0.name, $0.dataType.lowercased()) }, uniquingKeysWith: { first, _ in first })
        var clauses: [String] = []

        for rule in rules where rule.isEnabled {
            let colName = rule.column.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !colName.isEmpty else { continue }
            let colIdent = SQLBuilder.quoteIdent(colName, engine: engine)
            let dataType = colTypeMap[colName] ?? ""
            let isNumeric = isNumericType(dataType)

            switch rule.op {
            case .isNull:
                clauses.append("\(colIdent) IS NULL")
            case .isNotNull:
                clauses.append("\(colIdent) IS NOT NULL")
            case .equals, .notEquals, .greaterThan, .greaterOrEqual, .lessThan, .lessOrEqual:
                let raw = rule.value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty else { continue }
                let lit = formatScalar(raw, isNumeric: isNumeric, engine: engine)
                clauses.append("\(colIdent) \(rule.op.rawValue) \(lit)")
            case .contains:
                let raw = rule.value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty else { continue }
                let lit = quoteString("%\(raw)%", engine: engine)
                clauses.append(engine == .postgresql ? "\(colIdent)::text ILIKE \(lit)" : "\(colIdent) LIKE \(lit)")
            case .like, .notLike:
                let raw = rule.value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty else { continue }
                let lit = quoteString(raw, engine: engine)
                clauses.append("\(colIdent) \(rule.op.rawValue) \(lit)")
            case .inList, .notInList:
                let parts = rule.value
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                guard !parts.isEmpty else { continue }
                let formatted = parts.map { formatScalar($0, isNumeric: isNumeric, engine: engine) }
                clauses.append("\(colIdent) \(rule.op.rawValue) (\(formatted.joined(separator: ", ")))")
            case .between:
                let a = rule.value.trimmingCharacters(in: .whitespacesAndNewlines)
                let b = rule.secondValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !a.isEmpty && !b.isEmpty else { continue }
                let litA = formatScalar(a, isNumeric: isNumeric, engine: engine)
                let litB = formatScalar(b, isNumeric: isNumeric, engine: engine)
                clauses.append("\(colIdent) BETWEEN \(litA) AND \(litB)")
            }
        }

        return clauses.joined(separator: " \(logic.rawValue) ")
    }

    private static func isNumericType(_ dataType: String) -> Bool {
        dataType.contains("int")
            || dataType.contains("decimal")
            || dataType.contains("numeric")
            || dataType.contains("float")
            || dataType.contains("double")
            || dataType.contains("real")
            || dataType.contains("serial")
    }

    private static func formatScalar(_ raw: String, isNumeric: Bool, engine: DatabaseEngine) -> String {
        if isNumeric, Double(raw) != nil {
            return raw
        }
        return quoteString(raw, engine: engine)
    }

    private static func quoteString(_ raw: String, engine: DatabaseEngine) -> String {
        SQLBuilder.sqlLiteral(raw, engine: engine)
    }
}
