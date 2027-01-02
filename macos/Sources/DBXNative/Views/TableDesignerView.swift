import AppKit
import SwiftUI

enum DesignerSubTab: String, CaseIterable, Identifiable {
    case fields = "字段"
    case indexes = "索引"
    case foreignKeys = "外键"
    case options = "选项与注释"
    case sqlPreview = "SQL 预览"

    var id: String { rawValue }
}

struct DesignerForeignKeyRow: Identifiable, Hashable {
    let id: UUID = UUID()
    var originalName: String?
    var originalSnapshot: String? = nil
    var name: String
    var columnName: String
    var referencedSchema: String? = nil
    var referencedTable: String
    var referencedColumn: String
    var onDelete: String = "RESTRICT"
    var onUpdate: String = "RESTRICT"

    var snapshotKey: String {
        let refSchema = (referencedSchema ?? "").trimmingCharacters(in: .whitespaces)
        return "\(name.trimmingCharacters(in: .whitespaces))|\(columnName.trimmingCharacters(in: .whitespaces))|\(refSchema)|\(referencedTable.trimmingCharacters(in: .whitespaces))|\(referencedColumn.trimmingCharacters(in: .whitespaces))|\(onDelete)|\(onUpdate)"
    }

    var isModified: Bool {
        guard let originalSnapshot else { return true }
        return snapshotKey != originalSnapshot
    }
}

/// 字段类型与长度/小数点/无符号/自增/字符集的联动规则（对齐 DBX / Navicat）
struct SQLTypeSpec {
    let supportsLength: Bool
    let supportsDecimals: Bool
    let supportsUnsigned: Bool
    let supportsAutoIncrement: Bool
    let supportsCharset: Bool
    let defaultLength: String
    let defaultDecimals: String

    static func spec(for rawType: String) -> SQLTypeSpec {
        switch rawType.lowercased() {
        case "varchar", "character varying":
            return SQLTypeSpec(supportsLength: true, supportsDecimals: false, supportsUnsigned: false, supportsAutoIncrement: false, supportsCharset: true, defaultLength: "255", defaultDecimals: "")
        case "char", "character":
            return SQLTypeSpec(supportsLength: true, supportsDecimals: false, supportsUnsigned: false, supportsAutoIncrement: false, supportsCharset: true, defaultLength: "36", defaultDecimals: "")
        case "decimal", "numeric":
            return SQLTypeSpec(supportsLength: true, supportsDecimals: true, supportsUnsigned: true, supportsAutoIncrement: false, supportsCharset: false, defaultLength: "10", defaultDecimals: "2")
        case "double", "float":
            return SQLTypeSpec(supportsLength: true, supportsDecimals: true, supportsUnsigned: true, supportsAutoIncrement: false, supportsCharset: false, defaultLength: "", defaultDecimals: "")
        case "double precision", "real":
            return SQLTypeSpec(supportsLength: false, supportsDecimals: false, supportsUnsigned: false, supportsAutoIncrement: false, supportsCharset: false, defaultLength: "", defaultDecimals: "")
        case "bigint", "int", "integer", "smallint", "int4", "int8", "int2":
            return SQLTypeSpec(supportsLength: false, supportsDecimals: false, supportsUnsigned: true, supportsAutoIncrement: true, supportsCharset: false, defaultLength: "", defaultDecimals: "")
        case "tinyint":
            return SQLTypeSpec(supportsLength: true, supportsDecimals: false, supportsUnsigned: true, supportsAutoIncrement: true, supportsCharset: false, defaultLength: "1", defaultDecimals: "")
        case "datetime", "timestamp", "timestamptz", "time", "timetz":
            return SQLTypeSpec(supportsLength: true, supportsDecimals: false, supportsUnsigned: false, supportsAutoIncrement: false, supportsCharset: false, defaultLength: "", defaultDecimals: "")
        case "text", "tinytext", "longtext", "mediumtext", "enum", "set":
            return SQLTypeSpec(supportsLength: false, supportsDecimals: false, supportsUnsigned: false, supportsAutoIncrement: false, supportsCharset: true, defaultLength: "", defaultDecimals: "")
        case "json", "jsonb", "date", "boolean", "bool", "blob", "bytea", "uuid", "serial", "bigserial":
            return SQLTypeSpec(supportsLength: false, supportsDecimals: false, supportsUnsigned: false, supportsAutoIncrement: false, supportsCharset: false, defaultLength: "", defaultDecimals: "")
        default:
            let lower = rawType.lowercased()
            if lower.hasPrefix("enum(") || lower.hasPrefix("set(") {
                return SQLTypeSpec(supportsLength: false, supportsDecimals: false, supportsUnsigned: false, supportsAutoIncrement: false, supportsCharset: true, defaultLength: "", defaultDecimals: "")
            }
            return SQLTypeSpec(supportsLength: true, supportsDecimals: false, supportsUnsigned: false, supportsAutoIncrement: false, supportsCharset: false, defaultLength: "", defaultDecimals: "")
        }
    }
}

struct DesignerFieldRow: Identifiable, Hashable {
    let id: UUID = UUID()
    var originalName: String? // nil 表示新增列
    var originalSnapshot: String? // 用于对比是否被修改
    var originalDefaultValue: String = ""
    var originalComment: String = ""
    var originalSQLType: String = ""
    var originalNotNull: Bool = false
    var originalAutoIncrement: Bool = false
    var originalCharset: String = ""
    var originalCollation: String = ""
    var name: String
    var baseType: String
    var length: String
    var decimals: String
    var notNull: Bool
    var isPrimaryKey: Bool
    var autoIncrement: Bool
    var unsigned: Bool
    var defaultValue: String
    var comment: String
    var charset: String = ""
    var collation: String = ""
    var checkExpression: String = ""
    var generatedExpression: String = ""
    var pgUsingExpression: String = ""

    var fullSQLType: String {
        let trimmedBase = baseType.trimmingCharacters(in: .whitespaces)
        let spec = SQLTypeSpec.spec(for: trimmedBase)
        let rawLen = spec.supportsLength ? length.trimmingCharacters(in: .whitespaces) : ""
        let rawDec = spec.supportsDecimals ? decimals.trimmingCharacters(in: .whitespaces) : ""
        let len = rawLen.allSatisfy(\.isNumber) ? rawLen : ""
        let dec = rawDec.allSatisfy(\.isNumber) ? rawDec : ""
        var result = trimmedBase
        if !len.isEmpty && !trimmedBase.contains("(") {
            if !dec.isEmpty {
                result += "(\(len),\(dec))"
            } else {
                result += "(\(len))"
            }
        }
        if unsigned && spec.supportsUnsigned && !result.lowercased().contains("unsigned") {
            result += " UNSIGNED"
        }
        return result
    }

    mutating func applyTypeChange(_ newType: String) {
        let lower = newType.lowercased()
        if lower == "enum" {
            baseType = "enum('a','b')"
        } else if lower == "set" {
            baseType = "set('a','b')"
        } else {
            baseType = newType
        }
        let spec = SQLTypeSpec.spec(for: baseType)
        length = spec.defaultLength
        decimals = spec.defaultDecimals
        if !spec.supportsUnsigned {
            unsigned = false
        }
        if !spec.supportsAutoIncrement {
            autoIncrement = false
        }
        if !spec.supportsCharset {
            charset = ""
            collation = ""
        }
    }

    var snapshotKey: String {
        "\(name)|\(fullSQLType.lowercased())|\(notNull)|\(isPrimaryKey)|\(autoIncrement)|\(defaultValue)|\(comment)|\(charset)|\(collation)|\(checkExpression)|\(generatedExpression)|\(pgUsingExpression)"
    }

    var isModified: Bool {
        guard let originalSnapshot else { return true }
        return snapshotKey != originalSnapshot
    }

    static func fromColumn(_ col: ColumnMetadata) -> DesignerFieldRow {
        let rawType = col.dataType.trimmingCharacters(in: .whitespaces)
        let isUnsigned = rawType.lowercased().contains("unsigned")
        let withoutUnsigned = rawType.replacingOccurrences(of: "unsigned", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespaces)

        var base = withoutUnsigned
        var len = ""
        var dec = ""
        if let open = withoutUnsigned.firstIndex(of: "("),
           let close = withoutUnsigned.lastIndex(of: ")"),
           open < close {
            let prefix = String(withoutUnsigned[..<open]).trimmingCharacters(in: .whitespaces)
            let lowerPrefix = prefix.lowercased()
            // ENUM / SET 保留完整括号内容，避免按逗号拆分丢失第 3 个及以后选项
            if lowerPrefix == "enum" || lowerPrefix == "set" {
                base = withoutUnsigned
            } else {
                let suffix = String(withoutUnsigned[withoutUnsigned.index(after: close)...]).trimmingCharacters(in: .whitespaces)
                base = suffix.isEmpty ? prefix : "\(prefix) \(suffix)"
                let inside = String(withoutUnsigned[withoutUnsigned.index(after: open)..<close])
                let parts = inside.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                if let first = parts.first { len = first }
                if parts.count > 1 { dec = parts[1] }
            }
        }

        // 将 PostgreSQL format_type() 返回的 SQL 标准长名规范化为常用简写，既清晰又匹配下拉列表
        switch base.lowercased() {
        case "character varying":
            base = "varchar"
        case "character":
            base = "char"
        case "timestamp without time zone":
            base = "timestamp"
        case "timestamp with time zone":
            base = "timestamptz"
        case "time without time zone":
            base = "time"
        case "time with time zone":
            base = "timetz"
        default:
            break
        }

        let defStr = col.columnDefault ?? ""
        let isAuto = col.isAutoIncrement
        let effectiveDefault = isAuto ? "" : defStr
        let comStr = col.comment ?? ""
        let collStr = col.collation?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var csStr = col.characterSet?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if csStr.isEmpty && !collStr.isEmpty && collStr.contains("_") {
            let prefix = String(collStr.split(separator: "_").first ?? "")
            if TableDesignerDraft.collationsByCharset.keys.contains(prefix) {
                csStr = prefix
            }
        }

        var row = DesignerFieldRow(
            originalName: col.name,
            originalSnapshot: nil,
            originalDefaultValue: effectiveDefault,
            originalComment: comStr,
            originalCharset: csStr,
            originalCollation: collStr,
            name: col.name,
            baseType: base.isEmpty ? "varchar" : base,
            length: len,
            decimals: dec,
            notNull: !col.isNullable,
            isPrimaryKey: col.isPrimaryKey,
            autoIncrement: isAuto,
            unsigned: isUnsigned,
            defaultValue: effectiveDefault,
            comment: comStr,
            charset: csStr,
            collation: collStr
        )
        row.originalSQLType = row.fullSQLType
        row.originalNotNull = row.notNull
        row.originalAutoIncrement = row.autoIncrement
        row.originalSnapshot = row.snapshotKey
        return row
    }
}

struct DesignerIndexRow: Identifiable, Hashable {
    let id: UUID = UUID()
    var originalName: String?
    var originalSnapshot: String?
    var name: String
    var columnsText: String
    var indexKind: String // "NORMAL" | "UNIQUE" | "FULLTEXT"
    var indexMethod: String // "BTREE" | "HASH"

