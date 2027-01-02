import SwiftUI

enum SQLParameterValueMode: String, CaseIterable, Identifiable, Sendable {
    case auto = "自动"
    case string = "文本"
    case raw = "原始 SQL"

    var id: String { rawValue }
}

struct SQLParameterEntry: Identifiable, Hashable {
    let id: String // parameter name
    let name: String
    var value: String
    var mode: SQLParameterValueMode = .auto
}

struct SQLParameterPromptRequest: Identifiable {
    let id = UUID()
    let rawSQL: String
    let isPostgreSQL: Bool
    let targetTabID: UUID?
    let parameterNames: [String]
}

enum SQLParameterExtractor {
    private struct Span {
        let range: Range<String.Index>
        let name: String
    }

    /// Extracts unique parameter names (`:name` and `${name}`) in order of appearance,
    /// ignoring string literals, quoted identifiers, comments, and PostgreSQL `::type` casts.
    static func extractNames(from sql: String, isPostgreSQL: Bool) -> [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for span in scanSpans(in: sql, isPostgreSQL: isPostgreSQL) {
            if seen.insert(span.name).inserted {
                ordered.append(span.name)
            }
        }
        return ordered
    }

    /// Substitutes all `:name` and `${name}` occurrences outside quotes/comments with formatted values.
    static func substitute(
        sql: String,
        entries: [SQLParameterEntry],
        isPostgreSQL: Bool
    ) -> String {
        let entryMap = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) })
        let spans = scanSpans(in: sql, isPostgreSQL: isPostgreSQL)
        guard !spans.isEmpty else { return sql }

        var result = ""
        var cursor = sql.startIndex
        for span in spans {
            result.append(contentsOf: sql[cursor..<span.range.lowerBound])
            if let entry = entryMap[span.name] {
                result.append(formatValue(entry.value, mode: entry.mode, isPG: isPostgreSQL))
            } else {
                result.append(contentsOf: sql[span.range])
            }
            cursor = span.range.upperBound
        }
        result.append(contentsOf: sql[cursor..<sql.endIndex])
        return result
    }

    private static func formatValue(_ raw: String, mode: SQLParameterValueMode, isPG: Bool) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch mode {
        case .raw:
            return raw
        case .string:
            return quoteString(raw, isPG: isPG)
        case .auto:
            if trimmed.uppercased() == "NULL" {
                return "NULL"
            }
            if trimmed.lowercased() == "true" || trimmed.lowercased() == "false" {
                return trimmed.uppercased()
            }
            if isSafeSQLNumberLiteral(trimmed) {
                return trimmed
            }
            return quoteString(raw, isPG: isPG)
        }
    }

    private static func isSafeSQLNumberLiteral(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        guard let num = Double(s), num.isFinite else { return false }
        // 拒绝带前导零的整数编码（如 "00123"），保留为字符串避免丢零；允许 "0"、"0.5"、"-0.5"
        let unsigned = (s.hasPrefix("+") || s.hasPrefix("-")) ? String(s.dropFirst()) : s
        if unsigned.count > 1 && unsigned.hasPrefix("0") && !unsigned.hasPrefix("0.") {
            return false
        }
        return true
    }

    private static func quoteString(_ raw: String, isPG: Bool) -> String {
        if isPG {
            let escaped = raw.replacingOccurrences(of: "\0", with: "").replacingOccurrences(of: "'", with: "''")
            return "'\(escaped)'"
        }
        let escaped = raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\0", with: "\\0")
            .replacingOccurrences(of: "'", with: "''")
        return "'\(escaped)'"
    }

    private static func matchDollarQuoteTag(in sql: String, from start: String.Index) -> String? {
        guard start < sql.endIndex, sql[start] == "$" else { return nil }
        let firstCharIdx = sql.index(after: start)
        guard firstCharIdx < sql.endIndex else { return nil }
        let firstChar = sql[firstCharIdx]
        if firstChar == "$" {
            return "$$"
        }
        // PostgreSQL dollar-quote tag 首字符只能是字母或下划线，不能以数字开头（避免把 $1$ 等误判）
        guard firstChar.isLetter || firstChar == "_" else { return nil }
        var j = sql.index(after: firstCharIdx)
        while j < sql.endIndex {
            let c = sql[j]
            if c == "$" {
                return String(sql[start...j])
            }
            if !(c.isLetter || c.isNumber || c == "_") {
                return nil
            }
            j = sql.index(after: j)
        }
        return nil
    }

    private static func scanSpans(in sql: String, isPostgreSQL: Bool) -> [Span] {
        var spans: [Span] = []
        var i = sql.startIndex
        let end = sql.endIndex

        var inSingleQuote = false
        var inDoubleQuote = false
        var inBacktick = false
        var inLineComment = false
        var inBlockComment = false
        var dollarQuoteTag: String? = nil
        var prevChar: Character? = nil

        while i < end {
            let ch = sql[i]
            let next = sql.index(after: i)

            if inLineComment {
                if ch == "\n" { inLineComment = false }
                prevChar = ch
                i = next
                continue
            }
            if inBlockComment {
                if ch == "*", next < end, sql[next] == "/" {
                    inBlockComment = false
                    prevChar = "/"
                    i = sql.index(after: next)
                } else {
                    prevChar = ch
                    i = next
                }
                continue
            }
            if let tag = dollarQuoteTag {
                if sql[i...].hasPrefix(tag) {
                    dollarQuoteTag = nil
                    prevChar = "$"
                    i = sql.index(i, offsetBy: tag.count)
                } else {
                    prevChar = ch
                    i = next
                }
                continue
            }
            if inSingleQuote {
                if !isPostgreSQL && ch == "\\", next < end {
                    prevChar = sql[next]
                    i = sql.index(after: next)
                    continue
                }
                if ch == "'" {
                    if next < end, sql[next] == "'" {
                        prevChar = "'"
                        i = sql.index(after: next)
                        continue
                    }
                    inSingleQuote = false
                }
                prevChar = ch
                i = next
                continue
            }
            if inDoubleQuote {
                if ch == "\"" {
                    if next < end, sql[next] == "\"" {
                        prevChar = "\""
                        i = sql.index(after: next)
                        continue
                    }
                    inDoubleQuote = false
                }
                prevChar = ch
                i = next
                continue
            }
            if inBacktick {
                if ch == "`" {
                    if next < end, sql[next] == "`" {
                        prevChar = "`"
                        i = sql.index(after: next)
                        continue
                    }
                    inBacktick = false
                }
                prevChar = ch
                i = next
                continue
            }

            // Comments
            if ch == "-", next < end, sql[next] == "-" {
                inLineComment = true
                prevChar = "-"
                i = sql.index(after: next)
                continue
            }
            if !isPostgreSQL && ch == "#" {
                inLineComment = true
                prevChar = ch
                i = next
                continue
            }
            if ch == "/", next < end, sql[next] == "*" {
                inBlockComment = true
                prevChar = "*"
                i = sql.index(after: next)
                continue
            }

            // Quotes
            if ch == "'" { inSingleQuote = true; prevChar = ch; i = next; continue }
            if ch == "\"" { inDoubleQuote = true; prevChar = ch; i = next; continue }
            if !isPostgreSQL && ch == "`" { inBacktick = true; prevChar = ch; i = next; continue }
            if isPostgreSQL && ch == "$", !(next < end && sql[next] == "{"), let tag = matchDollarQuoteTag(in: sql, from: i) {
                dollarQuoteTag = tag
                prevChar = "$"
                i = sql.index(i, offsetBy: tag.count)
                continue
            }

            // `${name}` placeholder
            if ch == "$", next < end, sql[next] == "{" {
                var j = sql.index(after: next)
                let nameStart = j
                while j < end, sql[j] != "}", sql[j] != "\n" {
                    j = sql.index(after: j)
                }
                if j < end, sql[j] == "}" {
                    let rawName = String(sql[nameStart..<j]).trimmingCharacters(in: .whitespaces)
                    if !rawName.isEmpty && rawName.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) {
                        let spanEnd = sql.index(after: j)
                        spans.append(Span(range: i..<spanEnd, name: rawName))
                        prevChar = "}"
                        i = spanEnd
                        continue
                    }
                }
            }

            // `:name` placeholder (ignore `::type` casts and `:=` assignment)
            if ch == ":", prevChar != ":", next < end {
                let first = sql[next]
                if first == ":" || first == "=" {
                    prevChar = first
                    i = sql.index(after: next)
                    continue
                }
                if first.isLetter || first == "_" {
                    var j = next
                    while j < end, sql[j].isLetter || sql[j].isNumber || sql[j] == "_" {
                        j = sql.index(after: j)
                    }
                    let name = String(sql[next..<j])
                    spans.append(Span(range: i..<j, name: name))
                    prevChar = sql[sql.index(before: j)]
                    i = j
                    continue
                }
            }

            prevChar = ch
            i = next
        }

        return spans
    }
}

