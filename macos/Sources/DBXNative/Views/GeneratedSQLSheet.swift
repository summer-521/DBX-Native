import AppKit
import SwiftUI

enum GeneratedSQLKind: String, CaseIterable, Identifiable {
    case selectWhereIn = "SELECT .. WHERE .. IN"
    case insert = "INSERT"
    case update = "UPDATE"
    case deleteByUniqueKey = "DELETE by Unique Key"

    var id: String { rawValue }
}

struct GeneratedSQLRequest: Identifiable {
    let id = UUID()
    let kind: GeneratedSQLKind
    let connectionTitle: String
    let engine: DatabaseEngine
    let database: String?
    let schema: String?
    let tableName: String
    let columns: [String]
    let columnTypes: [String]
    let primaryKeyColumns: [String]
    let rows: [[String?]]
}

struct GeneratedSQLSheet: View {
    @Environment(\.dismiss) private var dismiss
    let request: GeneratedSQLRequest

    @State private var useFullyQualifiedName: Bool = true
    @State private var compactSQL: Bool = false
    @State private var formatSQL: Bool = false
    @State private var copiedRecently: Bool = false

    private var generatedSQL: String {
        buildSQL()
    }

    var body: some View {
        VStack(spacing: 0) {
            // 顶部标题栏
            HStack {
                Spacer()
                Text("生成的 SQL (\(request.connectionTitle))")
                    .font(.headline)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(.bar)

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                Text("SQL 预览:")
                    .font(.callout.weight(.medium))

                ScrollView(.vertical) {
                    Text(highlightedSQL(generatedSQL))
                        .font(.system(size: 12.5, design: .monospaced))
                        .multilineTextAlignment(.leading)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .padding(12)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))

                GroupBox {
                    HStack(spacing: 24) {
                        Toggle("使用完全限定名称", isOn: $useFullyQualifiedName)
                            .toggleStyle(.checkbox)

                        Toggle("紧凑型 SQL", isOn: Binding(
                            get: { compactSQL },
                            set: { newVal in
                                compactSQL = newVal
                                if newVal { formatSQL = false }
                            }
                        ))
                        .toggleStyle(.checkbox)

                        Toggle("格式化 SQL", isOn: Binding(
                            get: { formatSQL },
                            set: { newVal in
                                formatSQL = newVal
                                if newVal { compactSQL = false }
                            }
                        ))
                        .toggleStyle(.checkbox)
                    }
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                    .padding(.horizontal, 4)
                }
            }
            .padding(18)

            Divider()

            HStack(spacing: 10) {
                Spacer()

                Button {
                    copyToPasteboard()
                } label: {
                    Text(copiedRecently ? "已复制" : "复制")
                        .frame(minWidth: 72)
                }
                .buttonStyle(.bordered)

                Button {
                    dismiss()
                } label: {
                    Text("关闭")
                        .frame(minWidth: 72)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(width: 660, height: 520)
    }

    private func copyToPasteboard() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(generatedSQL, forType: .string)
        copiedRecently = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            copiedRecently = false
        }
    }

    // MARK: - SQL 构造

    private static let reservedKeywords: Set<String> = [
        "select", "from", "where", "insert", "into", "values", "update", "set", "delete",
        "order", "group", "by", "having", "join", "on", "as", "and", "or", "not", "in", "is",
        "null", "true", "false", "key", "index", "table", "column", "user", "position", "desc",
        "asc", "limit", "offset", "default", "check", "constraint", "primary", "foreign"
    ]