    var snapshotKey: String {
        let normalizedCols = columnsText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: ",")
        return "\(name)|\(normalizedCols)|\(indexKind)|\(indexMethod)"
    }

    var isModified: Bool {
        guard let originalSnapshot else { return true }
        return snapshotKey != originalSnapshot
    }
}

struct TableDesignerDraft: Identifiable {
    var id: UUID = UUID()
    let isNewTable: Bool
    let connectionID: String
    let database: String
    var schema: String?
    let engine: DatabaseEngine
    var originalTableName: String?
    var tableName: String
    var originalTableComment: String = ""
    var tableComment: String = ""
    static let collationsByCharset: [String: [String]] = [
        "utf8mb4": ["utf8mb4_0900_ai_ci", "utf8mb4_unicode_ci", "utf8mb4_general_ci", "utf8mb4_bin", "utf8mb4_0900_as_cs"],
        "utf8mb3": ["utf8mb3_general_ci", "utf8mb3_unicode_ci", "utf8mb3_bin"],
        "utf8": ["utf8_general_ci", "utf8_unicode_ci", "utf8_bin"],
        "latin1": ["latin1_swedish_ci", "latin1_general_ci", "latin1_bin"],
        "gbk": ["gbk_chinese_ci", "gbk_bin"],
        "gb2312": ["gb2312_chinese_ci", "gb2312_bin"],
        "gb18030": ["gb18030_chinese_ci", "gb18030_bin"],
        "ascii": ["ascii_general_ci", "ascii_bin"],
        "binary": ["binary"],
    ]

    static let orderedCharsets: [String] = [
        "utf8mb4", "utf8mb3", "utf8", "latin1", "gbk", "gb2312", "gb18030", "ascii", "binary"
    ]

    static let pgCommonCollations: [String] = [
        "default", "C", "POSIX", "ucs_basic", "en_US.utf8", "zh_CN.utf8"
    ]

    var originalStorageEngine: String = "InnoDB"
    var storageEngine: String = "InnoDB"
    var originalCharset: String = "utf8mb4"
    var charset: String = "utf8mb4"
    var originalCollation: String = "utf8mb4_general_ci"
    var collation: String = "utf8mb4_general_ci"
    var originalPrimaryKeyColumns: [String] = []
    var originalPrimaryKeyConstraintName: String? = nil
    var originalFieldOrder: [String] = []
    var fields: [DesignerFieldRow]
    var indexes: [DesignerIndexRow] = []
    var foreignKeys: [DesignerForeignKeyRow] = []
    var deletedFieldNames: [String] = []
    var deletedIndexNames: [String] = []
    var deletedForeignKeyNames: [String] = []

    var tabTitle: String {
        if isNewTable {
            let n = tableName.trimmingCharacters(in: .whitespaces)
            return n.isEmpty ? "新建表 @\(database)" : "新建：\(n)"
        } else {
            return "设计：\(originalTableName ?? tableName)"
        }
    }

