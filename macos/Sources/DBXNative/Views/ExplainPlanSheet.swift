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
    var actualRows: Int64? = nil
    var actualTimeMs: Double? = nil
    var loops: Int64? = nil
    var costSummary: String? = nil
    let extraNotes: [String]
    let severity: Severity
    let rawDetail: String
    var depth: Int = 0

    var displayRowMetric: Int64 {
        actualRows ?? estimatedRows
    }
}

struct ExplainPlanSheet: View {
    @Environment(\.dismiss) private var dismiss
    let result: QueryResultSet
    let isPostgreSQL: Bool
    private let steps: [ExplainPlanStep]
    private let maxRows: Int64
    private let warningCount: Int
    private let summaryMetrics: [String]

    init(result: QueryResultSet, isPostgreSQL: Bool) {
        self.result = result
        self.isPostgreSQL = isPostgreSQL
        let parsed: (steps: [ExplainPlanStep], summary: [String])
        if Self.isSQLiteExplainResult(result) {
            parsed = Self.parseSQLiteExplain(result: result)
        } else if isPostgreSQL {
            parsed = Self.parsePostgreSQLExplain(result: result)
        } else {
            parsed = Self.parseMySQLExplain(result: result)
        }
        self.steps = parsed.steps
        self.summaryMetrics = parsed.summary
        self.maxRows = max(1, parsed.steps.map(\.displayRowMetric).max() ?? 1)
        self.warningCount = parsed.steps.filter { $0.severity == .warning || $0.severity == .critical }.count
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
                if !summaryMetrics.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(summaryMetrics, id: \.self) { metric in
                            Text(metric)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.secondary.opacity(0.12), in: Capsule())
                        }
                    }
                }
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
                                    .lineLimit(1)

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
                                        .lineLimit(1)
                                }

                                Spacer()

                                HStack(spacing: 8) {
                                    if let ms = step.actualTimeMs {
                                        let timeColor: Color = ms >= 1_000 ? .red : (ms >= 100 ? .orange : .green)
                                        Text(String(format: "实际 %.2f ms", ms))
                                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                            .foregroundStyle(timeColor)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(timeColor.opacity(0.12), in: Capsule())
                                    }

                                    if let actual = step.actualRows {
                                        let loopText = (step.loops ?? 1) > 1 ? " ×\(step.loops!)" : ""
                                        Text("实际 \(actual) 行\(loopText) / 预估 \(step.estimatedRows)")
                                            .font(.system(size: 11.5).monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    } else {
                                        Text("预估扫描 \(step.estimatedRows) 行")
                                            .font(.system(size: 11.5).monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }

                            // Rows proportion bar
                            GeometryReader { geo in
                                let ratio = min(1.0, max(0.03, Double(step.displayRowMetric) / Double(maxRows)))
                                ZStack(alignment: .leading) {
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(Color.secondary.opacity(0.12))
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(step.severity.color.opacity(0.75))
                                        .frame(width: geo.size.width * ratio)
                                }
                            }
                            .frame(height: 6)

                            if !step.extraNotes.isEmpty || step.costSummary != nil {
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 6) {
                                        if let cost = step.costSummary {
                                            Text("cost=\(cost)")
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                                .padding(.horizontal, 7)
                                                .padding(.vertical, 2)
                                                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 4))
                                        }
                                        ForEach(step.extraNotes, id: \.self) { note in
                                            let isBad = note.localizedCaseInsensitiveContains("filesort")
                                                || note.localizedCaseInsensitiveContains("temporary")
                                                || note.localizedCaseInsensitiveContains("全表扫描")
                                                || note.localizedCaseInsensitiveContains("偏差较大")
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
                        .padding(.leading, CGFloat(min(step.depth, 8)) * 18)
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
        .frame(minWidth: 700, idealWidth: 820, minHeight: 440, idealHeight: 540)
    }

    private func legendDot(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label)
        }
    }

    // MARK: - MySQL (Tabular / FORMAT=TREE / EXPLAIN ANALYZE / FORMAT=JSON)

    private static func parseMySQLExplain(result: QueryResultSet) -> (steps: [ExplainPlanStep], summary: [String]) {
        // MySQL 8 FORMAT=TREE / EXPLAIN ANALYZE / FORMAT=JSON 返回单列 "EXPLAIN"
        if result.columns.count == 1 && result.columns[0].uppercased() == "EXPLAIN" {
            let fullText = result.rows.compactMap { $0.first.flatMap { $0 } }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if fullText.hasPrefix("{") {
                return parseMySQLJSONExplain(fullText)
            }
            return parseMySQLTreeExplain(fullText)
        }

        let colMap = Dictionary(result.columns.enumerated().map { ($0.element.lowercased(), $0.offset) }, uniquingKeysWith: { first, _ in first })
        let steps: [ExplainPlanStep] = result.rows.map { row in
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
        return (steps, [])
    }

    private static func parseMySQLTreeExplain(_ text: String) -> (steps: [ExplainPlanStep], summary: [String]) {
        let costRegex = try? NSRegularExpression(pattern: #"cost=([0-9.]+(?:\.\.[0-9.]+)?)"#)
        let estRowsRegex = try? NSRegularExpression(pattern: #"\((?:[^)]*?)rows=([0-9.eE+]+)"#)
        let actualRegex = try? NSRegularExpression(pattern: #"\(actual time=([0-9.]+)\.\.([0-9.]+)\s+rows=(\d+)\s+loops=(\d+)\)"#)
        let usingIndexRegex = try? NSRegularExpression(pattern: #"using\s+([A-Za-z0-9_]+)"#, options: [.caseInsensitive])

        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        var steps: [ExplainPlanStep] = []
        for line in lines {
            let cleaned = line.hasPrefix("->") ? String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces) : line
            let ns = cleaned as NSString
            let fullRange = NSRange(location: 0, length: ns.length)

            let costSummary: String? = costRegex?.firstMatch(in: cleaned, range: fullRange).flatMap { m in
                m.numberOfRanges >= 2 ? ns.substring(with: m.range(at: 1)) : nil
            }
            let estRows: Int64 = estRowsRegex?.firstMatch(in: cleaned, range: fullRange).flatMap { m in
                guard m.numberOfRanges >= 2 else { return nil }
                return Double(ns.substring(with: m.range(at: 1))).map { Int64($0.rounded()) }
            } ?? 0

            var actualTimeMs: Double? = nil
            var actualRows: Int64? = nil
            var loops: Int64? = nil
            if let m = actualRegex?.firstMatch(in: cleaned, range: fullRange), m.numberOfRanges >= 5 {
                actualTimeMs = Double(ns.substring(with: m.range(at: 2)))
                actualRows = Int64(ns.substring(with: m.range(at: 3)))
                loops = Int64(ns.substring(with: m.range(at: 4)))
            }

            let keyUsed = usingIndexRegex?.firstMatch(in: cleaned, range: fullRange).flatMap { m in
                m.numberOfRanges >= 2 ? ns.substring(with: m.range(at: 1)) : nil
            } ?? ""

            let lower = cleaned.lowercased()
            let isTableScan = lower.contains("table scan")
            let isIndexLookup = lower.contains("single-row index lookup") || lower.contains("index lookup") || lower.contains("covering index")
            let isIndexRange = lower.contains("index range scan") || lower.contains("index scan")
            let isSortOrTemp = lower.contains("sort:") || lower.contains("temporary") || lower.contains("filesort")

            let severity: ExplainPlanStep.Severity
            let accessType: String
            var notes: [String] = []
            if isTableScan {
                severity = .critical
                accessType = "Table Scan"
                notes.append("全表扫描（建议检查 WHERE 索引）")
            } else if isIndexLookup {
                severity = .good
                accessType = lower.contains("covering") ? "Covering Index" : "Index Lookup"
            } else if isSortOrTemp {
                severity = .warning
                accessType = lower.contains("temporary") ? "Temp Table" : "Sort"
                notes.append("存在排序/临时表操作")
            } else if isIndexRange {
                severity = lower.contains("index range") ? .info : .warning
                accessType = lower.contains("index range") ? "Index Range" : "Index Scan"
            } else {
                severity = .info
                accessType = "Tree Node"
            }

            if let actual = actualRows, estRows > 0, actual > max(100, estRows * 10) {
                notes.append("行数预估偏差较大（建议 ANALYZE TABLE）")
            }

            let title = cleaned.components(separatedBy: "(").first?.trimmingCharacters(in: .whitespaces) ?? cleaned
            steps.append(ExplainPlanStep(
                title: title,
                accessType: accessType,
                keyUsed: keyUsed,
                estimatedRows: estRows,
                actualRows: actualRows,
                actualTimeMs: actualTimeMs,
                loops: loops,
                costSummary: costSummary,
                extraNotes: notes,
                severity: severity,
                rawDetail: cleaned
            ))
        }
        return (steps, ["FORMAT=TREE"])
    }

    private static func parseMySQLJSONExplain(_ jsonText: String) -> (steps: [ExplainPlanStep], summary: [String]) {
        guard let data = jsonText.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            return ([ExplainPlanStep(
                title: "EXPLAIN JSON",
                accessType: "JSON",
                keyUsed: "",
                estimatedRows: 0,
                extraNotes: [],
                severity: .info,
                rawDetail: jsonText
            )], ["FORMAT=JSON"])
        }

        var steps: [ExplainPlanStep] = []
        var summary: [String] = ["FORMAT=JSON"]

        if let qb = root["query_block"] as? [String: Any],
           let costInfo = qb["cost_info"] as? [String: Any],
           let queryCost = costInfo["query_cost"] {
            summary.append("Total Cost: \(queryCost)")
        }

        func walk(_ node: Any, context: String) {
            if let arr = node as? [Any] {
                for item in arr { walk(item, context: context) }
                return
            }
            guard let dict = node as? [String: Any] else { return }

            if let tbl = dict["table"] as? [String: Any] {
                let name = (tbl["table_name"] as? String) ?? "(table)"
                let access = (tbl["access_type"] as? String) ?? "PLAN"
                let key = (tbl["key"] as? String) ?? ""
                let estRows = (tbl["rows_examined_per_scan"] as? NSNumber)?.int64Value
                    ?? (tbl["rows_produced_per_join"] as? NSNumber)?.int64Value
                    ?? 0
                let costInfo = tbl["cost_info"] as? [String: Any]
                let evalCost = costInfo?["eval_cost"].map { "\($0)" }
                let readCost = costInfo?["read_cost"].map { "\($0)" }
                let costSummary = [readCost.map { "read:\($0)" }, evalCost.map { "eval:\($0)" }].compactMap { $0 }.joined(separator: ", ")

                var notes: [String] = []
                if access.uppercased() == "ALL" {
                    notes.append("全表扫描（建议检查 WHERE 索引）")
                }
                if (tbl["using_index"] as? Bool) == true {
                    notes.append("Using index")
                }
                if (tbl["using_filesort"] as? Bool) == true {
                    notes.append("Using filesort")
                }
                if (tbl["using_temporary_table"] as? Bool) == true {
                    notes.append("Using temporary")
                }
                if let cond = tbl["attached_condition"] as? String, !cond.isEmpty {
                    notes.append("Filter: \(cond)")
                }

                let severity: ExplainPlanStep.Severity = switch access.lowercased() {
                case "all": .critical
                case "index": .warning
                case "const", "eq_ref", "system": .good
                default: (notes.contains("Using filesort") || notes.contains("Using temporary")) ? .warning : .info
                }

                steps.append(ExplainPlanStep(
                    title: name,
                    accessType: access,
                    keyUsed: key,
                    estimatedRows: estRows,
                    costSummary: costSummary.isEmpty ? nil : costSummary,
                    extraNotes: notes,
                    severity: severity,
                    rawDetail: "\(context) · access=\(access) · key=\(key.isEmpty ? "NULL" : key)"
                ))
            }

            if let ord = dict["ordering_operation"] as? [String: Any] {
                let usesFilesort = (ord["using_filesort"] as? Bool) == true
                let usesTemp = (ord["using_temporary_table"] as? Bool) == true
                if usesFilesort || usesTemp {
                    var notes: [String] = []
                    if usesFilesort { notes.append("Using filesort") }
                    if usesTemp { notes.append("Using temporary") }
                    steps.append(ExplainPlanStep(
                        title: "ORDER BY",
                        accessType: "Sort",
                        keyUsed: "",
                        estimatedRows: 0,
                        extraNotes: notes,
                        severity: .warning,
                        rawDetail: notes.joined(separator: "; ")
                    ))
                }
                walk(ord, context: "ordering")
                return
            }

            for (k, v) in dict where k != "table" && k != "cost_info" {
                if v is [String: Any] || v is [Any] {
                    walk(v, context: k)
                }
            }
        }

        walk(root, context: "query_block")
        if steps.isEmpty {
            steps.append(ExplainPlanStep(
                title: "EXPLAIN JSON",
                accessType: "JSON",
                keyUsed: "",
                estimatedRows: 0,
                extraNotes: [],
                severity: .info,
                rawDetail: jsonText
            ))
        }
        return (steps, summary)
    }

    // MARK: - PostgreSQL (TEXT / EXPLAIN ANALYZE / FORMAT JSON)

    private static func parsePostgreSQLExplain(result: QueryResultSet) -> (steps: [ExplainPlanStep], summary: [String]) {
        // 1. Detect PostgreSQL EXPLAIN (FORMAT JSON)
        let joinedText = result.rows.compactMap { $0.first ?? nil }.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if joinedText.hasPrefix("["),
           let data = joinedText.data(using: .utf8),
           let jsonArr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
           let rootObj = jsonArr.first,
           let rootPlan = rootObj["Plan"] as? [String: Any] {
            var jsonSteps: [ExplainPlanStep] = []
            var jsonSummary: [String] = []
            if let pt = rootObj["Planning Time"] as? Double {
                jsonSummary.append(String(format: "Planning Time: %.3f ms", pt))
            }
            if let et = rootObj["Execution Time"] as? Double {
                jsonSummary.append(String(format: "Execution Time: %.3f ms", et))
            }

            func walkPlan(_ node: [String: Any], depth: Int) {
                let nodeType = (node["Node Type"] as? String) ?? "Plan"
                let relName = node["Relation Name"] as? String
                let alias = node["Alias"] as? String
                let indexName = (node["Index Name"] as? String) ?? ""
                let planRows = Int64((node["Plan Rows"] as? NSNumber)?.int64Value ?? 0)
                let actualRows = (node["Actual Rows"] as? NSNumber)?.int64Value
                let actualTime = (node["Actual Total Time"] as? NSNumber)?.doubleValue
                let loops = (node["Actual Loops"] as? NSNumber)?.int64Value
                let startupCost = (node["Startup Cost"] as? NSNumber)?.doubleValue
                let totalCost = (node["Total Cost"] as? NSNumber)?.doubleValue
                let costStr: String? = (startupCost != nil && totalCost != nil)
                    ? String(format: "%.2f..%.2f", startupCost!, totalCost!)
                    : nil

                var notes: [String] = []
                if let filter = node["Filter"] as? String, !filter.isEmpty {
                    notes.append("Filter: \(filter)")
                }
                if let idxCond = node["Index Cond"] as? String, !idxCond.isEmpty {
                    notes.append("Index Cond: \(idxCond)")
                }
                if let hashCond = node["Hash Cond"] as? String, !hashCond.isEmpty {
                    notes.append("Hash Cond: \(hashCond)")
                }
                if let sortKey = node["Sort Key"] as? [String], !sortKey.isEmpty {
                    notes.append("Sort Key: \(sortKey.joined(separator: ", "))")
                }

                let lowerType = nodeType.lowercased()
                let severity: ExplainPlanStep.Severity
                if lowerType.contains("seq scan") {
                    severity = (actualRows ?? planRows) > 1000 ? .critical : .warning
                } else if lowerType.contains("index") {
                    severity = .good
                } else if lowerType.contains("sort") || lowerType.contains("nested loop") {
                    severity = .warning
                } else {
                    severity = .info
                }

                let targetLabel: String
                if let relName {
                    if let alias, alias != relName {
                        targetLabel = "\(nodeType) on \(relName) (\(alias))"
                    } else {
                        targetLabel = "\(nodeType) on \(relName)"
                    }
                } else {
                    targetLabel = nodeType
                }

                let detailStr = [
                    costStr.map { "cost=\($0)" },
                    "rows=\(planRows)",
                    actualTime.map { String(format: "actual=%.3fms", $0) },
                ].compactMap { $0 }.joined(separator: " ")

                jsonSteps.append(
                    ExplainPlanStep(
                        title: targetLabel,
                        accessType: nodeType,
                        keyUsed: indexName,
                        estimatedRows: planRows,
                        actualRows: actualRows,
                        actualTimeMs: actualTime,
                        loops: loops,
                        costSummary: costStr,
                        extraNotes: notes,
                        severity: severity,
                        rawDetail: detailStr,
                        depth: depth
                    )
                )

                if let children = node["Plans"] as? [[String: Any]] {
                    for child in children {
                        walkPlan(child, depth: depth + 1)
                    }
                }
            }

            walkPlan(rootPlan, depth: 0)
            if !jsonSteps.isEmpty {
                return (jsonSteps, jsonSummary)
            }
        }

        let costRegex = try? NSRegularExpression(pattern: #"\(cost=([0-9.]+\.\.[0-9.]+)\s+rows=(\d+)"#)
        let actualRegex = try? NSRegularExpression(pattern: #"\(actual time=([0-9.]+)\.\.([0-9.]+)\s+rows=(\d+)\s+loops=(\d+)\)"#)
        let usingIndexRegex = try? NSRegularExpression(pattern: #"using\s+("[^"]+"|[A-Za-z0-9_.$]+)"#, options: [.caseInsensitive])
        let bitmapIndexRegex = try? NSRegularExpression(pattern: #"Bitmap Index Scan on\s+("[^"]+"|[A-Za-z0-9_.$]+)"#, options: [.caseInsensitive])

        var steps: [ExplainPlanStep] = []
        var summary: [String] = []

        for row in result.rows {
            let line = row.first.flatMap { $0 } ?? ""
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            if trimmed.hasPrefix("Planning Time:") || trimmed.hasPrefix("Execution Time:") {
                summary.append(trimmed)
                continue
            }

            let ns = trimmed as NSString
            let fullRange = NSRange(location: 0, length: ns.length)

            var costSummary: String? = nil
            var estRows: Int64 = 0
            if let m = costRegex?.firstMatch(in: trimmed, range: fullRange), m.numberOfRanges >= 3 {
                costSummary = ns.substring(with: m.range(at: 1))
                estRows = Int64(ns.substring(with: m.range(at: 2))) ?? 0
            }

            var actualTimeMs: Double? = nil
            var actualRows: Int64? = nil
            var loops: Int64? = nil
            if let m = actualRegex?.firstMatch(in: trimmed, range: fullRange), m.numberOfRanges >= 5 {
                actualTimeMs = Double(ns.substring(with: m.range(at: 2)))
                actualRows = Int64(ns.substring(with: m.range(at: 3)))
                loops = Int64(ns.substring(with: m.range(at: 4)))
            }

            var keyUsed = ""
            if let m = usingIndexRegex?.firstMatch(in: trimmed, range: fullRange), m.numberOfRanges >= 2 {
                keyUsed = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            } else if let m = bitmapIndexRegex?.firstMatch(in: trimmed, range: fullRange), m.numberOfRanges >= 2 {
                keyUsed = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }

            let isSeqScan = trimmed.contains("Seq Scan")
            let isIndexScan = trimmed.contains("Index Scan") || trimmed.contains("Index Only Scan") || trimmed.contains("Bitmap Index Scan")
            let isSort = trimmed.contains("Sort")
            let severity: ExplainPlanStep.Severity = isSeqScan ? .critical : (isIndexScan ? .good : (isSort ? .warning : .info))
            let access = isSeqScan ? "Seq Scan" : (isIndexScan ? "Index Scan" : (isSort ? "Sort" : "Node"))
            var notes: [String] = []
            if isSeqScan { notes.append("全表顺序扫描 (Seq Scan)") }
            if isSort { notes.append("存在排序节点 (Sort)") }
            if let actual = actualRows, estRows > 0, actual > max(100, estRows * 10) {
                notes.append("行数预估偏差较大（建议 ANALYZE）")
            }

            let cleanedTitle = trimmed
                .replacingOccurrences(of: "->", with: "")
                .components(separatedBy: "(")
                .first?
                .trimmingCharacters(in: .whitespaces) ?? trimmed

            steps.append(ExplainPlanStep(
                title: cleanedTitle,
                accessType: access,
                keyUsed: keyUsed,
                estimatedRows: estRows,
                actualRows: actualRows,
                actualTimeMs: actualTimeMs,
                loops: loops,
                costSummary: costSummary,
                extraNotes: notes,
                severity: severity,
                rawDetail: trimmed
            ))
        }
        return (steps, summary)
    }

    static func isSQLiteExplainResult(_ result: QueryResultSet) -> Bool {
        let lowerCols = Set(result.columns.map { $0.lowercased() })
        return lowerCols.contains("detail") && (lowerCols.contains("id") || lowerCols.contains("selectid"))
    }

    private static func parseSQLiteExplain(result: QueryResultSet) -> (steps: [ExplainPlanStep], summary: [String]) {
        let colMap = Dictionary(result.columns.enumerated().map { ($0.element.lowercased(), $0.offset) }, uniquingKeysWith: { first, _ in first })
        let detailIdx = colMap["detail"] ?? (result.columns.count - 1)
        let steps: [ExplainPlanStep] = result.rows.compactMap { row in
            guard detailIdx >= 0, detailIdx < row.count, let raw = row[detailIdx]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return nil
            }
            let upper = raw.uppercased()
            let access: String
            let severity: ExplainPlanStep.Severity
            var notes: [String] = []
            if upper.contains("USING COVERING INDEX") {
                access = "COVERING INDEX"
                severity = .good
                notes.append("覆盖索引扫描，无需回表")
            } else if upper.contains("USING INTEGER PRIMARY KEY") || upper.contains("USING PRIMARY KEY") {
                access = "PRIMARY KEY"
                severity = .good
            } else if upper.contains("SEARCH") && upper.contains("USING INDEX") {
                access = "INDEX SEARCH"
                severity = .info
            } else if upper.hasPrefix("SCAN") {
                access = "FULL SCAN"
                severity = .critical
                notes.append("全表扫描（建议检查 WHERE 索引）")
            } else if upper.contains("USE TEMP B-TREE") {
                access = "TEMP B-TREE"
                severity = .warning
                notes.append("临时 B-Tree 排序或分组")
            } else {
                access = "PLAN"
                severity = .info
            }
            return ExplainPlanStep(
                title: raw,
                accessType: access,
                keyUsed: "",
                estimatedRows: 0,
                actualRows: nil,
                actualTimeMs: nil,
                loops: nil,
                costSummary: "",
                extraNotes: notes,
                severity: severity,
                rawDetail: raw
            )
        }
        return (steps, ["SQLite QUERY PLAN"])
    }

    static func looksLikeExplainResult(_ result: QueryResultSet) -> Bool {
        if isSQLiteExplainResult(result) {
            return true
        }
        let lowerCols = Set(result.columns.map { $0.lowercased() })
        if lowerCols.contains("select_type") && lowerCols.contains("type") && lowerCols.contains("rows") {
            return true
        }
        if result.columns.count == 1 {
            let col = result.columns[0].uppercased()
            if col == "QUERY PLAN" || col == "EXPLAIN" {
                return true
            }
        }
        return false
    }
}