    private func quoteIdent(_ ident: String) -> String {
        let isSimple = ident.range(of: #"^[a-zA-Z_][a-zA-Z0-9_]*$"#, options: .regularExpression) != nil
        let isReserved = Self.reservedKeywords.contains(ident.lowercased())
        let needsPGCaseQuote = request.engine == .postgresql && ident != ident.lowercased()

        if !isSimple || isReserved || needsPGCaseQuote {
            return SQLBuilder.quoteIdent(ident, engine: request.engine)
        }
        return ident
    }

    private func targetTableReference() -> String {
        let table = quoteIdent(request.tableName)
        guard useFullyQualifiedName else { return table }

        switch request.engine {
        case .postgresql:
            if let schema = request.schema, !schema.isEmpty {
                return "\(quoteIdent(schema)).\(table)"
            }
            return table
        case .sqlite:
            return table
        default:
            if let db = request.database, !db.isEmpty {
                return "\(quoteIdent(db)).\(table)"
            }
            return table
        }
    }

    private func formattedValue(at colIndex: Int, in row: [String?]) -> String {
        guard colIndex < row.count, let raw = row[colIndex] else {
            return "NULL"
        }

        let colType = colIndex < request.columnTypes.count ? request.columnTypes[colIndex].lowercased() : ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        let isNumericType = colType.contains("int")
            || colType.contains("decimal")
            || colType.contains("numeric")
            || colType.contains("float")
            || colType.contains("double")
            || colType.contains("real")
            || colType.contains("number")
            || colType.contains("bit")

        if isNumericType && !trimmed.isEmpty {
            let isCleanNumber = trimmed.range(of: #"^-?(0|[1-9][0-9]*)(\.[0-9]+)?$"#, options: .regularExpression) != nil
            if isCleanNumber {
                return trimmed
            }
        }

        if (colType == "bool" || colType == "boolean") && (trimmed.lowercased() == "true" || trimmed.lowercased() == "false") {
            return trimmed.lowercased()
        }

        return SQLBuilder.sqlLiteral(raw, engine: request.engine)
    }

    private var effectiveKeyIndices: [Int] {
        let pkIndices = request.primaryKeyColumns.compactMap { pk in
            request.columns.firstIndex(of: pk)
        }
        if !pkIndices.isEmpty {
            return pkIndices
        }
        return request.columns.isEmpty ? [] : [0]
    }

    private func buildSQL() -> String {
        guard !request.columns.isEmpty, !request.rows.isEmpty else {
            return "-- 无可用数据行"
        }

        let tableRef = targetTableReference()
        let keyIndices = effectiveKeyIndices
        let eqOp = (compactSQL || !formatSQL) ? "=" : " = "

        switch request.kind {
        case .selectWhereIn:
            let colList = request.columns.map { quoteIdent($0) }
            let colsText = formatSQL
                ? colList.map { "    \($0)" }.joined(separator: ",\n")
                : colList.joined(separator: ", ")

            if keyIndices.count == 1, let keyIdx = keyIndices.first {
                let keyCol = quoteIdent(request.columns[keyIdx])
                var seen = Set<String>()
                var orderedVals: [String] = []
                for row in request.rows {
                    let v = formattedValue(at: keyIdx, in: row)
                    if seen.insert(v).inserted {
                        orderedVals.append(v)
                    }
                }
                let whereClause: String
                if orderedVals == ["NULL"] {
                    whereClause = "\(keyCol) IS NULL"
                } else {
                    let nonNull = orderedVals.filter { $0 != "NULL" }
                    let inList = formatSQL
                        ? nonNull.map { "    \($0)" }.joined(separator: ",\n")
                        : nonNull.joined(separator: ", ")
                    let inExpr = formatSQL ? "\(keyCol) IN (\n\(inList)\n)" : "\(keyCol) IN (\(inList))"
                    if orderedVals.contains("NULL") {
                        whereClause = "(\(inExpr) OR \(keyCol) IS NULL)"
                    } else {
                        whereClause = inExpr
                    }
                }

                if compactSQL {
                    return "SELECT \(colsText) FROM \(tableRef) WHERE \(whereClause);"
                } else if formatSQL {
                    return "SELECT\n\(colsText)\nFROM \(tableRef)\nWHERE \(whereClause);"
                } else {
                    return "SELECT \(colsText)\nFROM \(tableRef)\nWHERE \(whereClause);"
                }
            } else {
                let keyColsTuple = "(\(keyIndices.map { quoteIdent(request.columns[$0]) }.joined(separator: ", ")))"
                let tuples = request.rows.map { row in
                    let vals = keyIndices.map { formattedValue(at: $0, in: row) }.joined(separator: ", ")
                    return "(\(vals))"
                }
                let whereClause = "\(keyColsTuple) IN (\(tuples.joined(separator: ", ")))"
                if compactSQL {
                    return "SELECT \(colsText) FROM \(tableRef) WHERE \(whereClause);"
                } else if formatSQL {
                    return "SELECT\n\(colsText)\nFROM \(tableRef)\nWHERE \(whereClause);"
                } else {
                    return "SELECT \(colsText)\nFROM \(tableRef)\nWHERE \(whereClause);"
                }
            }

        case .insert:
            let colNames = request.columns.map { quoteIdent($0) }
            let stmts: [String] = request.rows.map { row in
                let vals = (0..<request.columns.count).map { formattedValue(at: $0, in: row) }
                if compactSQL {
                    return "INSERT INTO \(tableRef) (\(colNames.joined(separator: ", "))) VALUES (\(vals.joined(separator: ", ")));"
                } else if formatSQL {
                    let colsBlock = colNames.map { "    \($0)" }.joined(separator: ",\n")
                    let valsBlock = vals.map { "    \($0)" }.joined(separator: ",\n")
                    return "INSERT INTO \(tableRef) (\n\(colsBlock)\n)\nVALUES (\n\(valsBlock)\n);"
                } else {
                    return "INSERT INTO \(tableRef)\n(\(colNames.joined(separator: ", ")))\nVALUES(\(vals.joined(separator: ", ")));"
                }
            }
            return stmts.joined(separator: compactSQL ? "\n" : "\n\n")

        case .update:
            let keySet = Set(keyIndices)
            let updateIndices = request.columns.indices.filter { !keySet.contains($0) }
            let effectiveUpdateIndices = updateIndices.isEmpty ? Array(request.columns.indices) : updateIndices

            let stmts: [String] = request.rows.map { row in
                let assignments = effectiveUpdateIndices.map { idx -> String in
                    "\(quoteIdent(request.columns[idx]))\(eqOp)\(formattedValue(at: idx, in: row))"
                }
                let whereTerms = keyIndices.map { idx -> String in
                    let col = quoteIdent(request.columns[idx])
                    let val = formattedValue(at: idx, in: row)
                    return val == "NULL" ? "\(col) IS NULL" : "\(col)\(eqOp)\(val)"
                }

                if compactSQL {
                    return "UPDATE \(tableRef) SET \(assignments.joined(separator: ", ")) WHERE \(whereTerms.joined(separator: " AND "));"
                } else if formatSQL {
                    let setBlock = assignments.map { "    \($0)" }.joined(separator: ",\n")
                    let whereBlock = whereTerms.joined(separator: "\n  AND ")
                    return "UPDATE \(tableRef)\nSET\n\(setBlock)\nWHERE \(whereBlock);"
                } else {
                    let setWrapped = wrapCommaSeparated(assignments, lineLimit: 72, indent: "    ")
                    return "UPDATE \(tableRef)\n  SET \(setWrapped)\n  WHERE \(whereTerms.joined(separator: " AND "));"
                }
            }
            return stmts.joined(separator: compactSQL ? "\n" : "\n\n")

        case .deleteByUniqueKey:
            let stmts: [String] = request.rows.map { row in
                let whereTerms = keyIndices.map { idx -> String in
                    let col = quoteIdent(request.columns[idx])
                    let val = formattedValue(at: idx, in: row)
                    return val == "NULL" ? "\(col) IS NULL" : "\(col)\(eqOp)\(val)"
                }
                if compactSQL {
                    return "DELETE FROM \(tableRef) WHERE \(whereTerms.joined(separator: " AND "));"
                } else if formatSQL {
                    return "DELETE FROM \(tableRef)\nWHERE \(whereTerms.joined(separator: "\n  AND "));"
                } else {
                    return "DELETE FROM \(tableRef)\n  WHERE \(whereTerms.joined(separator: " AND "));"
                }
            }
            return stmts.joined(separator: compactSQL ? "\n" : "\n\n")
        }
    }

    private func wrapCommaSeparated(_ items: [String], lineLimit: Int, indent: String) -> String {
        var lines: [String] = []
        var current = ""
        for (idx, item) in items.enumerated() {
            let suffix = idx < items.count - 1 ? ", " : ""
            let piece = item + suffix
            if current.isEmpty {
                current = piece
            } else if current.count + piece.count <= lineLimit {
                current += piece
            } else {
                lines.append(current)
                current = indent + piece
            }
        }
        if !current.isEmpty {
            lines.append(current)
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 简单高对比 SQL 语法高亮

    private static func adaptiveHighlightColor(
        light: (CGFloat, CGFloat, CGFloat),
        dark: (CGFloat, CGFloat, CGFloat)
    ) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let c = isDark ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1.0)
        })
    }