    var hasUnsavedChanges: Bool {
        if isNewTable {
            return !tableName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || fields.count > 1
                || !indexes.isEmpty
                || !foreignKeys.isEmpty
                || !tableComment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return !generateSQLStatements().isEmpty
    }

    func generateSQLStatements() -> [String] {
        let isPG = engine == .postgresql
        let isSQLite = engine == .sqlite
        let doubleQuotes = engine.usesDoubleQuoteIdentifiers
        let q: (String) -> String = { SQLBuilder.quoteIdent($0, isPG: doubleQuotes) }
        let escStr: (String) -> String = { SQLBuilder.escapeStringBody($0, isPG: doubleQuotes) }
        let scopeName: String = isPG
            ? ((schema?.trimmingCharacters(in: .whitespaces).isEmpty == false) ? schema!.trimmingCharacters(in: .whitespaces) : "public")
            : (isSQLite && database.trimmingCharacters(in: .whitespaces).isEmpty ? "main" : database)
        let tblName = tableName.trimmingCharacters(in: .whitespaces).isEmpty ? "untitled_table" : tableName.trimmingCharacters(in: .whitespaces)
        let target = SQLBuilder.qualifiedTableTarget(engine: engine, database: database, schema: schema, tableName: tblName)

        if isNewTable {
            var lines: [String] = []
            var pks: [String] = []
            let nonEmptyFields = fields.filter { !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }
            let pkCount = nonEmptyFields.filter(\.isPrimaryKey).count
            var hasInlineSQLitePK = false
            for f in nonEmptyFields {
                let colName = f.name.trimmingCharacters(in: .whitespaces)
                let inlineSQLiteAutoPK = isSQLite && pkCount == 1 && f.isPrimaryKey && f.autoIncrement
                if inlineSQLiteAutoPK {
                    hasInlineSQLitePK = true
                }
                lines.append("  \(columnDefinition(f, colName: colName, isPG: isPG, isSQLite: isSQLite, inlineSQLitePK: inlineSQLiteAutoPK, q: q))")
                if f.isPrimaryKey && !inlineSQLiteAutoPK {
                    pks.append(q(colName))
                }
            }
            if !pks.isEmpty && !hasInlineSQLitePK {
                lines.append("  PRIMARY KEY (\(pks.joined(separator: ", ")))")
            }
            if !isPG && !isSQLite {
                for idx in indexes where !idx.name.trimmingCharacters(in: .whitespaces).isEmpty && !idx.columnsText.trimmingCharacters(in: .whitespaces).isEmpty {
                    let cols = idx.columnsText.split(separator: ",").map { q($0.trimmingCharacters(in: .whitespaces)) }.joined(separator: ", ")
                    let prefix = idx.indexKind == "UNIQUE" ? "UNIQUE KEY" : (idx.indexKind == "FULLTEXT" ? "FULLTEXT KEY" : "KEY")
                    let usingClause = idx.indexKind == "FULLTEXT" ? "" : " USING \(idx.indexMethod)"
                    lines.append("  \(prefix) \(q(idx.name.trimmingCharacters(in: .whitespaces))) (\(cols))\(usingClause)")
                }
            }
            for fk in foreignKeys where !fk.columnName.trimmingCharacters(in: .whitespaces).isEmpty
                && !fk.referencedTable.trimmingCharacters(in: .whitespaces).isEmpty
                && !fk.referencedColumn.trimmingCharacters(in: .whitespaces).isEmpty {
                let fkCols = fk.columnName.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                let refCols = fk.referencedColumn.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                guard !fkCols.isEmpty, !refCols.isEmpty else { continue }
                let fkName = fk.name.trimmingCharacters(in: .whitespaces).isEmpty
                    ? "fk_\(tblName)_\(fkCols.joined(separator: "_"))"
                    : fk.name.trimmingCharacters(in: .whitespaces)
                let refSchemaTrimmed = (fk.referencedSchema ?? "").trimmingCharacters(in: .whitespaces)
                let refScope = refSchemaTrimmed.isEmpty ? scopeName : refSchemaTrimmed
                let refTableIdent = q(fk.referencedTable.trimmingCharacters(in: .whitespaces))
                let refTarget = isSQLite ? refTableIdent : "\(q(refScope)).\(refTableIdent)"
                lines.append("  CONSTRAINT \(q(fkName)) FOREIGN KEY (\(fkCols.map(q).joined(separator: ", "))) REFERENCES \(refTarget) (\(refCols.map(q).joined(separator: ", "))) ON DELETE \(safeFKAction(fk.onDelete)) ON UPDATE \(safeFKAction(fk.onUpdate))")
            }

            var tail = ""
            if !isPG && !isSQLite {
                tail = " ENGINE=\(safeSQLIdentifierToken(storageEngine, fallback: "InnoDB")) DEFAULT CHARSET=\(safeSQLIdentifierToken(charset, fallback: "utf8mb4")) COLLATE=\(safeSQLIdentifierToken(collation, fallback: "utf8mb4_unicode_ci"))"
                let tc = tableComment.trimmingCharacters(in: .whitespaces)
                if !tc.isEmpty {
                    tail += " COMMENT='\(escStr(tc))'"
                }
            }
            var stmts = ["CREATE TABLE \(target) (\n\(lines.joined(separator: ",\n"))\n)\(tail);"]
            if isPG || isSQLite {
                for idx in indexes where !idx.name.trimmingCharacters(in: .whitespaces).isEmpty && !idx.columnsText.trimmingCharacters(in: .whitespaces).isEmpty {
                    let cols = idx.columnsText.split(separator: ",").map { q($0.trimmingCharacters(in: .whitespaces)) }.joined(separator: ", ")
                    let unique = idx.indexKind == "UNIQUE" ? "UNIQUE " : ""
                    if isSQLite {
                        stmts.append("CREATE \(unique)INDEX \(q(scopeName)).\(q(idx.name)) ON \(q(tblName)) (\(cols));")
                    } else {
                        let usingClause = safePGIndexUsingClause(idx.indexMethod)
                        stmts.append("CREATE \(unique)INDEX \(q(idx.name)) ON \(target)\(usingClause) (\(cols));")
                    }
                }
            }
            if isPG {
                let tc = tableComment.trimmingCharacters(in: .whitespaces)
                if !tc.isEmpty {
                    stmts.append("COMMENT ON TABLE \(target) IS '\(escStr(tc))';")
                }
                for f in fields where !f.name.trimmingCharacters(in: .whitespaces).isEmpty {
                    let com = f.comment.trimmingCharacters(in: .whitespaces)
                    if !com.isEmpty {
                        stmts.append("COMMENT ON COLUMN \(target).\(q(f.name.trimmingCharacters(in: .whitespaces))) IS '\(escStr(com))';")
                    }
                }
            }
            return stmts
        } else {
            var stmts: [String] = []
            let origName = originalTableName ?? tblName
            let origTarget = "\(q(scopeName)).\(q(origName))"

            let activeFields = fields.filter { !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }

            // SQLite 复杂结构变更自动走标准原子重建表流程（PRAGMA foreign_keys=OFF → 建临时表 → 拷贝数据 → 删旧改名 → 重建索引）
            if isSQLite {
                let currentPKsForRebuild = activeFields.filter(\.isPrimaryKey).map { $0.name.trimmingCharacters(in: .whitespaces) }
                let hasComplexColEdit = activeFields.contains { f in
                    guard let orig = f.originalName else { return false }
                    return f.isModified && (
                        f.fullSQLType.caseInsensitiveCompare(f.originalSQLType) != .orderedSame
                        || f.notNull != f.originalNotNull
                        || f.autoIncrement != f.originalAutoIncrement
                        || f.defaultValue != f.originalDefaultValue
                        || !f.checkExpression.trimmingCharacters(in: .whitespaces).isEmpty
                        || !f.generatedExpression.trimmingCharacters(in: .whitespaces).isEmpty
                        || (orig != f.name.trimmingCharacters(in: .whitespaces) && f.isPrimaryKey)
                    )
                }
                let hasFKChanges = !deletedForeignKeyNames.isEmpty || foreignKeys.contains(where: { $0.isModified || $0.originalName == nil })
                if hasComplexColEdit || currentPKsForRebuild != originalPrimaryKeyColumns || hasFKChanges {
                    let tempName = "__dbx_rebuild_\(origName)_\(Int(Date().timeIntervalSince1970) % 10000)"
                    let tempTarget = q(tempName)
                    let pkCount = currentPKsForRebuild.count
                    var colDefs: [String] = []
                    for f in activeFields {
                        let cName = f.name.trimmingCharacters(in: .whitespaces)
                        let inlineAuto = pkCount == 1 && f.isPrimaryKey && f.autoIncrement
                        colDefs.append("  \(columnDefinition(f, colName: cName, isPG: false, isSQLite: true, inlineSQLitePK: inlineAuto, q: q))")
                    }
                    if !currentPKsForRebuild.isEmpty && !(pkCount == 1 && activeFields.first(where: \.isPrimaryKey)?.autoIncrement == true) {
                        colDefs.append("  PRIMARY KEY (\(currentPKsForRebuild.map { q($0) }.joined(separator: ", ")))")
                    }
                    for fk in foreignKeys where !fk.columnName.isEmpty && !fk.referencedTable.isEmpty && !fk.referencedColumn.isEmpty {
                        let onDel = safeFKAction(fk.onDelete)
                        let onUpd = safeFKAction(fk.onUpdate)
                        colDefs.append("  FOREIGN KEY (\(q(fk.columnName))) REFERENCES \(q(fk.referencedTable)) (\(q(fk.referencedColumn))) ON DELETE \(onDel) ON UPDATE \(onUpd)")
                    }
                    var rebuildStmts: [String] = [
                        "PRAGMA foreign_keys = OFF;",
                        "BEGIN TRANSACTION;",
                        "CREATE TABLE \(tempTarget) (\n\(colDefs.joined(separator: ",\n"))\n);"
                    ]
                    let copyPairs: [(newCol: String, origCol: String)] = activeFields.compactMap { f in
                        guard let orig = f.originalName,
                              f.generatedExpression.trimmingCharacters(in: .whitespaces).isEmpty
                        else { return nil }
                        return (f.name.trimmingCharacters(in: .whitespaces), orig)
                    }
                    if !copyPairs.isEmpty {
                        let dstList = copyPairs.map { q($0.newCol) }.joined(separator: ", ")
                        let srcList = copyPairs.map { q($0.origCol) }.joined(separator: ", ")
                        rebuildStmts.append("INSERT INTO \(tempTarget) (\(dstList)) SELECT \(srcList) FROM \(origTarget);")
                    }
                    rebuildStmts.append("DROP TABLE \(origTarget);")
                    rebuildStmts.append("ALTER TABLE \(tempTarget) RENAME TO \(q(tblName));")
                    for idx in indexes {
                        let rawName = idx.name.trimmingCharacters(in: .whitespaces)
                        let rawCols = idx.columnsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                        let cols = rawCols.map { q($0) }
                        guard !rawName.isEmpty, !cols.isEmpty else { continue }
                        let iName = rawName.lowercased().hasPrefix("sqlite_autoindex_")
                            ? "uniq_\(tblName)_\(rawCols.joined(separator: "_"))"
                            : rawName
                        let uniq = idx.indexKind == "UNIQUE" ? "UNIQUE " : ""
                        rebuildStmts.append("CREATE \(uniq)INDEX \(q(iName)) ON \(q(tblName)) (\(cols.joined(separator: ", ")));")
                    }
                    rebuildStmts.append("COMMIT;")
                    rebuildStmts.append("PRAGMA foreign_keys = ON;")
                    return rebuildStmts
                }
            }

            // 1. 删除的列
            for delName in deletedFieldNames {
                stmts.append("ALTER TABLE \(origTarget) DROP COLUMN \(q(delName));")
            }

            // 2. 修改或新增的列（MySQL 同时检测列顺序变更并生成 FIRST / AFTER）
            let deletedSet = Set(deletedFieldNames)
            let survivingOrigOrder = originalFieldOrder.filter { !deletedSet.contains($0) }
            let currentOrigOrder = activeFields.compactMap(\.originalName)
            let hasMySQLReorder = !isPG && !isSQLite && !survivingOrigOrder.isEmpty && currentOrigOrder != survivingOrigOrder

            for (fieldIdx, f) in activeFields.enumerated() {
                let colName = f.name.trimmingCharacters(in: .whitespaces)
                let positionClause: String = {
                    guard !isPG && !isSQLite else { return "" }
                    if fieldIdx == 0 {
                        return " FIRST"
                    }
                    let prevName = activeFields[fieldIdx - 1].name.trimmingCharacters(in: .whitespaces)
                    return " AFTER \(q(prevName))"
                }()

                if let orig = f.originalName {
                    let needsMySQLPositionMove: Bool = {
                        guard hasMySQLReorder else { return false }
                        let origIdx = survivingOrigOrder.firstIndex(of: orig)
                        let currIdx = currentOrigOrder.firstIndex(of: orig)
                        return origIdx != currIdx
                    }()
                    if f.isModified || needsMySQLPositionMove {
                        if isSQLite {
                            if orig != colName {
                                stmts.append("ALTER TABLE \(origTarget) RENAME COLUMN \(q(orig)) TO \(q(colName));")
                            }
                        } else if isPG {
                            if orig != colName {
                                stmts.append("ALTER TABLE \(origTarget) RENAME COLUMN \(q(orig)) TO \(q(colName));")
                            }
                            if f.originalSQLType.isEmpty
                                || f.fullSQLType.caseInsensitiveCompare(f.originalSQLType) != .orderedSame
                                || f.collation != f.originalCollation
                            {
                                let collTrim = f.collation.trimmingCharacters(in: .whitespacesAndNewlines)
                                let collateClause = (SQLTypeSpec.spec(for: f.baseType).supportsCharset && !collTrim.isEmpty)
                                    ? " COLLATE \(q(collTrim))"
                                    : ""
                                let usingTrim = f.pgUsingExpression.trimmingCharacters(in: .whitespacesAndNewlines)
                                let usingClause = usingTrim.isEmpty ? "" : " USING \(usingTrim)"
                                stmts.append("ALTER TABLE \(origTarget) ALTER COLUMN \(q(colName)) TYPE \(f.fullSQLType)\(collateClause)\(usingClause);")
                            }
                            if f.originalSQLType.isEmpty || f.notNull != f.originalNotNull {
                                stmts.append(f.notNull
                                    ? "ALTER TABLE \(origTarget) ALTER COLUMN \(q(colName)) SET NOT NULL;"
                                    : "ALTER TABLE \(origTarget) ALTER COLUMN \(q(colName)) DROP NOT NULL;")
                            }
                            if f.autoIncrement != f.originalAutoIncrement {
                                if f.autoIncrement {
                                    if !f.originalDefaultValue.trimmingCharacters(in: .whitespaces).isEmpty {
                                        stmts.append("ALTER TABLE \(origTarget) ALTER COLUMN \(q(colName)) DROP DEFAULT;")
                                    }
                                    stmts.append("ALTER TABLE \(origTarget) ALTER COLUMN \(q(colName)) ADD GENERATED BY DEFAULT AS IDENTITY;")
                                } else {
                                    stmts.append("ALTER TABLE \(origTarget) ALTER COLUMN \(q(colName)) DROP IDENTITY IF EXISTS;")
                                    stmts.append("ALTER TABLE \(origTarget) ALTER COLUMN \(q(colName)) DROP DEFAULT;")
                                }
                            } else if f.defaultValue != f.originalDefaultValue {
                                let defTrim = f.defaultValue.trimmingCharacters(in: .whitespaces)
                                if defTrim.isEmpty {
                                    stmts.append("ALTER TABLE \(origTarget) ALTER COLUMN \(q(colName)) DROP DEFAULT;")
                                } else {
                                    stmts.append("ALTER TABLE \(origTarget) ALTER COLUMN \(q(colName)) SET DEFAULT \(formatDefaultClause(defTrim, isPG: true));")
                                }
                            }
                            if f.comment != f.originalComment {
                                let comTrim = f.comment.trimmingCharacters(in: .whitespaces)
                                if comTrim.isEmpty {
                                    stmts.append("COMMENT ON COLUMN \(origTarget).\(q(colName)) IS NULL;")
                                } else {
                                    stmts.append("COMMENT ON COLUMN \(origTarget).\(q(colName)) IS '\(escStr(comTrim))';")
                                }
                            }
                        } else {
                            let def = columnDefinition(f, colName: colName, isPG: false, isSQLite: false, inlineSQLitePK: false, q: q)
                            let pos = needsMySQLPositionMove ? positionClause : ""
                            if orig != colName {
                                stmts.append("ALTER TABLE \(origTarget) CHANGE COLUMN \(q(orig)) \(def)\(pos);")
                            } else {
                                stmts.append("ALTER TABLE \(origTarget) MODIFY COLUMN \(def)\(pos);")
                            }
                        }
                    }
                } else {
                    let def = columnDefinition(f, colName: colName, isPG: isPG, isSQLite: isSQLite, inlineSQLitePK: false, q: q)
                    let pos = (!isPG && !isSQLite && fieldIdx < activeFields.count - 1) ? positionClause : ""
                    stmts.append("ALTER TABLE \(origTarget) ADD COLUMN \(def)\(pos);")
                    if isPG {
                        let comTrim = f.comment.trimmingCharacters(in: .whitespaces)
                        if !comTrim.isEmpty {
                            stmts.append("COMMENT ON COLUMN \(origTarget).\(q(colName)) IS '\(escStr(comTrim))';")
                        }
                    }
                }
            }

            // 3. 主键变更（SQLite 不支持 ALTER TABLE 修改主键）
            let currentPKs = fields
                .filter { $0.isPrimaryKey && !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }
                .map { $0.name.trimmingCharacters(in: .whitespaces) }
            if !isSQLite && currentPKs != originalPrimaryKeyColumns {
                if isPG {
                    if !originalPrimaryKeyColumns.isEmpty {
                        let pkConstraint = (originalPrimaryKeyConstraintName?.isEmpty == false)
                            ? originalPrimaryKeyConstraintName!
                            : "\(origName)_pkey"
                        stmts.append("ALTER TABLE \(origTarget) DROP CONSTRAINT IF EXISTS \(q(pkConstraint));")
                    }
                    if !currentPKs.isEmpty {
                        let pkList = currentPKs.map { q($0) }.joined(separator: ", ")
                        stmts.append("ALTER TABLE \(origTarget) ADD PRIMARY KEY (\(pkList));")
                    }
                } else {
                    var clauses: [String] = []
                    if !originalPrimaryKeyColumns.isEmpty {
                        clauses.append("DROP PRIMARY KEY")
                    }
                    if !currentPKs.isEmpty {
                        let pkList = currentPKs.map { q($0) }.joined(separator: ", ")
                        clauses.append("ADD PRIMARY KEY (\(pkList))")
                    }
                    if !clauses.isEmpty {
                        stmts.append("ALTER TABLE \(origTarget) \(clauses.joined(separator: ", "));")
                    }
                }
            }

            // 4. 删除与修改的索引
            for delIdx in deletedIndexNames {
                if isPG || isSQLite {
                    stmts.append("DROP INDEX IF EXISTS \(q(scopeName)).\(q(delIdx));")
                } else {
                    stmts.append("ALTER TABLE \(origTarget) DROP INDEX \(q(delIdx));")
                }
            }

            for idx in indexes where !idx.name.trimmingCharacters(in: .whitespaces).isEmpty && !idx.columnsText.trimmingCharacters(in: .whitespaces).isEmpty {
                let cols = idx.columnsText.split(separator: ",").map { q($0.trimmingCharacters(in: .whitespaces)) }.joined(separator: ", ")
                let unique = idx.indexKind == "UNIQUE" ? "UNIQUE " : ""
                if let origIdxName = idx.originalName {
                    if idx.isModified {
                        if isSQLite {
                            stmts.append("DROP INDEX IF EXISTS \(q(scopeName)).\(q(origIdxName));")
                            stmts.append("CREATE \(unique)INDEX \(q(scopeName)).\(q(idx.name)) ON \(q(origName)) (\(cols));")
                        } else if isPG {
                            let usingClause = safePGIndexUsingClause(idx.indexMethod)
                            stmts.append("DROP INDEX IF EXISTS \(q(scopeName)).\(q(origIdxName));")
                            stmts.append("CREATE \(unique)INDEX \(q(idx.name)) ON \(origTarget)\(usingClause) (\(cols));")
                        } else {
                            let kind = idx.indexKind == "FULLTEXT" ? "FULLTEXT " : unique
                            let usingClause = idx.indexKind == "FULLTEXT" ? "" : " USING \(safeMySQLIndexMethod(idx.indexMethod))"
                            stmts.append("ALTER TABLE \(origTarget) DROP INDEX \(q(origIdxName)), ADD \(kind)INDEX \(q(idx.name)) (\(cols))\(usingClause);")
                        }
                    }
                } else {
                    if isSQLite {
                        stmts.append("CREATE \(unique)INDEX \(q(scopeName)).\(q(idx.name)) ON \(q(origName)) (\(cols));")
                    } else if isPG {
                        let usingClause = safePGIndexUsingClause(idx.indexMethod)
                        stmts.append("CREATE \(unique)INDEX \(q(idx.name)) ON \(origTarget)\(usingClause) (\(cols));")
                    } else {
                        let kind = idx.indexKind == "FULLTEXT" ? "FULLTEXT " : unique
                        let usingClause = idx.indexKind == "FULLTEXT" ? "" : " USING \(safeMySQLIndexMethod(idx.indexMethod))"
                        stmts.append("ALTER TABLE \(origTarget) ADD \(kind)INDEX \(q(idx.name)) (\(cols))\(usingClause);")
                    }
                }
            }

            // 4.5 外键变更（SQLite 不支持 ALTER TABLE ADD/DROP CONSTRAINT）
            if !isSQLite {
            for delFK in deletedForeignKeyNames {
                if isPG {
                    stmts.append("ALTER TABLE \(origTarget) DROP CONSTRAINT IF EXISTS \(q(delFK));")
                } else {
                    stmts.append("ALTER TABLE \(origTarget) DROP FOREIGN KEY \(q(delFK));")
                }
            }
            for fk in foreignKeys where !fk.columnName.trimmingCharacters(in: .whitespaces).isEmpty
                && !fk.referencedTable.trimmingCharacters(in: .whitespaces).isEmpty
                && !fk.referencedColumn.trimmingCharacters(in: .whitespaces).isEmpty {
                let isNew = fk.originalName == nil
                guard isNew || fk.isModified else { continue }
                if let origFKName = fk.originalName {
                    if isPG {
                        stmts.append("ALTER TABLE \(origTarget) DROP CONSTRAINT IF EXISTS \(q(origFKName));")
                    } else {
                        stmts.append("ALTER TABLE \(origTarget) DROP FOREIGN KEY \(q(origFKName));")
                    }
                }
                let fkCols = fk.columnName.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                let refCols = fk.referencedColumn.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                guard !fkCols.isEmpty, !refCols.isEmpty else { continue }
                let fkName = fk.name.trimmingCharacters(in: .whitespaces).isEmpty
                    ? "fk_\(origName)_\(fkCols.joined(separator: "_"))"
                    : fk.name.trimmingCharacters(in: .whitespaces)
                let refSchemaTrimmed = (fk.referencedSchema ?? "").trimmingCharacters(in: .whitespaces)
                let refScope = refSchemaTrimmed.isEmpty ? scopeName : refSchemaTrimmed
                let refTarget = "\(q(refScope)).\(q(fk.referencedTable.trimmingCharacters(in: .whitespaces)))"
                stmts.append("ALTER TABLE \(origTarget) ADD CONSTRAINT \(q(fkName)) FOREIGN KEY (\(fkCols.map(q).joined(separator: ", "))) REFERENCES \(refTarget) (\(refCols.map(q).joined(separator: ", "))) ON DELETE \(safeFKAction(fk.onDelete)) ON UPDATE \(safeFKAction(fk.onUpdate));")
            }
            }

            // 5. 表选项与注释变更
            if isSQLite {
                // SQLite 不支持表级 COMMENT / ENGINE / CHARSET
            } else if isPG {
                if tableComment != originalTableComment {
                    let tc = tableComment.trimmingCharacters(in: .whitespaces)
                    if tc.isEmpty {
                        stmts.append("COMMENT ON TABLE \(origTarget) IS NULL;")
                    } else {
                        stmts.append("COMMENT ON TABLE \(origTarget) IS '\(escStr(tc))';")
                    }
                }
            } else {
                var tableOpts: [String] = []
                if tableComment != originalTableComment {
                    tableOpts.append("COMMENT='\(escStr(tableComment.trimmingCharacters(in: .whitespaces)))'")
                }
                if storageEngine != originalStorageEngine {
                    tableOpts.append("ENGINE=\(safeSQLIdentifierToken(storageEngine, fallback: "InnoDB"))")
                }
                if charset != originalCharset || collation != originalCollation {
                    tableOpts.append("CONVERT TO CHARACTER SET \(safeSQLIdentifierToken(charset, fallback: "utf8mb4")) COLLATE \(safeSQLIdentifierToken(collation, fallback: "utf8mb4_unicode_ci"))")
                }
                if !tableOpts.isEmpty {
                    stmts.append("ALTER TABLE \(origTarget) \(tableOpts.joined(separator: " "));")
                }
            }

            // 6. 重命名表
            if let orig = originalTableName, orig != tblName {
                if isPG || isSQLite {
                    stmts.append("ALTER TABLE \(origTarget) RENAME TO \(q(tblName));")
                } else {
                    stmts.append("RENAME TABLE \(origTarget) TO \(target);")
                }
            }

            return stmts
        }
    }

    private func safeFKAction(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "CASCADE": return "CASCADE"
        case "SET NULL": return "SET NULL"
        case "SET DEFAULT": return "SET DEFAULT"
        case "RESTRICT": return "RESTRICT"
        default: return "NO ACTION"
        }
    }

