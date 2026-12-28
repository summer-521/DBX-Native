import Foundation

enum ERDRelationKind: String, Codable, Hashable, Sendable {
    case physicalFK
    case inferredLogical
    case manualLogical

    var displayName: String {
        switch self {
        case .physicalFK: return "物理外键"
        case .inferredLogical: return "智能推断"
        case .manualLogical: return "手动关联"
        }
    }
}

struct ERDRelationEdge: Identifiable, Hashable, Sendable {
    let id: String
    let fromTable: String
    let fromColumns: [String]
    let toTable: String
    let toColumns: [String]
    let constraintName: String
    let kind: ERDRelationKind

    var signatureKey: String {
        let fromCols = fromColumns.map { $0.lowercased() }.joined(separator: ",")
        let toCols = toColumns.map { $0.lowercased() }.joined(separator: ",")
        return "\(fromTable.lowercased()).\(fromCols)->\(toTable.lowercased()).\(toCols)"
    }

    var labelText: String {
        let fromCol = fromColumns.joined(separator: ", ")
        let toCol = toColumns.joined(separator: ", ")
        if toCol.isEmpty || fromCol.lowercased() == toCol.lowercased() {
            return fromCol
        }
        return "\(fromCol) → \(toCol)"
    }
}

struct ERDManualRelation: Identifiable, Codable, Hashable, Sendable {
    var id: String { signatureKey }
    let fromTable: String
    let fromColumn: String
    let toTable: String
    let toColumn: String

    var signatureKey: String {
        "\(fromTable.lowercased()).\(fromColumn.lowercased())->\(toTable.lowercased()).\(toColumn.lowercased())"
    }
}

struct ERDCustomRelationsStore: Codable, Sendable {
    var manualByScope: [String: [ERDManualRelation]] = [:]
    var hiddenInferredByScope: [String: [String]] = [:]

    private static let filename = "erd_custom_relations.json"

    static func scopeKey(connectionID: String, database: String, schema: String?) -> String {
        "\(connectionID)::\(database)::\(schema ?? "")"
    }

    static func load() -> ERDCustomRelationsStore {
        AppStorageFiles.loadJSON(ERDCustomRelationsStore.self, filename: filename) ?? ERDCustomRelationsStore()
    }

    func save() {
        AppStorageFiles.saveJSONAsync(self, filename: Self.filename)
    }
}

/// 基于字段命名规范与数据类型兼容性的逻辑关联推断引擎（适配无物理外键的生产库）
enum ERDRelationInference {
    private enum TypeFamily: Equatable {
        case integer
        case string
        case uuid
        case other(String)

        func isCompatible(with other: TypeFamily) -> Bool {
            switch (self, other) {
            case (.integer, .integer), (.string, .string), (.uuid, .uuid):
                return true
            case (.uuid, .string), (.string, .uuid):
                return true
            case let (.other(a), .other(b)):
                return a == b
            default:
                return false
            }
        }
    }

    private struct TargetDescriptor {
        let tableName: String
        let tableLower: String
        let tokens: [String]
        let singularTokens: [String]
        let pkColumn: ColumnMetadata
        let pkFamily: TypeFamily
        let pkLower: String
    }

    /// 常见审计/链路字段，避免把整库所有表都误连到用户表或日志表
    private static let ignoredAuditColumns: Set<String> = [
        "create_id", "created_id", "creator_id", "create_user_id", "created_by_id",
        "update_id", "updated_id", "updater_id", "modifier_id", "update_user_id", "updated_by_id",
        "delete_id", "deleted_id", "deleter_id", "operator_id",
        "trace_id", "span_id", "request_id", "correlation_id", "tx_id", "transaction_id",
        "wx_open_id", "open_id", "union_id",
    ]

    /// 常见单段表前缀
    private static let commonTablePrefixes: Set<String> = [
        "t", "tb", "tbl", "sys", "biz", "app", "adm", "dim", "ods", "dwd", "dws", "ads",
        "cfg", "conf", "log", "rel", "map", "ref", "base", "core", "common", "pub",
    ]

