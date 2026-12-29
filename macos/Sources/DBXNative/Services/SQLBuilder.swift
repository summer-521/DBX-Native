import Foundation

/// Shared SQL identifier quoting, literal escaping, and CSV formatting helpers.
/// Kept `nonisolated` so background tasks (e.g. export/import) can call them safely under Swift 6.
enum SQLBuilder {
    nonisolated static func quoteIdent(_ name: String, isPG: Bool) -> String {
        if isPG {
            return "\"\(name.replacingOccurrences(of: "\"", with: "\"\""))\""
        }
        return "`\(name.replacingOccurrences(of: "`", with: "``"))`"
    }

    nonisolated static func quoteIdent(_ name: String, engine: DatabaseEngine) -> String {
        quoteIdent(name, isPG: engine.usesDoubleQuoteIdentifiers)
    }

    nonisolated static func escapeStringBody(_ value: String, isPG: Bool) -> String {
        if isPG {
            return value
                .replacingOccurrences(of: "\0", with: "")
                .replacingOccurrences(of: "'", with: "''")
        }
        return value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\0", with: "\\0")
            .replacingOccurrences(of: "'", with: "''")
    }

    nonisolated static func escapeStringBody(_ value: String, engine: DatabaseEngine) -> String {
        escapeStringBody(value, isPG: engine.usesDoubleQuoteIdentifiers)
    }

    nonisolated static func sqlLiteral(_ value: String?, isPG: Bool) -> String {
        guard let value else { return "NULL" }
        return "'\(escapeStringBody(value, isPG: isPG))'"
    }

    nonisolated static func sqlLiteral(_ value: String?, engine: DatabaseEngine) -> String {
        sqlLiteral(value, isPG: engine.usesDoubleQuoteIdentifiers)
    }

    nonisolated static func escapeCSV(_ value: String) -> String {
        if value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
            return "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
        }
        return value
    }

    nonisolated static func qualifiedTableTarget(
        isPG: Bool,
        database: String,
        schema: String?,
        tableName: String
    ) -> String {
        if isPG {
            let trimmedSchema = schema?.trimmingCharacters(in: .whitespaces)
            let effectiveSchema = (trimmedSchema?.isEmpty == false) ? trimmedSchema! : "public"
            return "\(quoteIdent(effectiveSchema, isPG: true)).\(quoteIdent(tableName, isPG: true))"
        }
        return "\(quoteIdent(database, isPG: false)).\(quoteIdent(tableName, isPG: false))"
    }

    nonisolated static func qualifiedTableTarget(
        engine: DatabaseEngine,
        database: String,
        schema: String?,
        tableName: String
    ) -> String {
        if engine == .sqlite {
            let trimmedDB = database.trimmingCharacters(in: .whitespaces)
            let effectiveDB = trimmedDB.isEmpty ? "main" : trimmedDB
            return "\(quoteIdent(effectiveDB, isPG: true)).\(quoteIdent(tableName, isPG: true))"
        }
        return qualifiedTableTarget(
            isPG: engine == .postgresql,
            database: database,
            schema: schema,
            tableName: tableName
        )
    }
}