    private func safeMySQLIndexMethod(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "HASH": return "HASH"
        default: return "BTREE"
        }
    }

    private func safePGIndexUsingClause(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "HASH": return " USING hash"
        case "GIN": return " USING gin"
        case "GIST": return " USING gist"
        case "BRIN": return " USING brin"
        case "BTREE": return " USING btree"
        default: return ""
        }
    }

    private func safeSQLIdentifierToken(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") })
        else {
            return fallback
        }
        return trimmed
    }

    private func formatDefaultClause(_ raw: String, isPG: Bool) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let upper = trimmed.uppercased()
        if ["NULL", "TRUE", "FALSE", "CURRENT_TIMESTAMP", "CURRENT_DATE", "CURRENT_TIME", "LOCALTIME", "LOCALTIMESTAMP"].contains(upper) {
            return upper
        }
        if !trimmed.contains(";"),
           Double(trimmed) != nil {
            return trimmed
        }
        if trimmed.count >= 2 && trimmed.hasPrefix("'") && trimmed.hasSuffix("'") && !trimmed.contains(";") {
            return trimmed
        }
        if !trimmed.contains(";"),
           (trimmed.hasSuffix("()") || trimmed.hasPrefix("(") && trimmed.hasSuffix(")") || upper.hasPrefix("NEXTVA") || upper.hasPrefix("CURRENT_TIMESTAMP(") || (isPG && trimmed.contains("::"))) {
            return trimmed
        }
        let esc = isPG
            ? trimmed.replacingOccurrences(of: "'", with: "''")
            : trimmed.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\0", with: "\\0")
                .replacingOccurrences(of: "'", with: "''")
        return "'\(esc)'"
    }

    private func columnDefinition(
        _ f: DesignerFieldRow,
        colName: String,
        isPG: Bool,
        isSQLite: Bool,
        inlineSQLitePK: Bool,
        q: (String) -> String
    ) -> String {
        var line = "\(q(colName)) "
        if isSQLite && inlineSQLitePK {
            line += "INTEGER PRIMARY KEY AUTOINCREMENT"
            let defTrim = f.defaultValue.trimmingCharacters(in: .whitespaces)
            if !defTrim.isEmpty {
                line += " DEFAULT \(formatDefaultClause(defTrim, isPG: true))"
            }
            return line
        }
        if isPG && f.autoIncrement {
            switch f.baseType.trimmingCharacters(in: .whitespaces).lowercased() {
            case "smallint", "int2":
                line += "SMALLSERIAL"
            case "int", "integer", "int4":
                line += "SERIAL"
            default:
                line += "BIGSERIAL"
            }
        } else {
            line += f.fullSQLType
            if SQLTypeSpec.spec(for: f.baseType).supportsCharset {
                let csTrim = f.charset.trimmingCharacters(in: .whitespacesAndNewlines)
                let collTrim = f.collation.trimmingCharacters(in: .whitespacesAndNewlines)
                if isPG {
                    if !collTrim.isEmpty {
                        line += " COLLATE \(q(collTrim))"
                    }
                } else if !isSQLite {
                    if !csTrim.isEmpty {
                        line += " CHARACTER SET \(safeSQLIdentifierToken(csTrim, fallback: "utf8mb4"))"
                    }
                    if !collTrim.isEmpty {
                        line += " COLLATE \(safeSQLIdentifierToken(collTrim, fallback: "utf8mb4_unicode_ci"))"
                    }
                }
            }
        }
        if f.notNull || f.isPrimaryKey {
            line += " NOT NULL"
        } else if !isPG && !isSQLite {
            line += " NULL"
        }
        if !isPG && !isSQLite && f.autoIncrement {
            line += " AUTO_INCREMENT"
        }
        let genTrim = f.generatedExpression.trimmingCharacters(in: .whitespacesAndNewlines)
        if !genTrim.isEmpty {
            line += " GENERATED ALWAYS AS (\(genTrim)) STORED"
        } else {
            let defTrim = f.defaultValue.trimmingCharacters(in: .whitespaces)
            if !defTrim.isEmpty {
                line += " DEFAULT \(formatDefaultClause(defTrim, isPG: isPG || isSQLite))"
            }
        }
        let checkTrim = f.checkExpression.trimmingCharacters(in: .whitespacesAndNewlines)
        if !checkTrim.isEmpty {
            line += " CHECK (\(checkTrim))"
        }
        let comTrim = f.comment.trimmingCharacters(in: .whitespaces)
        if !isPG && !isSQLite && !comTrim.isEmpty {
            let esc = comTrim.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\0", with: "\\0")
                .replacingOccurrences(of: "'", with: "''")
            line += " COMMENT '\(esc)'"
        }
        return line
    }
}

/// 精细化表设计器视图（紧凑细线网格 + 左对齐选项表单 + 自适应分段标签）
struct TableDesignerView: View {
    @Bindable var appState: AppState
    @Binding var draft: TableDesignerDraft

