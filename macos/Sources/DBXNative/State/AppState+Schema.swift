import AppKit
import Foundation
import UniformTypeIdentifiers

extension AppState {
    // MARK: - 建库、删库、删对象、清空表、删表

    func createDatabase(connection: ConnectionProfile, name: String, charset: String, collation: String) async {
        guard !blockIfSQLReadOnly(connection.id, action: "创建数据库") else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let isPG = connection.engine == .postgresql
        let sql: String
        if isPG {
            sql = "CREATE DATABASE \(quoteIdent(trimmed, isPG: true));"
        } else {
            sql = "CREATE DATABASE \(quoteIdent(trimmed, isPG: false)) CHARACTER SET \(charset) COLLATE \(collation);"
        }

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            _ = try await backend.executeSQL(connectionId: connection.id, sql: sql, database: nil, schema: nil)
            statusMessage = "已创建数据库 \(trimmed)"
            let dbs = try await backend.listDatabases(connectionId: connection.id)
            databasesByConnection[connection.id] = dbs
        } catch {
            errorMessage = formatError(error)
            statusMessage = "创建数据库失败"
        }
    }

    func alterMySQLDatabase(connection: ConnectionProfile, database: String, charset: String, collation: String) async throws {
        guard !blockIfSQLReadOnly(connection.id, action: "编辑数据库") else {
            throw NSError(domain: "DBX", code: 1, userInfo: [NSLocalizedDescriptionKey: "当前连接为只读模式，已阻止修改数据库。"])
        }
        let safeCharset = charset.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeCollation = collation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !safeCharset.isEmpty else { return }
        let collatePart = safeCollation.isEmpty ? "" : " COLLATE \(safeCollation)"
        let sql = "ALTER DATABASE \(quoteIdent(database, isPG: false)) CHARACTER SET \(safeCharset)\(collatePart);"

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        _ = try await backend.executeSQL(connectionId: connection.id, sql: sql, database: nil, schema: nil)
        statusMessage = "已更新数据库「\(database)」字符集为 \(safeCharset)\(safeCollation.isEmpty ? "" : " / \(safeCollation)")"
    }

    func alterPostgreSQLDatabase(connection: ConnectionProfile, database: String, comment: String, connectionLimit: Int?) async throws {
        guard !blockIfSQLReadOnly(connection.id, action: "编辑数据库") else {
            throw NSError(domain: "DBX", code: 1, userInfo: [NSLocalizedDescriptionKey: "当前连接为只读模式，已阻止修改数据库。"])
        }
        let quotedDB = quoteIdent(database, isPG: true)
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        let trimmedComment = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        let commentSQL = trimmedComment.isEmpty
            ? "COMMENT ON DATABASE \(quotedDB) IS NULL;"
            : "COMMENT ON DATABASE \(quotedDB) IS \(SQLBuilder.sqlLiteral(trimmedComment, isPG: true));"
        _ = try await backend.executeSQL(connectionId: connection.id, sql: commentSQL, database: database, schema: nil)

        if let limit = connectionLimit {
            let limitSQL = "ALTER DATABASE \(quotedDB) WITH CONNECTION LIMIT \(limit);"
            _ = try await backend.executeSQL(connectionId: connection.id, sql: limitSQL, database: database, schema: nil)
        }
        statusMessage = "已更新数据库「\(database)」属性"
    }

    func requestDropDatabase(connection: ConnectionProfile, database: String) {
        guard !blockIfSQLReadOnly(connection.id, action: "删除数据库") else { return }
        let isPG = connection.engine == .postgresql
        let sql = "DROP DATABASE \(quoteIdent(database, isPG: isPG));"
        pendingDangerousSQL = sql
        pendingDangerousConnectionID = connection.id
        pendingDangerousDatabase = database
        pendingDangerousSchema = nil
        pendingDangerousTabID = nil
        dangerousSQLReason = "确认永久删除数据库「\(database)」吗？所有表和数据将不可恢复。"
    }

    func executeDropDatabaseSQL(connection: ConnectionProfile, sql: String, targetDatabase: String?) async {
        guard !blockIfSQLReadOnly(connection.id, action: "删除数据库") else { return }
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        let isPG = connection.engine == .postgresql
        do {
            if isPG {
                // PostgreSQL 不能在目标数据库自身上执行 DROP DATABASE，需切换到其他维护库并先终止目标库上的残留会话
                let targetName = targetDatabase ?? ""
                let configuredDB = connection.database.trimmingCharacters(in: .whitespacesAndNewlines)
                let maintenanceDB: String
                if !configuredDB.isEmpty && configuredDB.caseInsensitiveCompare(targetName) != .orderedSame {
                    maintenanceDB = configuredDB
                } else if targetName.caseInsensitiveCompare("postgres") != .orderedSame {
                    maintenanceDB = "postgres"
                } else {
                    maintenanceDB = "template1"
                }
                if !targetName.isEmpty {
                    let literal = SQLBuilder.sqlLiteral(targetName, isPG: true)
                    let terminateSQL = "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = \(literal) AND pid <> pg_backend_pid();"
                    _ = try? await backend.executeSQL(
                        connectionId: connection.id,
                        sql: terminateSQL,
                        database: maintenanceDB,
                        schema: nil
                    )
                }
                _ = try await backend.executeSQL(
                    connectionId: connection.id,
                    sql: sql,
                    database: maintenanceDB,
                    schema: nil
                )
            } else {
                _ = try await backend.executeSQL(
                    connectionId: connection.id,
                    sql: sql,
                    database: nil,
                    schema: nil
                )
            }

            if let targetName = targetDatabase, !targetName.isEmpty {
                openedDatabaseKeys.remove(databaseKey(connectionID: connection.id, database: targetName))
                let dbPrefix = "\(connection.id)::\(targetName)::"
                objectsByDatabase = objectsByDatabase.filter { !$0.key.hasPrefix(dbPrefix) }
                schemasByDatabase.removeValue(forKey: "\(connection.id)::\(targetName)")
                if selectedProfileID == connection.id && selectedDatabase == targetName {
                    selectedDatabase = nil
                    selectedSchema = nil
                }
                statusMessage = "已删除数据库「\(targetName)」"
            } else {
                statusMessage = "已删除数据库"
            }

            let dbs = try await backend.listDatabases(connectionId: connection.id)
            databasesByConnection[connection.id] = dbs
        } catch {
            errorMessage = "删除数据库失败：\(formatError(error))"
            statusMessage = "删除数据库失败"
        }
    }

    func executeDropPGSchemaSQL(connectionID: String, database: String, sql: String) async {
        guard !blockIfSQLReadOnly(connectionID, action: "删除 Schema") else { return }
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            _ = try await backend.executeSQL(
                connectionId: connectionID,
                sql: sql,
                database: database,
                schema: nil
            )
            statusMessage = "已删除 Schema"
            await loadDatabaseSchemas(connectionID: connectionID, database: database, forceRefresh: true)
        } catch {
            errorMessage = "删除 Schema 失败：\(formatError(error))"
            statusMessage = "删除 Schema 失败"
        }
    }

    func requestDropObject(
        connectionID: String,
        database: String,
        schema: String? = nil,
        object: DatabaseObjectItem
    ) {
        guard !blockIfSQLReadOnly(connectionID, action: "删除\(object.kind.displayName)") else { return }
        let isPG = isPostgreSQL(connectionID: connectionID)
        let sql: String
        if object.kind == .trigger && isPG {
            let parsedTable: String? = {
                guard let comment = object.comment,
                      let onRange = comment.range(of: " ON ", options: [.caseInsensitive, .backwards])
                else { return nil }
                let tbl = comment[onRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                return tbl.isEmpty ? nil : tbl
            }()
            guard let tableName = parsedTable else {
                errorMessage = "无法解析该触发器所属的表名，请手动在 SQL 编辑器执行 DROP TRIGGER ... ON <table>;"
                return
            }
            let tableTarget = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: tableName)
            sql = "DROP TRIGGER \(quoteIdent(object.name, isPG: true)) ON \(tableTarget);"
        } else if object.kind == .view && isPG && (object.engine?.lowercased().contains("materialized") == true || object.comment?.lowercased().contains("materialized") == true) {
            let target = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: object.name)
            sql = "DROP MATERIALIZED VIEW \(target);"
        } else {
            let target = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: object.name)
            let keyword: String
            switch object.kind {
            case .table: keyword = "TABLE"
            case .view: keyword = "VIEW"
            case .procedure: keyword = "PROCEDURE"
            case .function: keyword = "FUNCTION"
            case .sequence: keyword = "SEQUENCE"
            case .trigger: keyword = "TRIGGER"
            case .event: keyword = "EVENT"
            }
            if isPG && (object.kind == .function || object.kind == .procedure),
               let sig = object.engine?.trimmingCharacters(in: .whitespacesAndNewlines),
               sig.hasPrefix("(") && sig.hasSuffix(")")
            {
                sql = "DROP \(keyword) \(target)\(sig);"
            } else {
                sql = "DROP \(keyword) \(target);"
            }
        }
        pendingDangerousSQL = sql
        pendingDangerousConnectionID = connectionID
        pendingDangerousDatabase = database
        pendingDangerousSchema = schema
        dangerousSQLReason = "确认永久删除\(object.kind.displayName)「\(object.name)」吗？此操作不可恢复。"
    }

    // MARK: - M5-04 PG Schema、可编程对象生命周期与 M5-07 表维护

    func createPGSchema(connectionID: String, database: String, schemaName: String) async {
        guard !blockIfSQLReadOnly(connectionID, action: "新建 Schema") else { return }
        let trimmed = schemaName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let sql = "CREATE SCHEMA \(quoteIdent(trimmed, isPG: true));"
        do {
            _ = try await backend.executeSQL(connectionId: connectionID, sql: sql, database: database, schema: nil)
            statusMessage = "已创建 Schema「\(trimmed)」"
            await loadDatabaseSchemas(connectionID: connectionID, database: database, forceRefresh: true)
        } catch {
            errorMessage = "创建 Schema 失败：\(formatError(error))"
        }
    }

    func renamePGSchema(connectionID: String, database: String, oldName: String, newName: String) async {
        guard !blockIfSQLReadOnly(connectionID, action: "重命名 Schema") else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != oldName else { return }
        let sql = "ALTER SCHEMA \(quoteIdent(oldName, isPG: true)) RENAME TO \(quoteIdent(trimmed, isPG: true));"
        do {
            _ = try await backend.executeSQL(connectionId: connectionID, sql: sql, database: database, schema: nil)
            statusMessage = "已重命名 Schema：\(oldName) → \(trimmed)"
            await loadDatabaseSchemas(connectionID: connectionID, database: database, forceRefresh: true)
        } catch {
            errorMessage = "重命名 Schema 失败：\(formatError(error))"
        }
    }

    func requestDropPGSchema(connectionID: String, database: String, schemaName: String, cascade: Bool = false) {
        guard !blockIfSQLReadOnly(connectionID, action: "删除 Schema") else { return }
        let suffix = cascade ? " CASCADE" : ""
        pendingDangerousSQL = "DROP SCHEMA \(quoteIdent(schemaName, isPG: true))\(suffix);"
        pendingDangerousConnectionID = connectionID
        pendingDangerousDatabase = database
        pendingDangerousSchema = nil
        dangerousSQLReason = "确认永久删除 PostgreSQL Schema「\(schemaName)」\(cascade ? "及其所有级联对象" : "")吗？此操作不可恢复。"
    }

    func refreshMaterializedView(connectionID: String, database: String, schema: String?, viewName: String, concurrently: Bool = false) async {
        guard !blockIfSQLReadOnly(connectionID, action: "刷新物化视图") else { return }
        let target = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: viewName)
        let sql = "REFRESH MATERIALIZED VIEW \(concurrently ? "CONCURRENTLY " : "")\(target);"
        let busyToken = beginBusy()
        defer { endBusy(busyToken) }
        do {
            _ = try await backend.executeSQL(connectionId: connectionID, sql: sql, database: database, schema: schema)
            statusMessage = "已刷新物化视图 \(viewName)"
        } catch {
            errorMessage = "刷新物化视图失败：\(formatError(error))"
        }
    }

    func resetSequenceValue(connectionID: String, database: String, schema: String?, sequenceName: String, newValue: Int64) async {
        guard !blockIfSQLReadOnly(connectionID, action: "重置序列") else { return }
        let target = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: sequenceName)
        let escTarget = target.replacingOccurrences(of: "'", with: "''")
        let sql = "SELECT setval('\(escTarget)', \(newValue), true);"
        do {
            _ = try await backend.executeSQL(connectionId: connectionID, sql: sql, database: database, schema: schema)
            statusMessage = "已将序列 \(sequenceName) 重置为 \(newValue)"
        } catch {
            errorMessage = "重置序列失败：\(formatError(error))"
        }
    }

    func openNewObjectTemplate(connectionID: String, database: String, schema: String?, kind: DatabaseObjectKind) {
        let isPG = isPostgreSQL(connectionID: connectionID)
        let isSQLite = isSQLite(connectionID: connectionID)
        let prefix = isPG ? "\(quoteIdent(schema ?? "public", isPG: true))." : (isSQLite ? "" : "\(quoteIdent(database, isPG: false)).")
        let sql: String
        switch kind {
        case .view:
            sql = "CREATE OR REPLACE VIEW \(prefix)new_view AS\nSELECT 1 AS id;"
        case .function:
            sql = isPG
                ? "CREATE OR REPLACE FUNCTION \(prefix)new_function(p_input integer)\nRETURNS integer\nLANGUAGE plpgsql\nAS $$\nBEGIN\n    RETURN p_input;\nEND;\n$$;"
                : "CREATE FUNCTION \(prefix)new_function(p_input INT)\nRETURNS INT\nDETERMINISTIC\nBEGIN\n    RETURN p_input;\nEND;"
        case .procedure:
            sql = isPG
                ? "CREATE OR REPLACE PROCEDURE \(prefix)new_procedure(p_input integer)\nLANGUAGE plpgsql\nAS $$\nBEGIN\n    RAISE NOTICE 'input=%', p_input;\nEND;\n$$;"
                : "CREATE PROCEDURE \(prefix)new_procedure(IN p_input INT)\nBEGIN\n    SELECT p_input;\nEND;"
        case .trigger:
            sql = isPG
                ? "CREATE TRIGGER trg_new\nBEFORE INSERT ON \(prefix)target_table\nFOR EACH ROW\nEXECUTE FUNCTION \(prefix)trigger_fn();"
                : "CREATE TRIGGER \(prefix)trg_new\nBEFORE INSERT ON \(prefix)target_table\nFOR EACH ROW\nBEGIN\n    -- trigger body\nEND;"
        case .sequence:
            sql = "CREATE SEQUENCE \(prefix)new_seq\n    START WITH 1\n    INCREMENT BY 1\n    NO MINVALUE\n    NO MAXVALUE\n    CACHE 1;"
        case .event:
            sql = "CREATE EVENT \(prefix)ev_new\nON SCHEDULE EVERY 1 HOUR\nDO\nBEGIN\n    -- event body\nEND;"
        case .table:
            sql = "CREATE TABLE \(prefix)new_table (\n    id BIGINT PRIMARY KEY\n);"
        }
        openSQLInNewTab(
            title: "新建\(kind.displayName)",
            sql: sql,
            connectionID: connectionID,
            database: database,
            schema: schema
        )
    }

    func runTableMaintenance(connectionID: String, database: String, schema: String?, tableName: String, action: String) async {
        let normalizedAction = action.uppercased()
        if normalizedAction != "INTEGRITY" {
            guard !blockIfSQLReadOnly(connectionID, action: "表维护（\(action)）") else { return }
        }
        let isPG = isPostgreSQL(connectionID: connectionID)
        let isSQLite = isSQLite(connectionID: connectionID)
        let target = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: tableName)
        let sql: String
        switch normalizedAction {
        case "VACUUM":
            sql = isSQLite ? "VACUUM;" : "VACUUM (ANALYZE) \(target);"
        case "ANALYZE":
            sql = isPG ? "ANALYZE \(target);" : (isSQLite ? "ANALYZE \(target);" : "ANALYZE TABLE \(target);")
        case "OPTIMIZE":
            sql = isPG ? "VACUUM FULL \(target);" : (isSQLite ? "VACUUM;" : "OPTIMIZE TABLE \(target);")
        case "INTEGRITY":
            sql = isSQLite ? "PRAGMA integrity_check;" : "CHECK TABLE \(target);"
        default:
            return
        }
        let queryID = UUID().uuidString
        let taskID = registerTrackedTask(title: "\(action) \(tableName)", kind: "表维护", detail: sql)
        let backend = self.backend
        let worker = Task { @MainActor [weak self] in
            guard let self else { return }
            let busyToken = self.beginBusy()
            defer { self.endBusy(busyToken) }
            do {
                let res = try await withTaskCancellationHandler {
                    try await backend.executeSQL(
                        connectionId: connectionID,
                        sql: sql,
                        database: database,
                        schema: schema,
                        queryId: queryID
                    )
                } onCancel: {
                    Task { await backend.cancelQuery(queryId: queryID) }
                }
                let msg = "表维护完成：\(action) \(tableName)（耗时 \(res.executionTimeMs) ms）"
                self.statusMessage = msg
                self.finishBackgroundTask(taskID, status: .completed, detail: msg)
            } catch is CancellationError {
                self.statusMessage = "已取消表维护：\(action) \(tableName)"
                self.finishBackgroundTask(taskID, status: .cancelled, detail: "已取消")
            } catch {
                let err = self.formatError(error)
                self.errorMessage = "表维护失败：\(err)"
                self.finishBackgroundTask(taskID, status: .failed, detail: err)
            }
        }
        attachHandle(worker, toBackgroundTask: taskID)
        await worker.value
    }

    func requestTruncateTable(connectionID: String, database: String, schema: String? = nil, tableName: String) {
        guard !blockIfSQLReadOnly(connectionID, action: "清空表") else { return }
        let target = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: tableName)
        let sql = isSQLite(connectionID: connectionID)
            ? "DELETE FROM \(target);"
            : "TRUNCATE TABLE \(target);"
        pendingDangerousSQL = sql
        pendingDangerousConnectionID = connectionID
        pendingDangerousDatabase = database
        pendingDangerousSchema = schema
        dangerousSQLReason = "确认清空表「\(tableName)」的全部数据吗？此操作不可恢复。"
    }

    func requestDropTable(connectionID: String, database: String, schema: String? = nil, tableName: String) {
        guard !blockIfSQLReadOnly(connectionID, action: "删除表") else { return }
        let target = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: tableName)
        let sql = "DROP TABLE \(target);"
        pendingDangerousSQL = sql
        pendingDangerousConnectionID = connectionID
        pendingDangerousDatabase = database
        pendingDangerousSchema = schema
        dangerousSQLReason = "确认永久删除表「\(tableName)」吗？表结构和全部数据将无法恢复。"
    }

    func requestClearTable(connectionID: String, database: String, schema: String? = nil, tableName: String) {
        guard !blockIfSQLReadOnly(connectionID, action: "清空表记录") else { return }
        let target = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: tableName)
        let sql = "DELETE FROM \(target);"
        pendingDangerousSQL = sql
        pendingDangerousConnectionID = connectionID
        pendingDangerousDatabase = database
        pendingDangerousSchema = schema
        dangerousSQLReason = "确认清空表「\(tableName)」的所有记录（DELETE）吗？"
    }

    func requestBatchClearTables(connectionID: String, database: String, schema: String? = nil, tableNames: [String]) {
        guard !tableNames.isEmpty else { return }
        guard !blockIfSQLReadOnly(connectionID, action: "批量清空表") else { return }
        let stmts = tableNames.map { tbl in
            let target = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: tbl)
            return "DELETE FROM \(target);"
        }
        pendingDangerousSQL = stmts.joined(separator: "\n")
        pendingDangerousConnectionID = connectionID
        pendingDangerousDatabase = database
        pendingDangerousSchema = schema
        let preview = tableNames.prefix(5).joined(separator: "、") + (tableNames.count > 5 ? " 等" : "")
        dangerousSQLReason = "确认批量清空选中的 \(tableNames.count) 张表（\(preview)）的全部记录（DELETE）吗？"
    }

    func requestBatchTruncateTables(connectionID: String, database: String, schema: String? = nil, tableNames: [String]) {
        guard !tableNames.isEmpty else { return }
        guard !blockIfSQLReadOnly(connectionID, action: "批量截断表") else { return }
        let useDelete = isSQLite(connectionID: connectionID)
        let stmts = tableNames.map { tbl in
            let target = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: tbl)
            return useDelete ? "DELETE FROM \(target);" : "TRUNCATE TABLE \(target);"
        }
        pendingDangerousSQL = stmts.joined(separator: "\n")
        pendingDangerousConnectionID = connectionID
        pendingDangerousDatabase = database
        pendingDangerousSchema = schema
        let preview = tableNames.prefix(5).joined(separator: "、") + (tableNames.count > 5 ? " 等" : "")
        dangerousSQLReason = "确认批量截断选中的 \(tableNames.count) 张表（\(preview)）吗？全部数据将不可恢复。"
    }

    func requestBatchDropTables(connectionID: String, database: String, schema: String? = nil, tableNames: [String]) {
        guard !tableNames.isEmpty else { return }
        guard !blockIfSQLReadOnly(connectionID, action: "批量删除表") else { return }
        let stmts = tableNames.map { tbl in
            let target = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: tbl)
            return "DROP TABLE \(target);"
        }
        pendingDangerousSQL = stmts.joined(separator: "\n")
        pendingDangerousConnectionID = connectionID
        pendingDangerousDatabase = database
        pendingDangerousSchema = schema
        let preview = tableNames.prefix(5).joined(separator: "、") + (tableNames.count > 5 ? " 等" : "")
        dangerousSQLReason = "确认永久删除选中的 \(tableNames.count) 张表（\(preview)）吗？表结构和全部数据将无法恢复。"
    }

    func requestBatchDropObjects(connectionID: String, database: String, schema: String? = nil, objects: [DatabaseObjectItem]) {
        guard !objects.isEmpty else { return }
        guard !blockIfSQLReadOnly(connectionID, action: "批量删除对象") else { return }
        let isPG = isPostgreSQL(connectionID: connectionID)
        var stmts: [String] = []
        for obj in objects {
            if obj.kind == .trigger && isPG {
                guard let comment = obj.comment,
                      let onRange = comment.range(of: " ON ", options: [.caseInsensitive, .backwards])
                else {
                    errorMessage = "无法解析触发器「\(obj.name)」所属的表名，请手动在 SQL 编辑器执行 DROP TRIGGER。"
                    return
                }
                let tbl = comment[onRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !tbl.isEmpty else { continue }
                let tableTarget = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: tbl)
                stmts.append("DROP TRIGGER \(quoteIdent(obj.name, isPG: true)) ON \(tableTarget);")
            } else {
                let target = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: obj.name)
                let keyword: String
                switch obj.kind {
                case .table: keyword = "TABLE"
                case .view: keyword = "VIEW"
                case .procedure: keyword = "PROCEDURE"
                case .function: keyword = "FUNCTION"
                case .sequence: keyword = "SEQUENCE"
                case .trigger: keyword = "TRIGGER"
                case .event: keyword = "EVENT"
                }
                stmts.append("DROP \(keyword) \(target);")
            }
        }
        guard !stmts.isEmpty else { return }
        pendingDangerousSQL = stmts.joined(separator: "\n")
        pendingDangerousConnectionID = connectionID
        pendingDangerousDatabase = database
        pendingDangerousSchema = schema
        let preview = objects.prefix(5).map(\.name).joined(separator: "、") + (objects.count > 5 ? " 等" : "")
        dangerousSQLReason = "确认永久删除选中的 \(objects.count) 个对象（\(preview)）吗？此操作不可恢复。"
    }

    func openObjectDDL(connectionID: String, database: String, schema: String? = nil, object: DatabaseObjectItem) async {
        selectedProfileID = connectionID
        selectedDatabase = database
        let effectiveSchema = isPostgreSQL(connectionID: connectionID) ? (schema ?? selectedSchema ?? "public") : nil
        selectedSchema = effectiveSchema
        showingObjectBrowser = false
        activeDesignerID = nil

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            let ddl = try await backend.getObjectDDL(
                connectionId: connectionID,
                database: database,
                schema: effectiveSchema,
                objectName: object.name,
                objectType: object.kind.rawValue
            )
            let displayDDL = ddl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "-- 未获取到 \(object.name) 的 DDL 定义"
                : (ddl.hasSuffix(";") ? ddl : ddl + ";")

            let tab = SQLWorkspaceTab(
                title: "\(object.name) (DDL)",
                connectionID: connectionID,
                database: database,
                schema: effectiveSchema,
                tableName: nil,
                sqlText: displayDDL,
                statusMessage: "已加载 \(object.kind.displayName) DDL"
            )
            sqlTabs.append(tab)
            activeTabID = tab.id
            statusMessage = "已打开 \(object.name) 的 DDL 定义"
        } catch {
            errorMessage = formatError(error)
            statusMessage = "获取 DDL 失败"
        }
    }

    // MARK: - 可视化表设计器（新建表 / 编辑表结构）

    func openNewTableDesigner(connection: ConnectionProfile, database: String, schema: String? = nil) {
        selectedProfileID = connection.id
        selectedDatabase = database
        let effectiveSchema = connection.engine == .postgresql ? (schema ?? selectedSchema ?? "public") : nil
        selectedSchema = effectiveSchema
        let draft = TableDesignerDraft(
            isNewTable: true,
            connectionID: connection.id,
            database: database,
            schema: effectiveSchema,
            engine: connection.engine,
            originalTableName: nil,
            tableName: "",
            fields: [
                DesignerFieldRow(
                    originalName: nil,
                    originalSnapshot: nil,
                    name: "id",
                    baseType: "bigint",
                    length: "",
                    decimals: "",
                    notNull: true,
                    isPrimaryKey: true,
                    autoIncrement: true,
                    unsigned: false,
                    defaultValue: "",
                    comment: "主键 ID"
                )
            ]
        )
        designerTabs.append(draft)
        activeDesignerID = draft.id
        showingObjectBrowser = false
    }

    func openEditTableDesigner(
        connection: ConnectionProfile,
        database: String,
        schema: String? = nil,
        tableName: String
    ) async {
        selectedProfileID = connection.id
        selectedDatabase = database
        let effectiveSchema = connection.engine == .postgresql ? (schema ?? selectedSchema ?? "public") : nil
        selectedSchema = effectiveSchema

        if let existing = designerTabs.first(where: {
            !$0.isNewTable
                && $0.connectionID == connection.id
                && $0.database == database
                && $0.schema == effectiveSchema
                && $0.originalTableName == tableName
        }) {
            activeDesignerID = existing.id
            showingObjectBrowser = false
            return
        }

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            let draft = try await fetchTableDesignerDraft(
                connection: connection,
                database: database,
                schema: effectiveSchema,
                tableName: tableName
            )
            designerTabs.append(draft)
            activeDesignerID = draft.id
            showingObjectBrowser = false
            statusMessage = "已打开表设计器：\(tableName)"
        } catch {
            errorMessage = formatError(error)
            statusMessage = "加载表结构失败"
        }
    }

    private func fetchTableDesignerDraft(
        connection: ConnectionProfile,
        database: String,
        schema effectiveSchema: String?,
        tableName: String,
        preservingID: UUID? = nil
    ) async throws -> TableDesignerDraft {
        async let cols = backend.getColumns(
            connectionId: connection.id,
            database: database,
            schema: effectiveSchema,
            table: tableName
        )
        async let idxs = backend.listTableIndexes(
            connectionId: connection.id,
            database: database,
            schema: effectiveSchema,
            table: tableName
        )
        async let fks = backend.listTableForeignKeys(
            connectionId: connection.id,
            database: database,
            schema: effectiveSchema,
            table: tableName
        )
        let loadedCols = try await cols
        let loadedIdxs = try await idxs
        let loadedFKs = (try? await fks) ?? []

        let fieldRows = loadedCols.map { DesignerFieldRow.fromColumn($0) }
        let indexRows = loadedIdxs
            .filter { !$0.isPrimary }
            .map { idx in
                DesignerIndexRow(
                    originalName: idx.name,
                    originalSnapshot: "\(idx.name)|\(idx.columns.joined(separator: ","))|\(idx.isUnique ? "UNIQUE" : "NORMAL")|\(idx.indexType ?? "BTREE")",
                    name: idx.name,
                    columnsText: idx.columns.joined(separator: ", "),
                    indexKind: idx.isUnique ? "UNIQUE" : "NORMAL",
                    indexMethod: idx.indexType ?? "BTREE"
                )
            }
        let fkRows: [DesignerForeignKeyRow] = loadedFKs.map { fk in
            var row = DesignerForeignKeyRow(
                originalName: fk.name,
                originalSnapshot: nil,
                name: fk.name,
                columnName: fk.columns.joined(separator: ", "),
                referencedSchema: fk.referencedSchema,
                referencedTable: fk.referencedTable,
                referencedColumn: fk.referencedColumns.joined(separator: ", "),
                onDelete: fk.onDelete,
                onUpdate: fk.onUpdate
            )
            row.originalSnapshot = row.snapshotKey
            return row
        }

        let cacheKey = objectCacheKey(connectionID: connection.id, database: database, schema: effectiveSchema)
        let objMeta = (objectsByDatabase[cacheKey] ?? []).first { $0.name == tableName && $0.kind == .table }
        let tblComment = objMeta?.comment ?? ""
        let tblEngine = objMeta?.engine ?? "InnoDB"
        let tblCollation = objMeta?.collation ?? "utf8mb4_general_ci"
        let tblCharset = tblCollation.split(separator: "_").first.map(String.init) ?? "utf8mb4"
        let origPKs = loadedCols.filter(\.isPrimaryKey).map(\.name)
        let origPKConstraintName = loadedIdxs.first(where: \.isPrimary)?.name
        let origFieldOrder = fieldRows.map(\.name)

        var draft = TableDesignerDraft(
            isNewTable: false,
            connectionID: connection.id,
            database: database,
            schema: effectiveSchema,
            engine: connection.engine,
            originalTableName: tableName,
            tableName: tableName,
            originalTableComment: tblComment,
            tableComment: tblComment,
            originalStorageEngine: tblEngine,
            storageEngine: tblEngine,
            originalCharset: tblCharset,
            charset: tblCharset,
            originalCollation: tblCollation,
            collation: tblCollation,
            originalPrimaryKeyColumns: origPKs,
            originalPrimaryKeyConstraintName: origPKConstraintName,
            originalFieldOrder: origFieldOrder,
            fields: fieldRows,
            indexes: indexRows,
            foreignKeys: fkRows
        )
        if let preservingID {
            draft.id = preservingID
        }
        return draft
    }

    func closeDesignerTab(_ id: UUID, forceDiscard: Bool = false) {
        if !forceDiscard,
           let draft = designerTabs.first(where: { $0.id == id }),
           draft.hasUnsavedChanges {
            pendingGridDiscardPrompt = PendingGridDiscardPrompt(
                actionName: "关闭表设计器",
                message: "表设计器「\(draft.tabTitle)」存在尚未保存的表结构修改，关闭后这些修改将丢失。",
                onDiscard: { [weak self] in
                    self?.closeDesignerTab(id, forceDiscard: true)
                }
            )
            return
        }
        designerTabs.removeAll { $0.id == id }
        if activeDesignerID == id {
            activeDesignerID = designerTabs.last?.id
            if activeDesignerID == nil && activeTabID == nil {
                showingObjectBrowser = true
            }
        }
    }

    func saveTableDesigner(_ draft: TableDesignerDraft) async {
        guard !blockIfSQLReadOnly(draft.connectionID, action: "保存表结构修改") else { return }
        // 前置校验：空字段名与重复字段名
        var seenFieldNames: Set<String> = []
        var duplicateNames: [String] = []
        for field in draft.fields {
            let trimmed = field.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                errorMessage = "存在未命名的字段，请先填写字段名后再保存。"
                statusMessage = "表结构校验未通过"
                return
            }
            let key = trimmed.lowercased()
            if !seenFieldNames.insert(key).inserted, !duplicateNames.contains(trimmed) {
                duplicateNames.append(trimmed)
            }
        }
        if !duplicateNames.isEmpty {
            errorMessage = "存在重复的字段名：\(duplicateNames.joined(separator: "、"))，请修改后再保存。"
            statusMessage = "表结构校验未通过"
            return
        }

        let statements = draft.generateSQLStatements()
        guard !statements.isEmpty else {
            statusMessage = "当前表结构没有变更"
            return
        }

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            if draft.engine == .sqlite {
                var toggleForeignKeys = false
                let txStatements = statements.filter { raw in
                    let normalized = raw
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .trimmingCharacters(in: CharacterSet(charactersIn: ";"))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .uppercased()
                    if normalized == "PRAGMA FOREIGN_KEYS = OFF" || normalized == "PRAGMA FOREIGN_KEYS=OFF" {
                        toggleForeignKeys = true
                        return false
                    }
                    if normalized == "PRAGMA FOREIGN_KEYS = ON" || normalized == "PRAGMA FOREIGN_KEYS=ON" {
                        return false
                    }
                    if normalized == "BEGIN" || normalized == "BEGIN TRANSACTION" || normalized == "COMMIT" || normalized == "COMMIT TRANSACTION" {
                        return false
                    }
                    return !normalized.isEmpty
                }

                if toggleForeignKeys {
                    _ = try await backend.executeSQL(
                        connectionId: draft.connectionID,
                        sql: "PRAGMA foreign_keys = OFF;",
                        database: draft.database,
                        schema: draft.schema,
                        queryId: nil,
                        maxRows: nil
                    )
                }
                do {
                    if !txStatements.isEmpty {
                        _ = try await backend.executeSQLTransaction(
                            connectionId: draft.connectionID,
                            statements: txStatements,
                            database: draft.database,
                            schema: draft.schema
                        )
                    }
                } catch {
                    if toggleForeignKeys {
                        _ = try? await backend.executeSQL(
                            connectionId: draft.connectionID,
                            sql: "PRAGMA foreign_keys = ON;",
                            database: draft.database,
                            schema: draft.schema,
                            queryId: nil,
                            maxRows: nil
                        )
                    }
                    throw error
                }
                if toggleForeignKeys {
                    _ = try? await backend.executeSQL(
                        connectionId: draft.connectionID,
                        sql: "PRAGMA foreign_keys = ON;",
                        database: draft.database,
                        schema: draft.schema,
                        queryId: nil,
                        maxRows: nil
                    )
                }
            } else {
                _ = try await backend.executeSQLTransaction(
                    connectionId: draft.connectionID,
                    statements: statements,
                    database: draft.database,
                    schema: draft.schema
                )
            }
            if let origName = draft.originalTableName {
                let oldKey = tableCacheKey(connectionID: draft.connectionID, database: draft.database, schema: draft.schema, table: origName)
                columnsByTable.removeValue(forKey: oldKey)
            }
            let newKey = tableCacheKey(connectionID: draft.connectionID, database: draft.database, schema: draft.schema, table: draft.tableName)
            columnsByTable.removeValue(forKey: newKey)
            statusMessage = draft.isNewTable
                ? "已成功创建表「\(draft.tableName)」"
                : "已成功保存「\(draft.tableName)」的 \(statements.count) 项结构变更"
            await loadDatabaseObjects(
                connectionID: draft.connectionID,
                database: draft.database,
                schema: draft.schema,
                forceRefresh: true
            )

            if let conn = profile(for: draft.connectionID) {
                let effectiveSchema = conn.engine == .postgresql ? (draft.schema ?? "public") : draft.schema
                let refreshed = try await fetchTableDesignerDraft(
                    connection: conn,
                    database: draft.database,
                    schema: effectiveSchema,
                    tableName: draft.tableName,
                    preservingID: draft.id
                )
                if let idx = designerTabs.firstIndex(where: { $0.id == draft.id }) {
                    designerTabs[idx] = refreshed
                } else {
                    designerTabs.append(refreshed)
                }
                activeDesignerID = refreshed.id
                showingObjectBrowser = false
            }
        } catch {
            errorMessage = formatError(error)
            statusMessage = "保存表结构失败"
        }
    }

    // MARK: - 列快速增删、复制表、转储 SQL、运行 SQL 文件、批量导入

    func addColumn(name: String, dataType: String, isNullable: Bool, defaultValue: String, comment: String) async {
        guard let idx = activeTabIndex,
              let db = sqlTabs[idx].database,
              let table = sqlTabs[idx].tableName
        else { return }

        let targetTabID = sqlTabs[idx].id
        let connID = sqlTabs[idx].connectionID
        guard !blockIfSQLReadOnly(connID, action: "新增列") else { return }
        let schema = sqlTabs[idx].schema
        let connEngine = engine(for: connID)
        let isPG = connEngine == .postgresql
        let isSQLite = connEngine == .sqlite
        let doubleQuotes = connEngine.usesDoubleQuoteIdentifiers
        let target = qualifiedTableTarget(connectionID: connID, database: db, schema: schema, tableName: table)
        let colIdent = quoteIdent(name.trimmingCharacters(in: .whitespaces), isPG: doubleQuotes)
        let nullClause = isNullable ? "NULL" : "NOT NULL"
        let defTrim = defaultValue.trimmingCharacters(in: .whitespaces)
        let defClause = defTrim.isEmpty ? "" : " DEFAULT \(defTrim)"
        let commentTrim = comment.trimmingCharacters(in: .whitespaces)
        let commentClause = (!isPG && !isSQLite && !commentTrim.isEmpty) ? " COMMENT \(sqlLiteral(commentTrim, isPG: false))" : ""

        var stmts = ["ALTER TABLE \(target) ADD COLUMN \(colIdent) \(dataType) \(nullClause)\(defClause)\(commentClause);"]
        if isPG && !commentTrim.isEmpty {
            stmts.append("COMMENT ON COLUMN \(target).\(colIdent) IS \(sqlLiteral(commentTrim, isPG: true));")
        }

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            _ = try await backend.executeSQLTransaction(connectionId: connID, statements: stmts, database: db, schema: schema)
            statusMessage = "已新增列 \(name)"
            await loadCurrentTabIndexesAndDDL(tabID: targetTabID)
        } catch {
            errorMessage = formatError(error)
            statusMessage = "新增列失败"
        }
    }

    func dropColumn(name: String) async {
        guard let idx = activeTabIndex,
              let db = sqlTabs[idx].database,
              let table = sqlTabs[idx].tableName
        else { return }

        let targetTabID = sqlTabs[idx].id
        let connID = sqlTabs[idx].connectionID
        guard !blockIfSQLReadOnly(connID, action: "删除列") else { return }
        let schema = sqlTabs[idx].schema
        let connEngine = engine(for: connID)
        let target = qualifiedTableTarget(connectionID: connID, database: db, schema: schema, tableName: table)
        let colIdent = quoteIdent(name, isPG: connEngine.usesDoubleQuoteIdentifiers)
        let sql = "ALTER TABLE \(target) DROP COLUMN \(colIdent);"

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            _ = try await backend.executeSQL(connectionId: connID, sql: sql, database: db, schema: schema)
            statusMessage = "已删除列 \(name)"
            await loadCurrentTabIndexesAndDDL(tabID: targetTabID)
        } catch {
            errorMessage = formatError(error)
            statusMessage = "删除列失败"
        }
    }

    func renameTable(
        connectionID: String,
        database: String,
        schema: String? = nil,
        oldName: String,
        newName: String
    ) async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != oldName else { return }
        guard !blockIfSQLReadOnly(connectionID, action: "重命名表") else { return }

        let connEngine = engine(for: connectionID)
        let doubleQuotes = connEngine.usesDoubleQuoteIdentifiers
        let oldTarget = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: oldName)
        let newTarget = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: trimmed)
        let sql = doubleQuotes
            ? "ALTER TABLE \(oldTarget) RENAME TO \(quoteIdent(trimmed, isPG: true));"
            : "RENAME TABLE \(oldTarget) TO \(newTarget);"

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            _ = try await backend.executeSQL(connectionId: connectionID, sql: sql, database: database, schema: schema)
            let oldKey = tableCacheKey(connectionID: connectionID, database: database, schema: schema, table: oldName)
            let newKey = tableCacheKey(connectionID: connectionID, database: database, schema: schema, table: trimmed)
            columnsByTable.removeValue(forKey: oldKey)
            columnsByTable.removeValue(forKey: newKey)
            for idx in sqlTabs.indices where sqlTabs[idx].connectionID == connectionID
                && sqlTabs[idx].database == database
                && sqlTabs[idx].schema == schema
                && sqlTabs[idx].tableName == oldName {
                sqlTabs[idx].tableName = trimmed
                sqlTabs[idx].title = trimmed
                let whereTrimmed = sqlTabs[idx].filterWhere.trimmingCharacters(in: .whitespacesAndNewlines)
                let wherePart = whereTrimmed.isEmpty ? "" : "\nWHERE \(whereTrimmed)"
                let orderPart: String
                if let sortCol = sqlTabs[idx].sortColumn, !sortCol.isEmpty {
                    let dir = sqlTabs[idx].sortAscending ? "ASC" : "DESC"
                    orderPart = "\nORDER BY \(quoteIdent(sortCol, isPG: doubleQuotes)) \(dir)"
                } else {
                    orderPart = ""
                }
                let limit = sqlTabs[idx].pageSize
                let offset = sqlTabs[idx].pageIndex * limit
                let offsetPart = offset > 0 ? " OFFSET \(offset)" : ""
                sqlTabs[idx].sqlText = "SELECT *\nFROM \(newTarget)\(wherePart)\(orderPart)\nLIMIT \(limit)\(offsetPart);"
            }
            if selectedTable == oldName {
                selectedTable = trimmed
            }
            statusMessage = "已将表「\(oldName)」重命名为「\(trimmed)」"
            await loadDatabaseObjects(connectionID: connectionID, database: database, schema: schema, forceRefresh: true)
        } catch {
            errorMessage = formatError(error)
            statusMessage = "重命名表失败"
        }
    }

    func duplicateTable(
        connectionID: String,
        database: String,
        schema: String? = nil,
        tableName: String,
        includeData: Bool
    ) async {
        guard !blockIfSQLReadOnly(connectionID, action: "复制表") else { return }
        let connEngine = engine(for: connectionID)
        let isPG = connEngine == .postgresql
        let isSQLite = connEngine == .sqlite
        let copyName = "\(tableName)_copy"
        let src = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: tableName)
        let dst = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: copyName)

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            if isSQLite {
                let sql = includeData
                    ? "CREATE TABLE \(dst) AS SELECT * FROM \(src);"
                    : "CREATE TABLE \(dst) AS SELECT * FROM \(src) WHERE 1 = 0;"
                _ = try await backend.executeSQL(
                    connectionId: connectionID,
                    sql: sql,
                    database: database,
                    schema: schema
                )
            } else if isPG {
                if includeData {
                    _ = try await backend.executeSQLTransaction(
                        connectionId: connectionID,
                        statements: [
                            "CREATE TABLE \(dst) (LIKE \(src) INCLUDING ALL);",
                            "INSERT INTO \(dst) SELECT * FROM \(src);"
                        ],
                        database: database,
                        schema: schema
                    )
                } else {
                    _ = try await backend.executeSQL(
                        connectionId: connectionID,
                        sql: "CREATE TABLE \(dst) (LIKE \(src) INCLUDING ALL);",
                        database: database,
                        schema: schema
                    )
                }
            } else {
                _ = try await backend.executeSQL(connectionId: connectionID, sql: "CREATE TABLE \(dst) LIKE \(src);", database: database, schema: schema)
                if includeData {
                    _ = try await backend.executeSQL(connectionId: connectionID, sql: "INSERT INTO \(dst) SELECT * FROM \(src);", database: database, schema: schema)
                }
            }
            statusMessage = "已复制表为 \(copyName)"
            await loadDatabaseObjects(connectionID: connectionID, database: database, schema: schema, forceRefresh: true)
        } catch {
            errorMessage = formatError(error)
            statusMessage = "复制表失败"
        }
    }

    func dumpSQLFile(
        connectionID: String,
        database: String,
        schema: String? = nil,
        tableName: String?,
        includeData: Bool
    ) async {
        let panel = NSSavePanel()
        let suffix = includeData ? "struct_and_data" : "struct_only"
        let base = tableName ?? database
        panel.nameFieldStringValue = "\(base)_\(suffix).sql"
        panel.allowedContentTypes = [.plainText]

        guard panel.runModal() == .OK, let url = panel.url else { return }

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        let connEngine = engine(for: connectionID)
        let isPG = connEngine == .postgresql
        let isSQLite = connEngine == .sqlite
        let useDoubleQuotes = connEngine.usesDoubleQuoteIdentifiers

        do {
            let allObjects: [DatabaseObjectItem]
            let targetTables: [String]
            if let tableName {
                allObjects = []
                targetTables = [tableName]
            } else {
                allObjects = try await backend.listDatabaseObjects(connectionId: connectionID, database: database, schema: schema)
                targetTables = allObjects.filter { $0.kind == .table }.map(\.name)
            }

            FileManager.default.createFile(atPath: url.path, contents: nil)
            let fileHandle = try FileHandle(forWritingTo: url)
            defer { try? fileHandle.close() }

            func writeText(_ text: String) throws {
                if !text.isEmpty {
                    try fileHandle.write(contentsOf: Data(text.utf8))
                }
            }

            var header = ""
            header += "-- DBX Native SQL 转储（流式全量）\n"
            header += "-- 数据库: \(database)\n"
            if let schema, isPG {
                header += "-- Schema: \(schema)\n"
            }
            header += "-- 模式: \(includeData ? "结构和数据" : "仅结构")\n"
            header += "-- 生成时间: \(ISO8601DateFormatter().string(from: Date()))\n\n"
            if isSQLite {
                header += "PRAGMA foreign_keys = OFF;\n\n"
            } else if !isPG {
                header += "SET NAMES utf8mb4;\n"
                header += "SET FOREIGN_KEY_CHECKS = 0;\n\n"
            }
            try writeText(header)

            let pageSize = 2_000
            var totalExportedRows = 0

            // 1. 转储表结构与数据（分页流式写盘，无行数截断上限）
            for (tblIdx, tbl) in targetTables.enumerated() {
                statusMessage = "正在转储表 \(tbl)（\(tblIdx + 1)/\(targetTables.count)）…"
                let fullTarget = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: tbl)
                let tblIdent = isPG ? fullTarget : quoteIdent(tbl, isPG: useDoubleQuotes)

                let ddl = try await backend.getTableDDL(connectionId: connectionID, database: database, schema: schema, table: tbl)
                let normalizedDDL = ddl.trimmingCharacters(in: .whitespacesAndNewlines)
                var tableHeader = ""
                tableHeader += "-- ----------------------------\n"
                tableHeader += "-- Table structure for \(tbl)\n"
                tableHeader += "-- ----------------------------\n"
                tableHeader += "DROP TABLE IF EXISTS \(tblIdent);\n"
                tableHeader += normalizedDDL.hasSuffix(";") ? "\(normalizedDDL)\n\n" : "\(normalizedDDL);\n\n"
                try writeText(tableHeader)

                if includeData {
                    let cols = (try? await backend.getColumns(connectionId: connectionID, database: database, schema: schema, table: tbl)) ?? []
                    let pks = cols.filter(\.isPrimaryKey).map { quoteIdent($0.name, isPG: useDoubleQuotes) }
                    let orderClause = pks.isEmpty ? "" : " ORDER BY \(pks.joined(separator: ", "))"

                    var offset = 0
                    var tableRows = 0
                    var colListSQL = ""
                    var wroteRecordsBanner = false

                    while true {
                        let page = try await backend.executeSQL(
                            connectionId: connectionID,
                            sql: "SELECT * FROM \(fullTarget)\(orderClause) LIMIT \(pageSize) OFFSET \(offset);",
                            database: database,
                            schema: schema,
                            queryId: nil,
                            maxRows: UInt32(pageSize)
                        )
                        if page.rows.isEmpty {
                            break
                        }
                        if colListSQL.isEmpty {
                            colListSQL = page.columns.map { Self.staticQuoteIdent($0, isPG: useDoubleQuotes) }.joined(separator: ", ")
                        }
                        if !wroteRecordsBanner {
                            try writeText("-- ----------------------------\n-- Records of \(tbl)\n-- ----------------------------\n")
                            wroteRecordsBanner = true
                        }

                        let capturedColsCount = page.columns.count
                        let capturedColList = colListSQL
                        let capturedRows = page.rows
                        let chunkText: String = await Task.detached(priority: .userInitiated) {
                            var buf = String()
                            buf.reserveCapacity(capturedRows.count * 96)
                            let batchSize = 100
                            var i = 0
                            while i < capturedRows.count {
                                let end = min(i + batchSize, capturedRows.count)
                                buf.append("INSERT INTO \(tblIdent) (\(capturedColList)) VALUES\n")
                                for rIdx in i..<end {
                                    let row = capturedRows[rIdx]
                                    let vals = (0..<capturedColsCount).map { cIdx in
                                        Self.staticSQLLiteral(cIdx < row.count ? row[cIdx] : nil, isPG: useDoubleQuotes)
                                    }.joined(separator: ", ")
                                    buf.append("  (\(vals))")
                                    buf.append(rIdx + 1 < end ? ",\n" : ";\n")
                                }
                                i = end
                            }
                            return buf
                        }.value

                        try writeText(chunkText)
                        tableRows += page.rows.count
                        totalExportedRows += page.rows.count
                        statusMessage = "正在转储表 \(tbl)（\(tblIdx + 1)/\(targetTables.count)）：已写入 \(tableRows) 行…"

                        if page.rows.count < pageSize {
                            break
                        }
                        offset += pageSize
                    }

                    if wroteRecordsBanner {
                        try writeText("\n")
                    }
                }
            }

            // 2. 整库转储时，补齐视图、函数、存储过程、触发器与事件
            var extraObjectsCount = 0
            if tableName == nil {
                let isMySQLLike = !isPG && !isSQLite
                let orderedKinds: [(DatabaseObjectKind, String, Bool)] = [
                    (.sequence, "Sequence", false),
                    (.view, "View", false),
                    (.function, "Function", isMySQLLike),
                    (.procedure, "Procedure", isMySQLLike),
                    (.trigger, "Trigger", isMySQLLike),
                    (.event, "Event", isMySQLLike),
                ]

                for (kind, label, needsDelimiter) in orderedKinds {
                    let items = allObjects.filter { $0.kind == kind }
                    guard !items.isEmpty else { continue }
                    for item in items {
                        statusMessage = "正在转储\(kind.displayName) \(item.name)…"
                        let rawDDL = (try? await backend.getObjectDDL(
                            connectionId: connectionID,
                            database: database,
                            schema: schema,
                            objectName: item.name,
                            objectType: kind.rawValue
                        ))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        guard !rawDDL.isEmpty else { continue }

                        let objIdent = isPG
                            ? qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: item.name)
                            : quoteIdent(item.name, isPG: useDoubleQuotes)

                        var block = "-- ----------------------------\n"
                        block += "-- \(label) structure for \(item.name)\n"
                        block += "-- ----------------------------\n"
                        if kind == .view {
                            block += "DROP VIEW IF EXISTS \(objIdent);\n"
                        } else if kind == .sequence {
                            block += "DROP SEQUENCE IF EXISTS \(objIdent);\n"
                        } else if !isPG {
                            block += "DROP \(kind.rawValue) IF EXISTS \(objIdent);\n"
                        }

                        if needsDelimiter {
                            block += "DELIMITER ;;\n"
                            block += rawDDL.hasSuffix(";;") ? "\(rawDDL)\n" : "\(rawDDL);;\n"
                            block += "DELIMITER ;\n\n"
                        } else {
                            block += rawDDL.hasSuffix(";") ? "\(rawDDL)\n\n" : "\(rawDDL);\n\n"
                        }
                        try writeText(block)
                        extraObjectsCount += 1
                    }
                }
            }

            if isSQLite {
                try writeText("PRAGMA foreign_keys = ON;\n")
            } else if !isPG {
                try writeText("SET FOREIGN_KEY_CHECKS = 1;\n")
            }

            let extraNote = extraObjectsCount > 0 ? "、\(extraObjectsCount) 个视图/例程/触发器" : ""
            let rowsNote = includeData ? "，共 \(totalExportedRows) 行数据" : ""
            statusMessage = "已流式转储 SQL 文件：\(url.lastPathComponent)（\(targetTables.count) 张表\(extraNote)\(rowsNote)）"
        } catch {
            errorMessage = formatError(error)
            statusMessage = "转储 SQL 失败"
        }
    }

    func runSQLFile(connectionID: String, database: String, schema: String? = nil) async {
        guard !blockIfSQLReadOnly(connectionID, action: "运行 SQL 文件") else { return }
        runSQLFileTarget = RunSQLFileTarget(
            connectionID: connectionID,
            database: database,
            schema: schema
        )
    }

    func loadTargetColumnsForImport(
        connectionID: String,
        database: String,
        schema: String? = nil,
        tableName: String
    ) async -> [ColumnMetadata] {
        let key = tableCacheKey(connectionID: connectionID, database: database, schema: schema, table: tableName)
        if let cached = columnsByTable[key], !cached.isEmpty {
            return cached
        }
        if let loaded = try? await backend.getColumns(connectionId: connectionID, database: database, schema: schema, table: tableName) {
            cacheTableColumns(loaded, forKey: key)
            return loaded
        }
        return []
    }

    func importRowsIntoTable(
        connectionID: String,
        database: String,
        schema: String? = nil,
        tableName: String,
        columns: [String],
        rows: [[String?]],
        mode: ImportMode = .append,
        primaryKeyColumns: [String] = [],
        onProgress: (@MainActor (Int, Int) -> Void)? = nil
    ) async throws -> Int {
        if isReadOnlyConnection(connectionID) {
            throw DBXBackendError.queryFailed("当前连接已开启「只读模式」，已禁止导入写入数据。")
        }
        var seenCols = Set<String>()
        var duplicates: [String] = []
        for col in columns where !seenCols.insert(col).inserted && !duplicates.contains(col) {
            duplicates.append(col)
        }
        if !duplicates.isEmpty {
            throw NSError(
                domain: "DBXNative",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "目标字段存在重复映射：\(duplicates.joined(separator: "、"))"]
            )
        }

        let connEngine = engine(for: connectionID)
        let isPG = connEngine == .postgresql
        let target = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: tableName)
        let colList = columns.map { SQLBuilder.quoteIdent($0, engine: connEngine) }.joined(separator: ", ")
        let colIndexMap = Dictionary(columns.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })

        if mode == .appendOrUpdate && isPG && primaryKeyColumns.isEmpty {
            throw DBXBackendError.queryFailed("PostgreSQL 追加/更新模式必须至少指定一个主键列。")
        }
        if mode == .update {
            let nonPKCols = columns.filter { !primaryKeyColumns.contains($0) }
            guard !primaryKeyColumns.isEmpty, !nonPKCols.isEmpty else {
                throw DBXBackendError.queryFailed("更新模式需要指定至少一个主键列和至少一个非主键更新列。")
            }
        }
        if mode == .delete && primaryKeyColumns.isEmpty {
            throw DBXBackendError.queryFailed("删除模式需要指定至少一个主键列。")
        }

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            let chunkRowLimit = 500
            let totalRows = rows.count
            let nonPKCols = columns.filter { !primaryKeyColumns.contains($0) }

            if mode == .copy && totalRows == 0 {
                _ = try await backend.executeSQLTransaction(
                    connectionId: connectionID,
                    statements: ["DELETE FROM \(target);"],
                    database: database,
                    schema: schema
                )
            }

            var processed = 0
            for chunkStart in stride(from: 0, to: totalRows, by: chunkRowLimit) {
                let chunkEnd = min(chunkStart + chunkRowLimit, totalRows)
                let chunkRows = Array(rows[chunkStart..<chunkEnd])
                let includeCopyDelete = (mode == .copy && chunkStart == 0)

                let statements: [String] = await Task.detached(priority: .userInitiated) {
                    Self.buildImportStatements(
                        target: target,
                        colList: colList,
                        columns: columns,
                        nonPKCols: nonPKCols,
                        primaryKeyColumns: primaryKeyColumns,
                        colIndexMap: colIndexMap,
                        chunkRows: chunkRows,
                        mode: mode,
                        engine: connEngine,
                        includeCopyDelete: includeCopyDelete
                    )
                }.value

                _ = try await backend.executeSQLTransaction(
                    connectionId: connectionID,
                    statements: statements,
                    database: database,
                    schema: schema
                )
                processed = chunkEnd
                statusMessage = "正在导入：\(processed) / \(totalRows) 行..."
                onProgress?(processed, totalRows)
            }

            statusMessage = "已成功执行导入（处理 \(rows.count) 行）"
            await loadDatabaseObjects(connectionID: connectionID, database: database, schema: schema, forceRefresh: true)
            if activeTab?.connectionID == connectionID,
               activeTab?.database == database,
               activeTab?.tableName == tableName {
                await refreshCurrentTableData()
            }
            return rows.count
        } catch {
            errorMessage = formatError(error)
            statusMessage = "导入数据失败"
            throw error
        }
    }

    /// 流式分块导入（由调用方按块提供已映射行，避免大文件一次性占用全量内存）
    func importStreamedChunksIntoTable(
        connectionID: String,
        database: String,
        schema: String?,
        tableName: String,
        columns: [String],
        totalExpectedRows: Int?,
        mode: ImportMode,
        primaryKeyColumns: [String],
        nextChunk: @Sendable () async throws -> [[String?]]?,
        onProgress: (@MainActor (Int, Int?) -> Void)? = nil
    ) async throws -> Int {
        guard !blockIfSQLReadOnly(connectionID, action: "导入数据") else {
            throw DBXBackendError.queryFailed("当前连接已开启「只读模式」，已禁止导入数据操作。")
        }
        guard !columns.isEmpty else {
            throw DBXBackendError.queryFailed("未选择任何可导入的列。")
        }
        guard Set(columns).count == columns.count else {
            throw DBXBackendError.queryFailed("存在重复的目标列映射，请先修改映射后再导入。")
        }

        let connEngine = engine(for: connectionID)
        let isPG = connEngine == .postgresql
        let useDoubleQuotes = connEngine.usesDoubleQuoteIdentifiers
        let target = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: tableName)
        let colList = columns.map { quoteIdent($0, isPG: useDoubleQuotes) }.joined(separator: ", ")
        let colIndexMap = Dictionary(columns.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let nonPKCols = columns.filter { !primaryKeyColumns.contains($0) }

        if mode == .appendOrUpdate && (isPG || connEngine == .sqlite) && primaryKeyColumns.isEmpty {
            throw DBXBackendError.queryFailed("\(connEngine.displayName) 追加/更新模式必须至少指定一个主键列。")
        }
        if mode == .update {
            guard !primaryKeyColumns.isEmpty, !nonPKCols.isEmpty else {
                throw DBXBackendError.queryFailed("更新模式需要指定至少一个主键列和至少一个非主键更新列。")
            }
        }
        if mode == .delete && primaryKeyColumns.isEmpty {
            throw DBXBackendError.queryFailed("删除模式需要指定至少一个主键列。")
        }

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            var processed = 0
            var isFirstChunk = true

            while let chunkRows = try await nextChunk() {
                try Task.checkCancellation()
                guard !chunkRows.isEmpty else { continue }
                let includeCopyDelete = (mode == .copy && isFirstChunk)
                isFirstChunk = false

                let statements: [String] = await Task.detached(priority: .userInitiated) {
                    Self.buildImportStatements(
                        target: target,
                        colList: colList,
                        columns: columns,
                        nonPKCols: nonPKCols,
                        primaryKeyColumns: primaryKeyColumns,
                        colIndexMap: colIndexMap,
                        chunkRows: chunkRows,
                        mode: mode,
                        engine: connEngine,
                        includeCopyDelete: includeCopyDelete
                    )
                }.value

                _ = try await backend.executeSQLTransaction(
                    connectionId: connectionID,
                    statements: statements,
                    database: database,
                    schema: schema
                )
                processed += chunkRows.count
                if let totalExpectedRows {
                    statusMessage = "正在导入：\(processed) / \(totalExpectedRows) 行..."
                } else {
                    statusMessage = "正在流式导入：已处理 \(processed) 行..."
                }
                onProgress?(processed, totalExpectedRows)
            }

            if mode == .copy && isFirstChunk {
                _ = try await backend.executeSQLTransaction(
                    connectionId: connectionID,
                    statements: ["DELETE FROM \(target);"],
                    database: database,
                    schema: schema
                )
            }

            statusMessage = "已成功执行导入（处理 \(processed) 行）"
            await loadDatabaseObjects(connectionID: connectionID, database: database, schema: schema, forceRefresh: true)
            if activeTab?.connectionID == connectionID,
               activeTab?.database == database,
               activeTab?.tableName == tableName {
                await refreshCurrentTableData()
            }
            return processed
        } catch is CancellationError {
            statusMessage = "已取消导入数据"
            throw CancellationError()
        } catch {
            errorMessage = formatError(error)
            statusMessage = "导入数据失败"
            throw error
        }
    }

    private nonisolated static func buildImportStatements(
        target: String,
        colList: String,
        columns: [String],
        nonPKCols: [String],
        primaryKeyColumns: [String],
        colIndexMap: [String: Int],
        chunkRows: [[String?]],
        mode: ImportMode,
        engine: DatabaseEngine,
        includeCopyDelete: Bool
    ) -> [String] {
        let isPG = engine == .postgresql
        let isSQLite = engine == .sqlite
        let useDoubleQuotes = engine.usesDoubleQuoteIdentifiers
        let batchSize = 100
        var stmts: [String] = []
        if includeCopyDelete {
            stmts.append("DELETE FROM \(target);")
        }

        switch mode {
        case .copy, .append:
            for start in stride(from: 0, to: chunkRows.count, by: batchSize) {
                let end = min(start + batchSize, chunkRows.count)
                let valueGroups = chunkRows[start..<end].map { row -> String in
                    let vals = (0..<columns.count).map { i -> String in
                        Self.staticSQLLiteral(i < row.count ? row[i] : nil, isPG: useDoubleQuotes)
                    }
                    return "(\(vals.joined(separator: ", ")))"
                }
                stmts.append("INSERT INTO \(target) (\(colList)) VALUES \(valueGroups.joined(separator: ", "));")
            }

        case .appendIgnore:
            for start in stride(from: 0, to: chunkRows.count, by: batchSize) {
                let end = min(start + batchSize, chunkRows.count)
                let valueGroups = chunkRows[start..<end].map { row -> String in
                    let vals = (0..<columns.count).map { i -> String in
                        Self.staticSQLLiteral(i < row.count ? row[i] : nil, isPG: useDoubleQuotes)
                    }
                    return "(\(vals.joined(separator: ", ")))"
                }
                if isPG {
                    let conflictTarget = primaryKeyColumns.isEmpty
                        ? ""
                        : "(\(primaryKeyColumns.map { Self.staticQuoteIdent($0, isPG: true) }.joined(separator: ", "))) "
                    stmts.append("INSERT INTO \(target) (\(colList)) VALUES \(valueGroups.joined(separator: ", ")) ON CONFLICT \(conflictTarget)DO NOTHING;")
                } else if isSQLite {
                    stmts.append("INSERT OR IGNORE INTO \(target) (\(colList)) VALUES \(valueGroups.joined(separator: ", "));")
                } else {
                    stmts.append("INSERT IGNORE INTO \(target) (\(colList)) VALUES \(valueGroups.joined(separator: ", "));")
                }
            }

        case .appendOrUpdate:
            for start in stride(from: 0, to: chunkRows.count, by: batchSize) {
                let end = min(start + batchSize, chunkRows.count)
                let valueGroups = chunkRows[start..<end].map { row -> String in
                    let vals = (0..<columns.count).map { i -> String in
                        Self.staticSQLLiteral(i < row.count ? row[i] : nil, isPG: useDoubleQuotes)
                    }
                    return "(\(vals.joined(separator: ", ")))"
                }
                if isPG || isSQLite {
                    let pkList = primaryKeyColumns.map { Self.staticQuoteIdent($0, isPG: true) }.joined(separator: ", ")
                    if nonPKCols.isEmpty {
                        stmts.append("INSERT INTO \(target) (\(colList)) VALUES \(valueGroups.joined(separator: ", ")) ON CONFLICT (\(pkList)) DO NOTHING;")
                    } else {
                        let excludedPrefix = isSQLite ? "excluded" : "EXCLUDED"
                        let updates = nonPKCols.map { col in
                            let q = Self.staticQuoteIdent(col, isPG: true)
                            return "\(q) = \(excludedPrefix).\(q)"
                        }.joined(separator: ", ")
                        stmts.append("INSERT INTO \(target) (\(colList)) VALUES \(valueGroups.joined(separator: ", ")) ON CONFLICT (\(pkList)) DO UPDATE SET \(updates);")
                    }
                } else {
                    if nonPKCols.isEmpty {
                        stmts.append("INSERT IGNORE INTO \(target) (\(colList)) VALUES \(valueGroups.joined(separator: ", "));")
                    } else {
                        let updates = nonPKCols.map { col in
                            let q = Self.staticQuoteIdent(col, isPG: false)
                            return "\(q) = VALUES(\(q))"
                        }.joined(separator: ", ")
                        stmts.append("INSERT INTO \(target) (\(colList)) VALUES \(valueGroups.joined(separator: ", ")) ON DUPLICATE KEY UPDATE \(updates);")
                    }
                }
            }

        case .update:
            for row in chunkRows {
                let setClauses = nonPKCols.map { col -> String in
                    let val = colIndexMap[col].flatMap { $0 < row.count ? row[$0] : nil }
                    return "\(Self.staticQuoteIdent(col, isPG: useDoubleQuotes)) = \(Self.staticSQLLiteral(val, isPG: useDoubleQuotes))"
                }.joined(separator: ", ")
                let whereClauses = primaryKeyColumns.map { pk -> String in
                    let val = colIndexMap[pk].flatMap { $0 < row.count ? row[$0] : nil }
                    let q = Self.staticQuoteIdent(pk, isPG: useDoubleQuotes)
                    return val.map { "\(q) = \(Self.staticSQLLiteral($0, isPG: useDoubleQuotes))" } ?? "\(q) IS NULL"
                }.joined(separator: " AND ")
                stmts.append("UPDATE \(target) SET \(setClauses) WHERE \(whereClauses);")
            }

        case .delete:
            for row in chunkRows {
                let whereClauses = primaryKeyColumns.map { pk -> String in
                    let val = colIndexMap[pk].flatMap { $0 < row.count ? row[$0] : nil }
                    let q = Self.staticQuoteIdent(pk, isPG: useDoubleQuotes)
                    return val.map { "\(q) = \(Self.staticSQLLiteral($0, isPG: useDoubleQuotes))" } ?? "\(q) IS NULL"
                }.joined(separator: " AND ")
                stmts.append("DELETE FROM \(target) WHERE \(whereClauses);")
            }
        }
        return stmts
    }
}