    static func inferLogicalEdges(
        nodes: [ERDTableNode],
        existingPhysicalEdges: [ERDRelationEdge],
        hiddenSignatures: Set<String> = []
    ) -> [ERDRelationEdge] {
        guard !nodes.isEmpty else { return [] }

        // 已存在物理外键的 (源表, 源列) 集合，避免重复推断
        var physicalSourceCols = Set<String>()
        for edge in existingPhysicalEdges {
            for col in edge.fromColumns {
                physicalSourceCols.insert("\(edge.fromTable.lowercased()).\(col.lowercased())")
            }
        }

        // 1. 为每张表提取主键目标描述
        var targets: [TargetDescriptor] = []
        var targetByTableLower: [String: TargetDescriptor] = [:]
        targets.reserveCapacity(nodes.count)

        for node in nodes {
            let pkCols = node.columns.filter(\.isPrimaryKey)
            let pkCol: ColumnMetadata?
            if pkCols.count == 1 {
                pkCol = pkCols.first
            } else {
                pkCol = node.columns.first(where: { $0.name.lowercased() == "id" })
            }
            guard let pkCol else { continue }

            let tokens = tokenizeIdentifier(node.name)
            guard !tokens.isEmpty else { continue }
            var singularTokens = tokens
            if let last = singularTokens.last {
                singularTokens[singularTokens.count - 1] = singularize(last)
            }
            let desc = TargetDescriptor(
                tableName: node.name,
                tableLower: node.name.lowercased(),
                tokens: tokens,
                singularTokens: singularTokens,
                pkColumn: pkCol,
                pkFamily: typeFamily(of: pkCol.dataType),
                pkLower: pkCol.name.lowercased()
            )
            targets.append(desc)
            targetByTableLower[desc.tableLower] = desc
        }

        var inferred: [ERDRelationEdge] = []
        var seenSignatures = Set<String>()

        // 2. 遍历每张表的非单一主键列，尝试匹配目标表
        for source in nodes {
            let sourceLower = source.name.lowercased()
            let sourceTokens = tokenizeIdentifier(source.name)
            let singlePKCount = source.columns.filter(\.isPrimaryKey).count

            for col in source.columns {
                // 单列主键本身通常是被引用方，不作为外键（复合主键如中间表 user_id+role_id 则参与推断）
                if col.isPrimaryKey && singlePKCount == 1 {
                    continue
                }

                let colLower = col.name.lowercased()
                let colSnake = toSnakeCase(col.name)
                if physicalSourceCols.contains("\(sourceLower).\(colLower)") {
                    continue
                }
                if ignoredAuditColumns.contains(colSnake) || ignoredAuditColumns.contains(colLower) {
                    continue
                }

                let colFamily = typeFamily(of: col.dataType)

                // 规则 A：树形自关联 parent_id -> self.id
                if colSnake == "parent_id" || colSnake == "pid",
                   let selfTarget = targetByTableLower[sourceLower],
                   selfTarget.pkLower == "id",
                   colFamily.isCompatible(with: selfTarget.pkFamily)
                {
                    let edge = ERDRelationEdge(
                        id: "inferred::\(source.name).\(col.name)->\(source.name).\(selfTarget.pkColumn.name)",
                        fromTable: source.name,
                        fromColumns: [col.name],
                        toTable: source.name,
                        toColumns: [selfTarget.pkColumn.name],
                        constraintName: "逻辑自关联",
                        kind: .inferredLogical
                    )
                    if !hiddenSignatures.contains(edge.signatureKey), seenSignatures.insert(edge.signatureKey).inserted {
                        inferred.append(edge)
                    }
                    continue
                }

                // 规则 B：非 `id` 主键的精确同名匹配（如 emp_no / user_code）
                if colLower != "id" && !colSnake.hasSuffix("_id") {
                    let matchingNonIdPK = targets.filter { target in
                        target.tableLower != sourceLower
                            && target.pkLower != "id"
                            && target.pkLower == colLower
                            && colFamily.isCompatible(with: target.pkFamily)
                    }
                    if matchingNonIdPK.count == 1, let target = matchingNonIdPK.first {
                        let edge = ERDRelationEdge(
                            id: "inferred::\(source.name).\(col.name)->\(target.tableName).\(target.pkColumn.name)",
                            fromTable: source.name,
                            fromColumns: [col.name],
                            toTable: target.tableName,
                            toColumns: [target.pkColumn.name],
                            constraintName: "逻辑关联 (同名主键)",
                            kind: .inferredLogical
                        )
                        if !hiddenSignatures.contains(edge.signatureKey), seenSignatures.insert(edge.signatureKey).inserted {
                            inferred.append(edge)
                        }
                    }
                    continue
                }

                // 规则 C：`<stem>_id` 命名规范推断
                guard colSnake.hasSuffix("_id") else { continue }
                let stem = String(colSnake.dropLast(3))
                guard stem.count >= 2 else { continue }
                let stemTokens = tokenizeIdentifier(stem)
                guard !stemTokens.isEmpty else { continue }
                var singularStemTokens = stemTokens
                if let last = singularStemTokens.last {
                    singularStemTokens[singularStemTokens.count - 1] = singularize(last)
                }

                var bestScore = 0
                var bestCandidates: [TargetDescriptor] = []

                for target in targets {
                    guard target.tableLower != sourceLower else { continue }
                    guard colFamily.isCompatible(with: target.pkFamily) else { continue }

                    let score = matchScore(
                        sourceLower: sourceLower,
                        sourceTokens: sourceTokens,
                        stemTokens: stemTokens,
                        singularStemTokens: singularStemTokens,
                        target: target
                    )
                    guard score >= 55 else { continue }

                    if score > bestScore {
                        bestScore = score
                        bestCandidates = [target]
                    } else if score == bestScore {
                        bestCandidates.append(target)
                    }
                }

                // 仅当唯一最高分胜出时才建立推断连线，避免歧义误连
                if bestCandidates.count == 1, let winner = bestCandidates.first {
                    let edge = ERDRelationEdge(
                        id: "inferred::\(source.name).\(col.name)->\(winner.tableName).\(winner.pkColumn.name)",
                        fromTable: source.name,
                        fromColumns: [col.name],
                        toTable: winner.tableName,
                        toColumns: [winner.pkColumn.name],
                        constraintName: "逻辑关联 (推断)",
                        kind: .inferredLogical
                    )
                    if !hiddenSignatures.contains(edge.signatureKey), seenSignatures.insert(edge.signatureKey).inserted {
                        inferred.append(edge)
                    }
                }
            }
        }

        return inferred
    }