    @State private var subTab: DesignerSubTab = .fields
    @State private var selectedFieldID: UUID?
    @State private var selectedIndexID: UUID?
    @State private var selectedForeignKeyID: UUID?
    @State private var scrollToFieldID: UUID?
    @State private var scrollToIndexID: UUID?
    @State private var showDestructiveSaveConfirm: Bool = false
    @State private var pendingDestructiveDDLPreview: String = ""
    @FocusState private var focusedFieldID: UUID?
    @FocusState private var focusedIndexID: UUID?

    private var commonTypes: [String] {
        if draft.engine == .postgresql {
            return [
                "bigint", "integer", "smallint", "varchar", "char", "text",
                "numeric", "double precision", "real", "timestamp", "timestamptz",
                "date", "time", "jsonb", "json", "boolean", "bytea", "uuid",
            ]
        }
        if draft.engine == .sqlite {
            return [
                "INTEGER", "TEXT", "REAL", "BLOB", "NUMERIC",
                "VARCHAR", "BOOLEAN", "DATETIME", "DATE", "TIMESTAMP", "JSON",
            ]
        }
        return [
            "bigint", "int", "tinyint", "smallint", "varchar", "char", "text", "longtext",
            "decimal", "double", "float", "datetime", "timestamp", "date", "json", "boolean", "blob", "enum", "set",
        ]
    }

    private var selectedFieldIndex: Int? {
        guard let id = selectedFieldID else { return nil }
        return draft.fields.firstIndex { $0.id == id }
    }

    var body: some View {
        VStack(spacing: 0) {
            topToolbar
            Divider()

            if let err = appState.errorMessage, !err.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(err)
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .lineLimit(3)
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(err, forType: .string)
                        appState.statusMessage = "已复制错误信息"
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("复制错误信息")
                    Button {
                        appState.errorMessage = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("关闭错误提示")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color.red.opacity(0.08))
                Divider()
            }

            switch subTab {
            case .fields:
                fieldsEditorView
            case .indexes:
                indexesEditorView
            case .foreignKeys:
                foreignKeysEditorView
            case .options:
                optionsEditorView
            case .sqlPreview:
                sqlPreviewView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if selectedFieldID == nil {
                selectedFieldID = draft.fields.first?.id
            }
        }
        .onChange(of: focusedFieldID) { _, newID in
            if let newID, selectedFieldID != newID {
                selectedFieldID = newID
            }
        }
        .alert("确认执行破坏性表结构变更？", isPresented: $showDestructiveSaveConfirm) {
            Button("取消", role: .cancel) {}
            Button("查看 SQL 预览") {
                subTab = .sqlPreview
            }
            Button("确认执行", role: .destructive) {
                Task { await appState.saveTableDesigner(draft) }
            }
        } message: {
            Text("本次保存包含删除列、重建表或字符集转换等高风险 DDL，可能导致数据不可逆丢失：\n\n\(pendingDestructiveDDLPreview)")
        }
    }