struct SQLParameterPromptSheet: View {
    @Environment(\.dismiss) private var dismiss
    let request: SQLParameterPromptRequest
    let initialValues: [String: String]
    var onExecute: ([SQLParameterEntry], String) -> Void

    @State private var entries: [SQLParameterEntry] = []
    @FocusState private var focusedParamID: String?

    private var previewSQL: String {
        SQLParameterExtractor.substitute(
            sql: request.rawSQL,
            entries: entries,
            isPostgreSQL: request.isPostgreSQL
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "curlybraces.square.fill")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("绑定 SQL 参数")
                        .font(.headline)
                    Text("检测到 \(request.parameterNames.count) 个参数占位符（支持 :name 与 ${name}），已自动回填上次值。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach($entries) { $entry in
                            HStack(spacing: 10) {
                                Text(":\(entry.name)")
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 130, alignment: .trailing)

                                TextField("输入参数值（支持 NULL）", text: $entry.value)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12, design: .monospaced))
                                    .focused($focusedParamID, equals: entry.id)
                                    .onSubmit {
                                        if let idx = entries.firstIndex(where: { $0.id == entry.id }),
                                           idx + 1 < entries.count
                                        {
                                            focusedParamID = entries[idx + 1].id
                                        } else {
                                            executeNow()
                                        }
                                    }