    private static func matchScore(
        sourceLower: String,
        sourceTokens: [String],
        stemTokens: [String],
        singularStemTokens: [String],
        target: TargetDescriptor
    ) -> Int {
        // 1. 完整表名匹配（含单复数）
        if target.tokens == stemTokens || target.singularTokens == singularStemTokens {
            return 100
        }

        // 2. 目标表自身主键就是 `<stem>_id`（例如 `user_id` -> `users.user_id`）
        if target.pkLower == (stemTokens.joined(separator: "_") + "_id") {
            return 98
        }

        let sharedPrefix = sharedPrefixCount(sourceTokens, target.tokens)
        let isParentChildName = sourceLower.hasPrefix(target.tableLower + "_")

        // 3. 去掉目标表首段前缀后的精确匹配（如 clt_submit_report -> submit_report, t_user -> user）
        if target.tokens.count >= 2 {
            let withoutFirst = Array(target.tokens.dropFirst())
            let withoutFirstSingular = Array(target.singularTokens.dropFirst())
            if withoutFirst == stemTokens || withoutFirstSingular == singularStemTokens {
                var score = 88
                if sharedPrefix > 0 { score += min(sharedPrefix, 3) * 4 }
                if isParentChildName { score += 10 }
                if let first = target.tokens.first, commonTablePrefixes.contains(first) {
                    score += 4
                }
                return score
            }
        }

        // 4. 后缀分段匹配（例如 clt_visit_itinerary_feedback_file.feedback_id -> clt_visit_itinerary_feedback）
        let tCount = target.tokens.count
        let sCount = stemTokens.count
        if sCount < tCount {
            let suffix = Array(target.tokens.suffix(sCount))
            let suffixSingular = Array(target.singularTokens.suffix(sCount))
            if suffix == stemTokens || suffixSingular == singularStemTokens {
                if isParentChildName {
                    return 90 + min(sharedPrefix, 4) * 3 + min(sCount, 3) * 2
                }
                if sharedPrefix > 0 {
                    return 75 + min(sharedPrefix, 4) * 4 + min(sCount, 3) * 2
                }
                if sCount >= 2 {
                    return 68 + min(sCount, 3) * 2
                }
                // 单段词后缀（如 lenovo_edm_user 匹配 user_id），仅在全局唯一时由调用方采纳
                return 55
            }
        }

        return 0
    }

    private static func sharedPrefixCount(_ a: [String], _ b: [String]) -> Int {
        var count = 0
        for (x, y) in zip(a, b) {
            if x == y { count += 1 } else { break }
        }
        return count
    }

    private static func toSnakeCase(_ input: String) -> String {
        guard !input.isEmpty else { return "" }
        var result = ""
        result.reserveCapacity(input.count + 4)
        var prevWasLowerOrDigit = false
        for ch in input {
            if ch.isUppercase {
                if prevWasLowerOrDigit {
                    result.append("_")
                }
                result.append(ch.lowercased())
                prevWasLowerOrDigit = false
            } else {
                result.append(ch.lowercased())
                prevWasLowerOrDigit = ch.isLowercase || ch.isNumber
            }
        }
        return result
    }

    private static func tokenizeIdentifier(_ input: String) -> [String] {
        toSnakeCase(input)
            .split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == " " })
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    private static func singularize(_ word: String) -> String {
        guard word.count > 3 else { return word }
        if word.hasSuffix("ies") && word.count > 4 {
            return String(word.dropLast(3)) + "y"
        }
        if word.hasSuffix("ses") || word.hasSuffix("xes") || word.hasSuffix("zes")
            || word.hasSuffix("ches") || word.hasSuffix("shes")
        {
            return String(word.dropLast(2))
        }
        if word.hasSuffix("s") && !word.hasSuffix("ss") && !word.hasSuffix("us") && !word.hasSuffix("is") {
            return String(word.dropLast())
        }
        return word
    }

    private static func typeFamily(of rawType: String) -> TypeFamily {
        let lower = rawType.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let base = lower.split(whereSeparator: { $0 == "(" || $0 == " " }).first.map(String.init) ?? lower
        switch base {
        case "int", "integer", "bigint", "smallint", "tinyint", "mediumint",
             "int2", "int4", "int8", "serial", "bigserial", "smallserial":
            return .integer
        case "varchar", "char", "character", "text", "nvarchar", "nchar",
             "tinytext", "mediumtext", "longtext", "bpchar", "citext":
            return .string
        case "uuid":
            return .uuid
        default:
            return .other(base)
        }
    }
}
