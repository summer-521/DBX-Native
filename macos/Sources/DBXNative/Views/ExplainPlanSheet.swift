import SwiftUI

struct ExplainPlanStep: Identifiable {
    enum Severity {
        case good
        case info
        case warning
        case critical

        var color: Color {
            switch self {
            case .good: .green
            case .info: .blue
            case .warning: .orange
            case .critical: .red
            }
        }
    }

    let id = UUID()
    let title: String
    let accessType: String
    let keyUsed: String
    let estimatedRows: Int64
    let extraNotes: [String]
    let severity: Severity
    let rawDetail: String
}

struct ExplainPlanSheet: View {
    @Environment(\.dismiss) private var dismiss
    let result: QueryResultSet
    let isPostgreSQL: Bool
    private let steps: [ExplainPlanStep]
    private let maxRows: Int64
    private let warningCount: Int

    init(result: QueryResultSet, isPostgreSQL: Bool) {
        self.result = result
        self.isPostgreSQL = isPostgreSQL
        let parsed = isPostgreSQL
            ? Self.parsePostgreSQLExplain(result: result)
            : Self.parseMySQLExplain(result: result)
        self.steps = parsed
        self.maxRows = max(1, parsed.map(\.estimatedRows).max() ?? 1)
        self.warningCount = parsed.filter { $0.severity == .warning || $0.severity == .critical }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "bolt.horizontal.circle.fill")
                    .font(.title3)
                    .foregroundStyle(warningCount > 0 ? .orange : .green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("可视化执行计划解读 (EXPLAIN)")
                        .font(.headline)
                    Text(
                        warningCount > 0
                            ? "共 \(steps.count) 个执行节点 · 发现 \(warningCount) 处潜在性能风险（建议关注红色/橙色项）"
                            : "共 \(steps.count) 个执行节点 · 未发现明显全表扫描或临时排序告警"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(steps.enumerated()), id: \.element.id) { idx, step in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Text("#\(idx + 1)")
                                    .font(.system(size: 11, weight: .bold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(step.severity.color, in: RoundedRectangle(cornerRadius: 4))

                                Text(step.title)
                                    .font(.system(size: 13, weight: .semibold, design: .monospaced))

                                Text(step.accessType)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(step.severity.color)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(step.severity.color.opacity(0.14), in: Capsule())

                                if !step.keyUsed.isEmpty {
                                    Label(step.keyUsed, systemImage: "key.fill")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }

                                Spacer()

                                Text("预估扫描 \(step.estimatedRows) 行")
                                    .font(.system(size: 11.5).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }

                            // Estimated rows proportion bar
                            GeometryReader { geo in
                                let ratio = min(1.0, max(0.03, Double(step.estimatedRows) / Double(maxRows)))
                                ZStack(alignment: .leading) {
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(Color.secondary.opacity(0.12))
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(step.severity.color.opacity(0.75))
                                        .frame(width: geo.size.width * ratio)
                                }
                            }
                            .frame(height: 6)

                            if !step.extraNotes.isEmpty {
                                HStack(spacing: 6) {
                                    ForEach(step.extraNotes, id: \.self) { note in
                                        let isBad = note.localizedCaseInsensitiveContains("filesort")
                                            || note.localizedCaseInsensitiveContains("temporary")
                                            || note.localizedCaseInsensitiveContains("全表扫描")
                                        Text(note)
                                            .font(.system(size: 11))
                                            .foregroundStyle(isBad ? Color.red : Color.secondary)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(
                                                (isBad ? Color.red.opacity(0.12) : Color.secondary.opacity(0.1)),
                                                in: RoundedRectangle(cornerRadius: 4)
                                            )
                                    }
                                }
                            }

                            if !step.rawDetail.isEmpty {
                                Text(step.rawDetail)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(12)
                        .background(Color(nsColor: .controlBackgroundColor).opacity(0.7), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(step.severity == .critical ? Color.red.opacity(0.35) : Color.secondary.opacity(0.18), lineWidth: 1)
                        )
                    }
                }
                .padding(16)
            }

            Divider()

            HStack {
                HStack(spacing: 12) {
                    legendDot(.green, "高效索引")
                    legendDot(.blue, "常规范围/连接")
                    legendDot(.orange, "索引扫描/排序告警")
                    legendDot(.red, "全表扫描风险")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                Spacer()
                Button("关闭") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .frame(minWidth: 680, idealWidth: 760, minHeight: 420, idealHeight: 520)
    }

    private func legendDot(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label)
        }
    }

    private static func parseMySQLExplain(result: QueryResultSet) -> [ExplainPlanStep] {
        let colMap = Dictionary(result.columns.enumerated().map { ($0.element.lowercased(), $0.offset) }, uniquingKeysWith: { first, _ in first })
        return result.rows.map { row in
            func val(_ key: String) -> String {
                guard let idx = colMap[key], idx < row.count else { return "" }
                return row[idx] ?? ""
            }
            let table = val("table").isEmpty ? "(派生/常量)" : val("table")
            let typeStr = val("type")
            let keyUsed = val("key")
            let rows = Int64(val("rows")) ?? 0
            let extra = val("extra")
            let selectType = val("select_type")

            var notes: [String] = []
            if typeStr.uppercased() == "ALL" {
                notes.append("全表扫描（建议检查 WHERE 索引）")
            }
            for part in extra.components(separatedBy: ";").map({ $0.trimmingCharacters(in: .whitespaces) }).filter({ !$0.isEmpty }) {
                notes.append(part)
            }

            let severity: ExplainPlanStep.Severity
            switch typeStr.lowercased() {
            case "all":
                severity = .critical
            case "index":
                severity = .warning
            case "const", "eq_ref", "system":
                severity = .good
            case "ref", "range", "ref_or_null":
                severity = extra.localizedCaseInsensitiveContains("filesort") || extra.localizedCaseInsensitiveContains("temporary")
                    ? .warning : .info
            default:
                severity = extra.localizedCaseInsensitiveContains("filesort") || extra.localizedCaseInsensitiveContains("temporary")
                    ? .warning : .info
            }

            let detail = "select_type=\(selectType) · possible_keys=\(val("possible_keys").isEmpty ? "NULL" : val("possible_keys")) · filtered=\(val("filtered"))%"
            return ExplainPlanStep(
                title: table,
                accessType: typeStr.isEmpty ? "PLAN" : typeStr,
                keyUsed: keyUsed,
                estimatedRows: rows,
                extraNotes: notes,
                severity: severity,
                rawDetail: detail
            )
        }
    }

    private static func parsePostgreSQLExplain(result: QueryResultSet) -> [ExplainPlanStep] {
        let rowsRegex = try? NSRegularExpression(pattern: #"rows=(\d+)"#)
        return result.rows.compactMap { row in
            let line = row.first.flatMap { $0 } ?? ""
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }

            var estRows: Int64 = 0
            if let regex = rowsRegex,
               let match = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length)),
               match.numberOfRanges >= 2 {
                let s = (trimmed as NSString).substring(with: match.range(at: 1))
                estRows = Int64(s) ?? 0
            }

            let isSeqScan = trimmed.contains("Seq Scan")
            let isIndexScan = trimmed.contains("Index Scan") || trimmed.contains("Index Only Scan") || trimmed.contains("Bitmap Index Scan")
            let isSort = trimmed.contains("Sort")
            let severity: ExplainPlanStep.Severity = isSeqScan ? .critical : (isIndexScan ? .good : (isSort ? .warning : .info))
            let access = isSeqScan ? "Seq Scan" : (isIndexScan ? "Index Scan" : (isSort ? "Sort" : "Node"))
            var notes: [String] = []
            if isSeqScan { notes.append("全表顺序扫描 (Seq Scan)") }
            if isSort { notes.append("存在排序节点 (Sort)") }

            return ExplainPlanStep(
                title: trimmed.components(separatedBy: "(").first?.trimmingCharacters(in: .whitespaces) ?? trimmed,
                accessType: access,
                keyUsed: "",
                estimatedRows: estRows,
                extraNotes: notes,
                severity: severity,
                rawDetail: trimmed
            )
        }
    }

    static func looksLikeExplainResult(_ result: QueryResultSet) -> Bool {
        let lowerCols = Set(result.columns.map { $0.lowercased() })
        if lowerCols.contains("select_type") && lowerCols.contains("type") && lowerCols.contains("rows") {
            return true
        }
        if result.columns.count == 1 && result.columns[0].uppercased() == "QUERY PLAN" {
            return true
        }
        return false
    }
}