    private func validateDraftBeforeSave() -> String? {
        if draft.isNewTable && draft.tableName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "请输入新表名称。"
        }
        var seenNames: Set<String> = []
        for (idx, field) in draft.fields.enumerated() {
            let trimmed = field.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                subTab = .fields
                selectedFieldID = field.id
                focusedFieldID = field.id
                return "第 \(idx + 1) 行字段名称不能为空，请填写或删除该空行。"
            }
            let lower = trimmed.lowercased()
            if !seenNames.insert(lower).inserted {
                subTab = .fields
                selectedFieldID = field.id
                focusedFieldID = field.id
                return "字段名「\(trimmed)」重复，请修改后再保存。"
            }
        }
        for (idx, index) in draft.indexes.enumerated() {
            let trimmedName = index.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let cols = index.columnsText
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if trimmedName.isEmpty || cols.isEmpty {
                subTab = .indexes
                selectedIndexID = index.id
                return "第 \(idx + 1) 条索引缺少名称或索引列，请补全或删除该索引。"
            }
        }
        return nil
    }

    // MARK: - 顶部工具栏

    private var topToolbar: some View {
        HStack(spacing: 8) {
            Button {
                if let validationError = validateDraftBeforeSave() {
                    appState.errorMessage = validationError
                    return
                }
                let stmts = draft.generateSQLStatements()
                let joined = stmts.joined(separator: ";\n")
                let upperDDL = joined.uppercased()
                let isDestructive = !draft.isNewTable && (
                    !draft.deletedFieldNames.isEmpty
                        || upperDDL.contains("DROP COLUMN")
                        || upperDDL.contains("DROP TABLE")
                        || upperDDL.contains("__DBX_REBUILD_")
                        || upperDDL.contains("CONVERT TO CHARACTER SET")
                )
                if isDestructive {
                    pendingDestructiveDDLPreview = joined.count > 420 ? String(joined.prefix(420)) + "\n…" : joined
                    showDestructiveSaveConfirm = true
                    return
                }
                Task { await appState.saveTableDesigner(draft) }
            } label: {
                Label("保存", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .keyboardShortcut("s", modifiers: .command)
            .disabled(
                appState.isBusy
                    || appState.isReadOnlyConnection(draft.connectionID)
                    || (draft.isNewTable && draft.tableName.trimmingCharacters(in: .whitespaces).isEmpty)
            )
            .help(appState.isReadOnlyConnection(draft.connectionID) ? "只读连接已禁用保存表结构" : "保存表结构变更 (⌘S)")

            if subTab == .fields {
                Button {
                    let isSQLite = draft.engine == .sqlite
                    let newRow = DesignerFieldRow(
                        originalName: nil,
                        originalSnapshot: nil,
                        name: "",
                        baseType: isSQLite ? "TEXT" : "varchar",
                        length: isSQLite ? "" : "255",
                        decimals: "",
                        notNull: false,
                        isPrimaryKey: false,
                        autoIncrement: false,
                        unsigned: false,
                        defaultValue: "",
                        comment: ""
                    )
                    draft.fields.append(newRow)
                    selectedFieldID = newRow.id
                    scrollToFieldID = newRow.id
                } label: {
                    Label("添加字段", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(role: .destructive) {
                    deleteSelectedField()
                } label: {
                    Label("删除字段", systemImage: "minus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(selectedFieldIndex == nil)

                Button {
                    moveSelectedField(offset: -1)
                } label: {
                    Image(systemName: "arrow.up")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled((selectedFieldIndex ?? 0) <= 0)
                .help("上移字段")

                Button {
                    moveSelectedField(offset: 1)
                } label: {
                    Image(systemName: "arrow.down")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(selectedFieldIndex == nil || (selectedFieldIndex ?? Int.max) >= draft.fields.count - 1)
                .help("下移字段")
            } else if subTab == .indexes {
                Button {
                    let newIdx = DesignerIndexRow(
                        originalName: nil,
                        originalSnapshot: nil,
                        name: "",
                        columnsText: "",
                        indexKind: "NORMAL",
                        indexMethod: "BTREE"
                    )
                    draft.indexes.append(newIdx)
                    selectedIndexID = newIdx.id
                    scrollToIndexID = newIdx.id
                } label: {
                    Label("添加索引", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(role: .destructive) {
                    deleteSelectedIndex()
                } label: {
                    Label("删除索引", systemImage: "minus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(selectedIndexID == nil)
            } else if subTab == .foreignKeys {
                Button {
                    let firstCol = draft.fields.first(where: { !$0.name.isEmpty })?.name ?? ""
                    let newFK = DesignerForeignKeyRow(
                        originalName: nil,
                        name: "fk_\(draft.tableName.isEmpty ? "tbl" : draft.tableName)_\(draft.foreignKeys.count + 1)",
                        columnName: firstCol,
                        referencedTable: "",
                        referencedColumn: "id"
                    )
                    draft.foreignKeys.append(newFK)
                    selectedForeignKeyID = newFK.id
                } label: {
                    Label("添加外键", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(role: .destructive) {
                    if let id = selectedForeignKeyID,
                       let idx = draft.foreignKeys.firstIndex(where: { $0.id == id }) {
                        let removed = draft.foreignKeys.remove(at: idx)
                        if let orig = removed.originalName {
                            draft.deletedForeignKeyNames.append(orig)
                        }
                        selectedForeignKeyID = draft.foreignKeys.first?.id
                    }
                } label: {
                    Label("删除外键", systemImage: "minus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(selectedForeignKeyID == nil)
            }

            Divider()
                .frame(height: 16)

            HStack(spacing: 6) {
                Text("表名")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                TextField("请输入表名", text: $draft.tableName)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 170)
            }

            Spacer(minLength: 12)

            Picker("", selection: $subTab) {
                ForEach(DesignerSubTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(.bar)
    }

    // MARK: - 字段设计页

    private let colWSelector: CGFloat = 28
    @State private var colWName: CGFloat = 180
    @State private var colWType: CGFloat = 152
    @State private var colWLength: CGFloat = 76
    @State private var colWDecimals: CGFloat = 68
    @State private var colWNotNull: CGFloat = 56
    @State private var colWPrimaryKey: CGFloat = 52
    @State private var colWComment: CGFloat = 260

    private var fieldsContentMinWidth: CGFloat {
        colWSelector + colWName + colWType + colWLength + colWDecimals + colWNotNull + colWPrimaryKey + colWComment + 16
    }

    private func fieldsListContent(commentWidth: CGFloat) -> some View {
        ForEach($draft.fields) { $field in
            DesignerFieldRowItemView(
                field: $field,
                isSelected: selectedFieldID == field.id,
                focusedFieldID: $focusedFieldID,
                commonTypes: commonTypes,
                colWSelector: colWSelector,
                colWName: colWName,
                colWType: colWType,
                colWLength: colWLength,
                colWDecimals: colWDecimals,
                colWNotNull: colWNotNull,
                colWPrimaryKey: colWPrimaryKey,
                colWComment: commentWidth,
                onSelect: { selectedFieldID = field.id }
            )
            .id(field.id)
        }
    }

    private var fieldsEditorView: some View {
        VSplitView {
            GeometryReader { geo in
                let fixedPrefixWidth = colWSelector + colWName + colWType + colWLength + colWDecimals + colWNotNull + colWPrimaryKey + 15
                let effectiveCommentWidth = max(colWComment, geo.size.width - fixedPrefixWidth)
                let totalTableWidth = max(geo.size.width, fixedPrefixWidth + effectiveCommentWidth)

                ScrollView(.horizontal, showsIndicators: true) {
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            Color.clear
                                .frame(width: colWSelector)
                            columnDivider
                            Text("名称")
                                .padding(.horizontal, 8)
                                .frame(width: colWName, alignment: .leading)
                            ColumnResizeHandle(width: $colWName, defaultWidth: 180, minWidth: 90, maxWidth: 480)
                            Text("类型")
                                .padding(.horizontal, 8)
                                .frame(width: colWType, alignment: .leading)
                            ColumnResizeHandle(width: $colWType, defaultWidth: 152, minWidth: 96, maxWidth: 360)
                            Text("长度")
                                .padding(.horizontal, 8)
                                .frame(width: colWLength, alignment: .leading)
                            ColumnResizeHandle(width: $colWLength, defaultWidth: 76, minWidth: 52, maxWidth: 180)
                            Text("小数点")
                                .padding(.horizontal, 8)
                                .frame(width: colWDecimals, alignment: .leading)
                            ColumnResizeHandle(width: $colWDecimals, defaultWidth: 68, minWidth: 52, maxWidth: 160)
                            Text("非空")
                                .frame(width: colWNotNull, alignment: .center)
                            ColumnResizeHandle(width: $colWNotNull, defaultWidth: 56, minWidth: 44, maxWidth: 120)
                            Text("主键")
                                .frame(width: colWPrimaryKey, alignment: .center)
                            ColumnResizeHandle(width: $colWPrimaryKey, defaultWidth: 52, minWidth: 44, maxWidth: 120)
                            Text("注释")
                                .padding(.horizontal, 8)
                                .frame(width: effectiveCommentWidth, alignment: .leading)
                            ColumnResizeHandle(width: $colWComment, defaultWidth: 260, minWidth: 140, maxWidth: 800)
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(width: totalTableWidth, height: 26, alignment: .leading)
                        .background(.bar)

                        Divider()

                        ScrollViewReader { proxy in
                            ScrollView(.vertical) {
                                if draft.fields.count > 200 {
                                    LazyVStack(spacing: 0) {
                                        fieldsListContent(commentWidth: effectiveCommentWidth)
                                    }
                                    .frame(width: totalTableWidth, alignment: .topLeading)
                                } else {
                                    VStack(spacing: 0) {
                                        fieldsListContent(commentWidth: effectiveCommentWidth)
                                    }
                                    .frame(width: totalTableWidth, alignment: .topLeading)
                                }
                            }
                            .background(Color(nsColor: .textBackgroundColor))
                            .frame(width: totalTableWidth)
                            .frame(maxHeight: .infinity)
                            .onChange(of: scrollToFieldID) { _, targetID in
                                guard let targetID else { return }
                                DispatchQueue.main.async {
                                    withAnimation(.easeOut(duration: 0.18)) {
                                        proxy.scrollTo(targetID, anchor: .bottom)
                                    }
                                    focusedFieldID = targetID
                                    scrollToFieldID = nil
                                }
                            }
                        }
                    }
                    .frame(width: totalTableWidth, height: geo.size.height)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 220, maxHeight: .infinity)

            VStack(alignment: .leading, spacing: 10) {
                if let fieldID = selectedFieldID,
                   let field = draft.fields.first(where: { $0.id == fieldID }) {
                    let spec = SQLTypeSpec.spec(for: field.baseType)
                    let defaultBinding = Binding<String>(
                        get: {
                            draft.fields.first(where: { $0.id == fieldID })?.defaultValue ?? ""
                        },
                        set: { newValue in
                            if let idx = draft.fields.firstIndex(where: { $0.id == fieldID }) {
                                draft.fields[idx].defaultValue = newValue
                            }
                        }
                    )
                    let autoIncBinding = Binding<Bool>(
                        get: {
                            draft.fields.first(where: { $0.id == fieldID })?.autoIncrement ?? false
                        },
                        set: { newValue in
                            if let idx = draft.fields.firstIndex(where: { $0.id == fieldID }) {
                                draft.fields[idx].autoIncrement = newValue
                            }
                        }
                    )
                    let unsignedBinding = Binding<Bool>(
                        get: {
                            draft.fields.first(where: { $0.id == fieldID })?.unsigned ?? false
                        },
                        set: { newValue in
                            if let idx = draft.fields.firstIndex(where: { $0.id == fieldID }) {
                                draft.fields[idx].unsigned = newValue
                            }
                        }
                    )

                    HStack(spacing: 8) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("字段属性：\(field.name)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 10)

                    HStack(spacing: 24) {
                        HStack(spacing: 8) {
                            Text("默认值")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            TextField("例如：''、0、CURRENT_TIMESTAMP", text: defaultBinding)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                                .frame(width: 240)
                        }

                        Toggle("自动递增", isOn: autoIncBinding)
                            .toggleStyle(.checkbox)
                            .controlSize(.small)
                            .disabled(!spec.supportsAutoIncrement)

                        if draft.engine != .postgresql && draft.engine != .sqlite {
                            Toggle("无符号 (UNSIGNED)", isOn: unsignedBinding)
                                .toggleStyle(.checkbox)
                                .controlSize(.small)
                                .disabled(!spec.supportsUnsigned)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 14)

                    if draft.engine != .sqlite {
                        HStack(spacing: 16) {
                            if draft.engine == .postgresql {
                                let pgCollBinding = Binding<String>(
                                    get: { draft.fields.first(where: { $0.id == fieldID })?.collation ?? "" },
                                    set: { newValue in
                                        if let idx = draft.fields.firstIndex(where: { $0.id == fieldID }) {
                                            draft.fields[idx].collation = newValue
                                        }
                                    }
                                )
                                HStack(spacing: 6) {
                                    Text("排序规则 (COLLATE)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Picker("", selection: pgCollBinding) {
                                        Text("（默认）").tag("")
                                        ForEach(TableDesignerDraft.pgCommonCollations, id: \.self) { coll in
                                            Text(coll).tag(coll)
                                        }
                                        if !field.collation.isEmpty && !TableDesignerDraft.pgCommonCollations.contains(field.collation) {
                                            Text(field.collation).tag(field.collation)
                                        }
                                    }
                                    .labelsHidden()
                                    .controlSize(.small)
                                    .frame(width: 170)
                                    .disabled(!spec.supportsCharset)

                                    TextField("自定义 COLLATE", text: pgCollBinding)
                                        .textFieldStyle(.roundedBorder)
                                        .controlSize(.small)
                                        .font(.caption.monospaced())
                                        .frame(width: 140)
                                        .disabled(!spec.supportsCharset)
                                }
                            } else {
                                let charsetBinding = Binding<String>(
                                    get: { draft.fields.first(where: { $0.id == fieldID })?.charset ?? "" },
                                    set: { newCS in
                                        if let idx = draft.fields.firstIndex(where: { $0.id == fieldID }) {
                                            draft.fields[idx].charset = newCS
                                            if newCS.isEmpty {
                                                draft.fields[idx].collation = ""
                                            } else {
                                                let allowed = TableDesignerDraft.collationsByCharset[newCS] ?? []
                                                if !allowed.isEmpty && !allowed.contains(draft.fields[idx].collation) {
                                                    draft.fields[idx].collation = allowed[0]
                                                }
                                            }
                                        }
                                    }
                                )
                                let collationBinding = Binding<String>(
                                    get: { draft.fields.first(where: { $0.id == fieldID })?.collation ?? "" },
                                    set: { newColl in
                                        if let idx = draft.fields.firstIndex(where: { $0.id == fieldID }) {
                                            draft.fields[idx].collation = newColl
                                            if !newColl.isEmpty && draft.fields[idx].charset.isEmpty {
                                                if let inferred = newColl.split(separator: "_").first.map(String.init),
                                                   TableDesignerDraft.collationsByCharset.keys.contains(inferred)
                                                {
                                                    draft.fields[idx].charset = inferred
                                                }
                                            }
                                        }
                                    }
                                )
                                let effectiveCS = field.charset.isEmpty ? draft.charset : field.charset
                                let collationChoices: [String] = {
                                    var list = TableDesignerDraft.collationsByCharset[effectiveCS]
                                        ?? TableDesignerDraft.collationsByCharset["utf8mb4"]
                                        ?? []
                                    if !field.collation.isEmpty && !list.contains(field.collation) {
                                        list.insert(field.collation, at: 0)
                                    }
                                    return list
                                }()
                                let charsetChoices: [String] = {
                                    var list = TableDesignerDraft.orderedCharsets
                                    if !field.charset.isEmpty && !list.contains(field.charset) {
                                        list.insert(field.charset, at: 0)
                                    }
                                    return list
                                }()

                                HStack(spacing: 6) {
                                    Text("字符集")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Picker("", selection: charsetBinding) {
                                        Text("（跟随表默认）").tag("")
                                        ForEach(charsetChoices, id: \.self) { cs in
                                            Text(cs).tag(cs)
                                        }
                                    }
                                    .labelsHidden()
                                    .controlSize(.small)
                                    .frame(width: 145)
                                    .disabled(!spec.supportsCharset)
                                }

                                HStack(spacing: 6) {
                                    Text("排序规则")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Picker("", selection: collationBinding) {
                                        Text("（默认）").tag("")
                                        ForEach(collationChoices, id: \.self) { coll in
                                            Text(coll).tag(coll)
                                        }
                                    }
                                    .labelsHidden()
                                    .controlSize(.small)
                                    .frame(width: 205)
                                    .disabled(!spec.supportsCharset)
                                }
                            }
                            if !spec.supportsCharset {
                                Text("仅字符/文本类型支持字符集与排序规则")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 4)
                    }

                    HStack(spacing: 12) {
                        HStack(spacing: 5) {
                            Text("自定义类型")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField("如 ENUM('a','b') / SET('a','b')", text: Binding(
                                get: { draft.fields.first(where: { $0.id == fieldID })?.baseType ?? "" },
                                set: { newValue in
                                    if let idx = draft.fields.firstIndex(where: { $0.id == fieldID }) {
                                        draft.fields[idx].baseType = newValue
                                    }
                                }
                            ))
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .font(.caption.monospaced())
                            .frame(width: 170)
                        }
                        HStack(spacing: 5) {
                            Text("CHECK")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField("如 age >= 0", text: Binding(
                                get: { draft.fields.first(where: { $0.id == fieldID })?.checkExpression ?? "" },
                                set: { newValue in
                                    if let idx = draft.fields.firstIndex(where: { $0.id == fieldID }) {
                                        draft.fields[idx].checkExpression = newValue
                                    }
                                }
                            ))
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .font(.caption.monospaced())
                            .frame(width: 140)
                        }
                        HStack(spacing: 5) {
                            Text("生成列")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField("GENERATED AS 表达式", text: Binding(
                                get: { draft.fields.first(where: { $0.id == fieldID })?.generatedExpression ?? "" },
                                set: { newValue in
                                    if let idx = draft.fields.firstIndex(where: { $0.id == fieldID }) {
                                        draft.fields[idx].generatedExpression = newValue
                                    }
                                }
                            ))
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .font(.caption.monospaced())
                            .frame(width: 155)
                        }
                        if draft.engine == .postgresql && !draft.isNewTable {
                            HStack(spacing: 5) {
                                Text("USING")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                TextField("PG 类型转换表达式", text: Binding(
                                    get: { draft.fields.first(where: { $0.id == fieldID })?.pgUsingExpression ?? "" },
                                    set: { newValue in
                                        if let idx = draft.fields.firstIndex(where: { $0.id == fieldID }) {
                                            draft.fields[idx].pgUsingExpression = newValue
                                        }
                                    }
                                ))
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                                .font(.caption.monospaced())
                                .frame(width: 140)
                            }
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 4)
                    Spacer()
                } else {
                    HStack {
                        Text("点击上方任意字段行以配置默认值、字符集、排序规则、自增与无符号属性")
                            .font(.callout)
                            .foregroundStyle(.tertiary)
                        Spacer()
                    }
                    .padding(14)
                    Spacer()
                }
            }
            .frame(maxWidth: .infinity, minHeight: 128, idealHeight: 148)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var columnDivider: some View {
        Divider()
            .frame(height: 16)
            .opacity(0.45)
    }

    // MARK: - 索引设计页

    private let idxWName: CGFloat = 200
    private let idxWColumns: CGFloat = 280
    private let idxWKind: CGFloat = 120
    private let idxWMethod: CGFloat = 104

    private var indexesEditorView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Color.clear
                    .frame(width: colWSelector)
                columnDivider
                Text("索引名")
                    .padding(.horizontal, 8)
                    .frame(width: idxWName, alignment: .leading)
                columnDivider
                Text("包含字段")
                    .padding(.horizontal, 8)
                    .frame(width: idxWColumns, alignment: .leading)
                columnDivider
                Text("索引类型")
                    .padding(.horizontal, 8)
                    .frame(width: idxWKind, alignment: .leading)
                columnDivider
                Text("索引方法")
                    .padding(.horizontal, 8)
                    .frame(width: idxWMethod, alignment: .leading)
                columnDivider
                Spacer()
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.trailing, 8)
            .frame(height: 26)
            .background(.bar)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if draft.indexes.isEmpty {
                            HStack {
                                Text("暂无二级索引，点击上方「添加索引」创建")
                                    .font(.callout)
                                    .foregroundStyle(.tertiary)
                                Spacer()
                            }
                            .padding(16)
                        } else {
                            let availableFieldNames = draft.fields
                                .map { $0.name.trimmingCharacters(in: .whitespaces) }
                                .filter { !$0.isEmpty }

                            ForEach($draft.indexes) { $idx in
                                let isSelected = selectedIndexID == idx.id
                                VStack(spacing: 0) {
                                    HStack(spacing: 0) {
                                        Button {
                                            selectedIndexID = idx.id
                                        } label: {
                                            ZStack {
                                                Color.clear
                                                if isSelected {
                                                    Image(systemName: "arrowtriangle.right.fill")
                                                        .font(.system(size: 7))
                                                        .foregroundStyle(Color.accentColor)
                                                }
                                            }
                                            .frame(width: colWSelector, height: 30)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)

                                        columnDivider

                                        TextField("输入索引名", text: $idx.name)
                                            .textFieldStyle(.plain)
                                            .font(.callout.monospaced())
                                            .focused($focusedIndexID, equals: idx.id)
                                            .padding(.horizontal, 8)
                                            .frame(width: idxWName, alignment: .leading)

                                        columnDivider

                                        IndexColumnsPickerCell(
                                            columnsText: $idx.columnsText,
                                            availableFields: availableFieldNames
                                        )
                                        .frame(width: idxWColumns, height: 28)

                                        columnDivider

                                        AlignedMenuDropdown(
                                            selection: idx.indexKind,
                                            options: (draft.engine == .mysql || draft.engine == .mariadb)
                                                ? ["NORMAL", "UNIQUE", "FULLTEXT"]
                                                : ["NORMAL", "UNIQUE"],
                                            width: idxWKind
                                        ) { newKind in
                                            idx.indexKind = newKind
                                        }

                                        columnDivider

                                        if draft.engine == .sqlite {
                                            Text("BTREE")
                                                .font(.caption.monospaced())
                                                .foregroundStyle(.secondary)
                                                .frame(width: idxWMethod, alignment: .leading)
                                                .padding(.horizontal, 8)
                                        } else {
                                            AlignedMenuDropdown(
                                                selection: idx.indexMethod,
                                                options: draft.engine == .postgresql
                                                    ? ["BTREE", "HASH", "GIN", "GIST", "BRIN"]
                                                    : ["BTREE", "HASH"],
                                                width: idxWMethod
                                            ) { newMethod in
                                                idx.indexMethod = newMethod
                                            }
                                        }

                                        columnDivider
                                        Spacer()
                                    }
                                    .padding(.trailing, 8)
                                    .frame(height: 30)
                                    .background(isSelected ? Color.accentColor.opacity(0.11) : Color(nsColor: .textBackgroundColor))
                                    .overlay(alignment: .leading) {
                                        if isSelected {
                                            Rectangle()
                                                .fill(Color.accentColor)
                                                .frame(width: 2.5)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        selectedIndexID = idx.id
                                    }
                                    Divider().opacity(0.45)
                                }
                                .id(idx.id)
                            }
                        }
                    }
                }
                .background(Color(nsColor: .textBackgroundColor))
                .onChange(of: scrollToIndexID) { _, targetID in
                    guard let targetID else { return }
                    DispatchQueue.main.async {
                        withAnimation(.easeOut(duration: 0.18)) {
                            proxy.scrollTo(targetID, anchor: .bottom)
                        }
                        focusedIndexID = targetID
                        scrollToIndexID = nil
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 选项与注释页

    // MARK: - 外键设计页

    private var foreignKeysEditorView: some View {
        let fkActions = ["RESTRICT", "CASCADE", "SET NULL", "NO ACTION", "SET DEFAULT"]
        let fieldNames = draft.fields.map(\.name).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let siblingTables = appState.objects(
            for: draft.connectionID,
            database: draft.database,
            schema: draft.schema,
            kind: .table
        ).map(\.name)

        return VStack(spacing: 0) {
            if draft.foreignKeys.isEmpty {
                ContentUnavailableView(
                    "暂无外键约束",
                    systemImage: "link",
                    description: Text("点击左上角“添加外键”创建外键约束，并在“SQL 预览”中查看生成的 DDL。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    Text("约束名")
                        .frame(width: 170, alignment: .leading)
                        .padding(.horizontal, 8)
                    columnDivider
                    Text("本表字段")
                        .frame(width: 140, alignment: .leading)
                        .padding(.horizontal, 8)
                    columnDivider
                    Text("引用表")
                        .frame(width: 150, alignment: .leading)
                        .padding(.horizontal, 8)
                    columnDivider
                    Text("引用字段")
                        .frame(width: 130, alignment: .leading)
                        .padding(.horizontal, 8)
                    columnDivider
                    Text("ON DELETE")
                        .frame(width: 110, alignment: .leading)
                        .padding(.horizontal, 8)
                    columnDivider
                    Text("ON UPDATE")
                        .frame(width: 110, alignment: .leading)
                        .padding(.horizontal, 8)
                    Spacer()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(height: 26)
                .background(Color(nsColor: .controlBackgroundColor))

                Divider()

                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach($draft.foreignKeys) { $fk in
                            let isSelected = selectedForeignKeyID == fk.id
                            HStack(spacing: 0) {
                                TextField("fk_name", text: $fk.name)
                                    .textFieldStyle(.plain)
                                    .font(.callout.monospaced())
                                    .padding(.horizontal, 8)
                                    .frame(width: 170)
                                columnDivider
                                Picker("", selection: $fk.columnName) {
                                    Text("选择字段").tag("")
                                    if !fk.columnName.isEmpty && !fieldNames.contains(fk.columnName) {
                                        Text(fk.columnName).tag(fk.columnName)
                                    }
                                    ForEach(fieldNames, id: \.self) { name in
                                        Text(name).tag(name)
                                    }
                                }
                                .labelsHidden()
                                .controlSize(.small)
                                .padding(.horizontal, 6)
                                .frame(width: 140)
                                columnDivider
                                if !siblingTables.isEmpty {
                                    Picker("", selection: $fk.referencedTable) {
                                        Text("选择引用表").tag("")
                                        if !fk.referencedTable.isEmpty && !siblingTables.contains(fk.referencedTable) {
                                            Text(fk.referencedTable).tag(fk.referencedTable)
                                        }
                                        ForEach(siblingTables, id: \.self) { t in
                                            Text(t).tag(t)
                                        }
                                    }
                                    .labelsHidden()
                                    .controlSize(.small)
                                    .padding(.horizontal, 6)
                                    .frame(width: 150)
                                } else {
                                    TextField("引用表名", text: $fk.referencedTable)
                                        .textFieldStyle(.plain)
                                        .font(.callout.monospaced())
                                        .padding(.horizontal, 8)
                                        .frame(width: 150)
                                }
                                columnDivider
                                TextField("id", text: $fk.referencedColumn)
                                    .textFieldStyle(.plain)
                                    .font(.callout.monospaced())
                                    .padding(.horizontal, 8)
                                    .frame(width: 130)
                                columnDivider
                                Picker("", selection: $fk.onDelete) {
                                    if !fk.onDelete.isEmpty && !fkActions.contains(fk.onDelete) {
                                        Text(fk.onDelete).tag(fk.onDelete)
                                    }
                                    ForEach(fkActions, id: \.self) { act in
                                        Text(act).tag(act)
                                    }
                                }
                                .labelsHidden()
                                .controlSize(.small)
                                .padding(.horizontal, 6)
                                .frame(width: 110)
                                columnDivider
                                Picker("", selection: $fk.onUpdate) {
                                    if !fk.onUpdate.isEmpty && !fkActions.contains(fk.onUpdate) {
                                        Text(fk.onUpdate).tag(fk.onUpdate)
                                    }
                                    ForEach(fkActions, id: \.self) { act in
                                        Text(act).tag(act)
                                    }
                                }
                                .labelsHidden()
                                .controlSize(.small)
                                .padding(.horizontal, 6)
                                .frame(width: 110)
                                Spacer()
                            }
                            .frame(height: 28)
                            .background(isSelected ? Color.accentColor.opacity(0.1) : Color.clear)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                selectedForeignKeyID = fk.id
                            }
                            Divider()
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var optionsEditorView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                optionRow("表名") {
                    TextField("请输入表名", text: $draft.tableName)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 320)
                }

                optionRow("表注释") {
                    TextField("表用途说明（可选）", text: $draft.tableComment)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 320)
                }

                if draft.engine != .postgresql && draft.engine != .sqlite {
                    Divider()
                        .frame(maxWidth: 440)

                    optionRow("存储引擎") {
                        Picker("", selection: $draft.storageEngine) {
                            Text("InnoDB").tag("InnoDB")
                            Text("MyISAM").tag("MyISAM")
                            Text("MEMORY").tag("MEMORY")
                        }
                        .labelsHidden()
                        .frame(width: 200, alignment: .leading)
                    }

                    optionRow("字符集") {
                        Picker("", selection: $draft.charset) {
                            Text("utf8mb4").tag("utf8mb4")
                            Text("utf8mb3").tag("utf8mb3")
                            Text("latin1").tag("latin1")
                            Text("gbk").tag("gbk")
                        }
                        .labelsHidden()
                        .frame(width: 200, alignment: .leading)
                        .onChange(of: draft.charset) { _, newCharset in
                            let valid = TableDesignerDraft.collationsByCharset[newCharset] ?? []
                            if !valid.contains(draft.collation), let first = valid.first {
                                draft.collation = first
                            }
                        }
                    }

                    optionRow("排序规则") {
                        let options = TableDesignerDraft.collationsByCharset[draft.charset] ?? ["utf8mb4_general_ci"]
                        Picker("", selection: $draft.collation) {
                            ForEach(options, id: \.self) { coll in
                                Text(coll).tag(coll)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 240, alignment: .leading)
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func optionRow<Control: View>(_ label: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(alignment: .center, spacing: 14) {
            Text(label)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 84, alignment: .trailing)
            control()
            Spacer()
        }
    }

    // MARK: - SQL 预览页

    private var sqlPreviewView: some View {
        let stmts = draft.generateSQLStatements()
        let text = stmts.isEmpty ? "-- 当前没有结构变更" : stmts.joined(separator: "\n\n")
        return VStack(spacing: 0) {
            HStack {
                Text("将要执行的 SQL（共 \(stmts.count) 条）")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    appState.openSQLInNewTab(
                        title: "DDL: \(draft.tableName.isEmpty ? "new_table" : draft.tableName)",
                        sql: text,
                        connectionID: draft.connectionID,
                        database: draft.database,
                        schema: draft.schema
                    )
                } label: {
                    Label("在 SQL 编辑器中打开", systemImage: "square.and.pencil")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(stmts.isEmpty)

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    appState.statusMessage = "已复制预览 SQL"
                } label: {
                    Label("复制 SQL", systemImage: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.bar)

            Divider()

            let upperDDL = text.uppercased()
            let hasDestructiveDDL = upperDDL.contains("DROP COLUMN")
                || upperDDL.contains("DROP TABLE")
                || upperDDL.contains("DROP INDEX")
                || upperDDL.contains("DROP CONSTRAINT")
                || upperDDL.contains("__DBX_REBUILD_")
            if hasDestructiveDDL {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text("包含破坏性 DDL（如删除列/约束/索引或重建表），保存前请务必仔细核对以下语句。")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.red)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color.red.opacity(0.08))
                Divider()
            }

            ScrollView {
                Text(text)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func deleteSelectedField() {
        guard let idx = selectedFieldIndex else { return }
        let removed = draft.fields.remove(at: idx)
        if let orig = removed.originalName {
            draft.deletedFieldNames.append(orig)
        }
        selectedFieldID = draft.fields.first?.id
    }

    private func moveSelectedField(offset: Int) {
        guard let idx = selectedFieldIndex else { return }
        let target = idx + offset
        guard target >= 0 && target < draft.fields.count else { return }
        let item = draft.fields.remove(at: idx)
        draft.fields.insert(item, at: target)
        selectedFieldID = item.id
    }

    private func deleteSelectedIndex() {
        guard let id = selectedIndexID, let idx = draft.indexes.firstIndex(where: { $0.id == id }) else { return }
        let removed = draft.indexes.remove(at: idx)
        if let orig = removed.originalName {
            draft.deletedIndexNames.append(orig)
        }
        selectedIndexID = draft.indexes.first?.id
    }
}

/// 可拖拽列宽分隔手柄（悬停显示左右调整光标，双击恢复默认宽度）
private struct ColumnResizeHandle: View {
    @Binding var width: CGFloat
    let defaultWidth: CGFloat
    let minWidth: CGFloat
    let maxWidth: CGFloat

    @State private var dragStartWidth: CGFloat?
    @State private var isHovering: Bool = false

    var body: some View {
        ZStack {
            Rectangle()
                .fill(isHovering ? Color.accentColor.opacity(0.65) : Color(nsColor: .separatorColor).opacity(0.5))
                .frame(width: isHovering ? 2 : 1, height: 16)
        }
        .frame(width: 1, height: 26)
        .overlay {
            Color.clear
                .frame(width: 9, height: 26)
                .contentShape(Rectangle())
                .onHover { hovering in
                    if hovering != isHovering {
                        isHovering = hovering
                        if hovering {
                            NSCursor.resizeLeftRight.push()
                        } else {
                            NSCursor.pop()
                        }
                    }
                }
                .onTapGesture(count: 2) {
                    width = defaultWidth
                }
                .gesture(
                    DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { value in
                            if dragStartWidth == nil {
                                dragStartWidth = width
                            }
                            let next = (dragStartWidth ?? width) + value.translation.width
                            width = min(maxWidth, max(minWidth, next))
                        }
                        .onEnded { _ in
                            dragStartWidth = nil
                        }
                )
        }
        .onDisappear {
            if isHovering {
                isHovering = false
                NSCursor.pop()
            }
        }
    }
}

/// 字段设计行视图：类型列使用严格左对齐文字 + 右侧固定箭头 + 透明原生 Menu 叠层
private struct DesignerFieldRowItemView: View {
    @Binding var field: DesignerFieldRow
    let isSelected: Bool
    var focusedFieldID: FocusState<UUID?>.Binding
    let commonTypes: [String]
    let colWSelector: CGFloat
    let colWName: CGFloat
    let colWType: CGFloat
    let colWLength: CGFloat
    let colWDecimals: CGFloat
    let colWNotNull: CGFloat
    let colWPrimaryKey: CGFloat
    let colWComment: CGFloat
    let onSelect: () -> Void

    private var columnDivider: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor).opacity(0.45))
            .frame(width: 1)
    }

    var body: some View {
        let typeSpec = SQLTypeSpec.spec(for: field.baseType)
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button(action: onSelect) {
                    ZStack {
                        Color.clear
                        if isSelected {
                            Image(systemName: "arrowtriangle.right.fill")
                                .font(.system(size: 7))
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .frame(width: colWSelector, height: 30)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                columnDivider

                TextField("字段名", text: $field.name)
                    .textFieldStyle(.plain)
                    .font(.callout.monospaced())
                    .focused(focusedFieldID, equals: field.id)
                    .padding(.horizontal, 8)
                    .frame(width: colWName, alignment: .leading)

                columnDivider

                AlignedMenuDropdown(
                    selection: field.baseType,
                    options: commonTypes,
                    width: colWType
                ) { newType in
                    field.applyTypeChange(newType)
                }

                columnDivider

                Group {
                    if typeSpec.supportsLength {
                        TextField("-", text: $field.length)
                            .textFieldStyle(.plain)
                            .font(.callout.monospacedDigit())
                            .focused(focusedFieldID, equals: field.id)
                    } else {
                        Text("—")
                            .font(.callout)
                            .foregroundStyle(.quaternary)
                    }
                }
                .padding(.horizontal, 8)
                .frame(width: colWLength, alignment: .leading)

                columnDivider

                Group {
                    if typeSpec.supportsDecimals {
                        TextField("-", text: $field.decimals)
                            .textFieldStyle(.plain)
                            .font(.callout.monospacedDigit())
                            .focused(focusedFieldID, equals: field.id)
                    } else {
                        Text("—")
                            .font(.callout)
                            .foregroundStyle(.quaternary)
                    }
                }
                .padding(.horizontal, 8)
                .frame(width: colWDecimals, alignment: .leading)

                columnDivider

                Toggle("", isOn: $field.notNull)
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .frame(width: colWNotNull, alignment: .center)

                columnDivider

                Button {
                    field.isPrimaryKey.toggle()
                    if field.isPrimaryKey { field.notNull = true }
                } label: {
                    Image(systemName: field.isPrimaryKey ? "key.fill" : "key")
                        .font(.caption)
                        .foregroundStyle(field.isPrimaryKey ? Color.orange : Color.secondary.opacity(0.3))
                }
                .buttonStyle(.plain)
                .frame(width: colWPrimaryKey, alignment: .center)

                columnDivider

                TextField("添加注释…", text: $field.comment)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .focused(focusedFieldID, equals: field.id)
                    .padding(.horizontal, 8)
                    .frame(width: colWComment, alignment: .leading)
            }
            .frame(height: 30, alignment: .leading)
            .background(isSelected ? Color.accentColor.opacity(0.11) : Color(nsColor: .textBackgroundColor))
            .overlay(alignment: .leading) {
                if isSelected {
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(width: 2.5)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onSelect)

            Divider().opacity(0.45)
        }
    }
}

/// 左对齐文字 + 右侧固定箭头 + 原生 NSMenu 弹出（避免 SwiftUI borderlessButton 样式错位及 NSViewRepresentable 滚动卡顿）
private struct AlignedMenuDropdown: View {
    let selection: String
    let options: [String]
    let width: CGFloat
    let onSelect: (String) -> Void

    @State private var isHovering: Bool = false

    var body: some View {
        Button {
            presentNativeMenu()
        } label: {
            HStack(spacing: 4) {
                Text(selection)
                    .font(.callout.monospaced())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(isHovering ? .primary : .secondary)
            }
            .padding(.horizontal, 8)
            .frame(width: width, height: 26, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(isHovering ? Color.primary.opacity(0.05) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(width: width, height: 26)
        .onHover { hovering in
            isHovering = hovering
        }
    }

    @MainActor
    private func presentNativeMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)

        let coordinator = NativeMenuActionCoordinator(onSelect: onSelect)
        var selectedMenuItem: NSMenuItem?

        let makeItem: (String, Bool) -> NSMenuItem = { title, isCurrent in
            let item = NSMenuItem(title: title, action: #selector(NativeMenuActionCoordinator.handleSelect(_:)), keyEquivalent: "")
            item.target = coordinator
            item.representedObject = title
            item.state = isCurrent ? .on : .off
            item.isEnabled = true
            if isCurrent {
                selectedMenuItem = item
            }
            return item
        }

        if !selection.isEmpty && !options.contains(selection) {
            menu.addItem(makeItem(selection, true))
            menu.addItem(.separator())
        }
        for option in options {
            menu.addItem(makeItem(option, option == selection))
        }

        let targetWindow = NSApp.currentEvent?.window ?? NSApp.keyWindow
        guard let window = targetWindow, let contentView = window.contentView else { return }

        let locationInWindow: NSPoint
        if let event = NSApp.currentEvent, event.window === window {
            locationInWindow = event.locationInWindow
        } else {
            locationInWindow = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        }
        let point = contentView.convert(locationInWindow, from: nil)

        _ = withExtendedLifetime(coordinator) {
            menu.popUp(positioning: selectedMenuItem, at: point, in: contentView)
        }
    }
}

@MainActor
private final class NativeMenuActionCoordinator: NSObject {
    let onSelect: (String) -> Void

    init(onSelect: @escaping (String) -> Void) {
        self.onSelect = onSelect
    }

    @objc func handleSelect(_ sender: NSMenuItem) {
        guard let title = sender.representedObject as? String else { return }
        onSelect(title)
    }
}

/// 索引包含字段选择器：支持从当前表字段下拉多选（复合索引），也支持直接手动输入
private struct IndexColumnsPickerCell: View {
    @Binding var columnsText: String
    let availableFields: [String]
    @State private var showPicker: Bool = false

    private var selectedList: [String] {
        columnsText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        HStack(spacing: 4) {
            TextField("点击右侧选择字段…", text: $columnsText)
                .textFieldStyle(.plain)
                .font(.callout.monospaced())

            Button {
                showPicker.toggle()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showPicker, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("选择索引字段（支持多选）")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.top, 6)
                    Divider()
                    if availableFields.isEmpty {
                        Text("当前表暂无可选字段")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .padding(10)
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(availableFields, id: \.self) { fieldName in
                                    let isChecked = selectedList.contains(fieldName)
                                    Button {
                                        toggleField(fieldName)
                                    } label: {
                                        HStack(spacing: 8) {
                                            Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                                                .foregroundStyle(isChecked ? Color.accentColor : .secondary)
                                            Text(fieldName)
                                                .font(.callout.monospaced())
                                            Spacer()
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .frame(maxHeight: 240)
                    }
                }
                .frame(width: 220)
                .padding(.bottom, 6)
            }
        }
        .padding(.horizontal, 8)
    }

    private func toggleField(_ name: String) {
        var list = selectedList
        if let idx = list.firstIndex(of: name) {
            list.remove(at: idx)
        } else {
            list.append(name)
        }
        columnsText = list.joined(separator: ", ")
    }
}