                                let isNullVal = entry.value.trimmingCharacters(in: .whitespaces).uppercased() == "NULL"
                                Button {
                                    if isNullVal {
                                        entry.value = ""
                                    } else {
                                        entry.value = "NULL"
                                        entry.mode = .auto
                                    }
                                } label: {
                                    Text("NULL")
                                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(isNullVal ? Color.white : Color.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 3)
                                        .background(
                                            isNullVal ? Color.orange : Color.secondary.opacity(0.14),
                                            in: RoundedRectangle(cornerRadius: 4)
                                        )
                                }
                                .buttonStyle(.plain)
                                .help("快捷切换为 SQL NULL")

                                Picker("", selection: $entry.mode) {
                                    ForEach(SQLParameterValueMode.allCases) { mode in
                                        Text(mode.rawValue).tag(mode)
                                    }
                                }
                                .labelsHidden()
                                .frame(width: 90)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 200)

                Text("最终执行 SQL 预览")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                ScrollView {
                    Text(previewSQL)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(minHeight: 80, maxHeight: 130)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))
            }
            .padding(16)

            Divider()

            HStack {
                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button {
                    executeNow()
                } label: {
                    Label("代入并执行", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)
        }
        .frame(width: 580, height: 420)
        .onAppear {
            entries = request.parameterNames.map { name in
                SQLParameterEntry(
                    id: name,
                    name: name,
                    value: initialValues[name] ?? "",
                    mode: .auto
                )
            }
            focusedParamID = entries.first?.id
        }
    }

    private func executeNow() {
        let finalSQL = previewSQL
        dismiss()
        onExecute(entries, finalSQL)
    }
}