    private static let sqlKeywordColor = adaptiveHighlightColor(light: (0.45, 0.14, 0.56), dark: (0.82, 0.62, 1.0))
    private static let sqlStringColor = adaptiveHighlightColor(light: (0.08, 0.48, 0.24), dark: (0.52, 0.91, 0.62))
    private static let sqlNumberColor = adaptiveHighlightColor(light: (0.10, 0.36, 0.72), dark: (0.48, 0.76, 1.0))

    private static let sqlNumberRegex = try? NSRegularExpression(pattern: #"\b-?(0|[1-9][0-9]*)(\.[0-9]+)?\b"#, options: [])
    private static let sqlKeywordRegex = try? NSRegularExpression(pattern: #"\b(SELECT|FROM|WHERE|IN|AND|OR|IS|NULL|INSERT|INTO|VALUES|UPDATE|SET|DELETE|TRUE|FALSE)\b"#, options: [])
    private static let sqlStringRegex = try? NSRegularExpression(pattern: #"'([^']|'')*'"#, options: [])

    private func highlightedSQL(_ sql: String) -> AttributedString {
        var attr = AttributedString(sql)
        let nsSQL = sql as NSString
        let fullRange = NSRange(location: 0, length: nsSQL.length)

        func applyColor(_ regex: NSRegularExpression?, color: Color, bold: Bool = false) {
            guard let regex else { return }
            for match in regex.matches(in: sql, options: [], range: fullRange) {
                guard let swiftRange = Range(match.range, in: sql),
                      let attrStart = AttributedString.Index(swiftRange.lowerBound, within: attr),
                      let attrEnd = AttributedString.Index(swiftRange.upperBound, within: attr)
                else { continue }
                attr[attrStart..<attrEnd].foregroundColor = color
                if bold {
                    attr[attrStart..<attrEnd].font = .system(size: 12.5, weight: .semibold, design: .monospaced)
                }
            }
        }

        applyColor(Self.sqlNumberRegex, color: Self.sqlNumberColor)
        applyColor(Self.sqlKeywordRegex, color: Self.sqlKeywordColor, bold: true)
        applyColor(Self.sqlStringRegex, color: Self.sqlStringColor)
        return attr
    }
}
