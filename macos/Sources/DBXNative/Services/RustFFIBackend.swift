import DBXFFI
import Foundation

/// Production backend backed by the `dbx` Rust core via UniFFI (`libdbx_ffi`).
final class RustFFIBackend: DBXBackend, @unchecked Sendable {
    private let engine = DbxNativeEngine()

    func connect(profile: ConnectionProfile, password: String, sshPassword: String?, sshPassphrase: String?) async throws -> String {
        try await engine.connect(config: toNativeConfig(profile, password: password, sshPassword: sshPassword, sshPassphrase: sshPassphrase))
    }

    func disconnect(connectionId: String) async {
        await engine.disconnect(connectionId: connectionId)
    }

    func testConnection(profile: ConnectionProfile, password: String, sshPassword: String?, sshPassphrase: String?, redisSentinelPassword: String?, httpTunnelToken: String?) async throws -> String {
        try await engine.testConnection(config: toNativeConfig(profile, password: password, sshPassword: sshPassword, sshPassphrase: sshPassphrase, redisSentinelPasswordOverride: redisSentinelPassword, httpTunnelTokenOverride: httpTunnelToken))
    }

    func listDatabases(connectionId: String) async throws -> [DatabaseNode] {
        let items = try await engine.listDatabases(connectionId: connectionId)
        return items.map {
            DatabaseNode(name: $0.name, sizeBytes: $0.sizeBytes, comment: $0.comment)
        }
    }

    func listSchemas(connectionId: String, database: String) async throws -> [String] {
        try await engine.listSchemas(connectionId: connectionId, database: database)
    }

    func listTables(connectionId: String, database: String, schema: String?) async throws -> [TableNode] {
        let items = try await engine.listTables(connectionId: connectionId, database: database, schema: schema)
        return items.map {
            TableNode(name: $0.name, tableType: $0.tableType, comment: $0.comment)
        }
    }

    func listDatabaseObjects(connectionId: String, database: String, schema: String?) async throws -> [DatabaseObjectItem] {
        let items = try await engine.listDatabaseObjects(
            connectionId: connectionId,
            database: database,
            schema: schema
        )
        return items.map { item in
            let kind = DatabaseObjectKind(rawValue: item.objectType.uppercased()) ?? .table
            return DatabaseObjectItem(
                name: item.name,
                kind: kind,
                engine: item.engine,
                rowCount: item.rowCount,
                comment: item.comment,
                sizeBytes: item.sizeBytes,
                createdAt: item.createdAt,
                updatedAt: item.updatedAt,
                collation: item.collation
            )
        }
    }

    func getColumns(connectionId: String, database: String, schema: String?, table: String) async throws -> [ColumnMetadata] {
        let items = try await engine.getColumns(
            connectionId: connectionId,
            database: database,
            schema: schema,
            table: table
        )
        return items.map {
            ColumnMetadata(
                name: $0.name,
                dataType: $0.dataType,
                isNullable: $0.isNullable,
                isPrimaryKey: $0.isPrimaryKey,
                columnDefault: $0.columnDefault,
                comment: $0.comment,
                extra: $0.extra,
                characterSet: $0.characterSet,
                collation: $0.collation
            )
        }
    }

    func listTableIndexes(connectionId: String, database: String, schema: String?, table: String) async throws -> [IndexMetadata] {
        let items = try await engine.listTableIndexes(
            connectionId: connectionId,
            database: database,
            schema: schema,
            table: table
        )
        return items.map {
            IndexMetadata(
                name: $0.name,
                columns: $0.columns,
                isUnique: $0.isUnique,
                isPrimary: $0.isPrimary,
                indexType: $0.indexType
            )
        }
    }

    func listTableForeignKeys(connectionId: String, database: String, schema: String?, table: String) async throws -> [ForeignKeyMetadata] {
        let items = try await engine.listTableForeignKeys(
            connectionId: connectionId,
            database: database,
            schema: schema,
            table: table
        )
        return items.map {
            ForeignKeyMetadata(
                name: $0.name,
                columns: $0.columns,
                referencedSchema: $0.referencedSchema,
                referencedTable: $0.referencedTable,
                referencedColumns: $0.referencedColumns,
                onDelete: $0.onDelete,
                onUpdate: $0.onUpdate
            )
        }
    }

    func getTableDDL(connectionId: String, database: String, schema: String?, table: String) async throws -> String {
        try await engine.getTableDdl(
            connectionId: connectionId,
            database: database,
            schema: schema,
            table: table
        )
    }

    func getObjectDDL(connectionId: String, database: String, schema: String?, objectName: String, objectType: String) async throws -> String {
        try await engine.getObjectDdl(
            connectionId: connectionId,
            database: database,
            schema: schema,
            objectName: objectName,
            objectType: objectType
        )
    }

    func executeSQL(connectionId: String, sql: String, database: String?, schema: String?, queryId: String?, maxRows: UInt32?) async throws -> QueryResultSet {
        let res: NativeQueryResult
        if let queryId, !queryId.isEmpty {
            res = try await engine.executeSqlCancellable(
                connectionId: connectionId,
                queryId: queryId,
                sql: sql,
                database: database,
                schema: schema,
                maxRows: maxRows
            )
        } else {
            res = try await engine.executeSql(
                connectionId: connectionId,
                sql: sql,
                database: database,
                schema: schema,
                maxRows: maxRows
            )
        }
        return QueryResultSet(
            columns: res.columns,
            columnTypes: res.columnTypes,
            rows: res.rowsJson,
            affectedRows: res.affectedRows,
            executionTimeMs: res.executionTimeMs,
            truncated: res.truncated
        )
    }

    func cancelQuery(queryId: String) async {
        _ = await engine.cancelQuery(queryId: queryId)
    }

    func trustSSHHostKey(host: String, port: UInt16, publicKeyOpenSSH: String, replaceExisting: Bool) throws {
        try engine.trustSshHostKey(
            host: host,
            port: port,
            publicKeyOpenssh: publicKeyOpenSSH,
            replaceExisting: replaceExisting
        )
    }

    func listSSHKnownHosts() throws -> [SSHKnownHostEntry] {
        try engine.listSshKnownHosts().map {
            SSHKnownHostEntry(
                lineNumber: $0.lineNumber,
                hostPattern: $0.hostPattern,
                keyType: $0.keyType,
                fingerprint: $0.fingerprint
            )
        }
    }

    func removeSSHKnownHost(lineNumber: UInt32) throws {
        try engine.removeSshKnownHost(lineNumber: lineNumber)
    }

    func executeSQLTransaction(connectionId: String, statements: [String], database: String?, schema: String?) async throws -> UInt64 {
        try await engine.executeSqlTransaction(
            connectionId: connectionId,
            statements: statements,
            database: database,
            schema: schema
        )
    }

    func beginTransactionSession(connectionId: String, sessionId: String, database: String?, schema: String?) async throws {
        try await engine.beginTransactionSession(
            connectionId: connectionId,
            sessionId: sessionId,
            database: database,
            schema: schema
        )
    }

    func executeSQLInSession(sessionId: String, sql: String, queryId: String?, maxRows: UInt32?) async throws -> QueryResultSet {
        let res = try await engine.executeSqlInSession(
            sessionId: sessionId,
            queryId: queryId,
            sql: sql,
            maxRows: maxRows
        )
        return QueryResultSet(
            columns: res.columns,
            columnTypes: res.columnTypes,
            rows: res.rowsJson,
            affectedRows: res.affectedRows,
            executionTimeMs: res.executionTimeMs,
            truncated: res.truncated
        )
    }

    func commitTransactionSession(sessionId: String, reopen: Bool, schema: String?) async throws {
        try await engine.commitTransactionSession(
            sessionId: sessionId,
            reopen: reopen,
            schema: schema
        )
    }

    func rollbackTransactionSession(sessionId: String, reopen: Bool, schema: String?) async throws {
        try await engine.rollbackTransactionSession(
            sessionId: sessionId,
            reopen: reopen,
            schema: schema
        )
    }

    func closeTransactionSession(sessionId: String) async {
        await engine.closeTransactionSession(sessionId: sessionId)
    }

    func splitSQLStatements(engine: DatabaseEngine, sql: String) -> [String] {
        DBXFFI.splitSqlStatements(engine: toNativeEngineKind(engine), sql: sql)
    }

    func isWriteSQL(engine: DatabaseEngine, sql: String) -> Bool {
        DBXFFI.isWriteSql(engine: toNativeEngineKind(engine), sql: sql)
    }

    func checkSQLRisk(engine: DatabaseEngine, sql: String) -> String? {
        DBXFFI.checkSqlRisk(engine: toNativeEngineKind(engine), sql: sql)
    }

    func analyzeSQLDiagnostics(engine: DatabaseEngine, sql: String) -> [SQLDiagnostic] {
        DBXFFI.analyzeSqlDiagnostics(engine: toNativeEngineKind(engine), sql: sql).map {
            SQLDiagnostic(
                message: $0.message,
                severity: $0.severity,
                startLine: Int($0.startLine),
                startColumn: Int($0.startColumn),
                endLine: Int($0.endLine),
                endColumn: Int($0.endColumn)
            )
        }
    }

    func parseSQLErrorLocation(message: String, sql: String) -> SQLErrorLocation {
        let loc = DBXFFI.parseSqlErrorLocation(message: message, sql: sql)
        return SQLErrorLocation(
            cleanMessage: loc.cleanMessage,
            line: loc.line.map(Int.init),
            column: loc.column.map(Int.init),
            offset: loc.offset.map(Int.init)
        )
    }

    func buildDMLPreviewSQL(engine: DatabaseEngine, sql: String, columns: [String]?) throws -> DMLPreviewResult {
        let res = try DBXFFI.buildDmlPreviewSql(engine: toNativeEngineKind(engine), sql: sql, columns: columns)
        return DMLPreviewResult(
            previewSQL: res.previewSql,
            operation: res.operation,
            hasNewValueColumns: res.hasNewValueColumns,
            targetTable: res.targetTable,
            targetSchema: res.targetSchema
        )
    }

    func analyzeQueryEditability(sql: String) -> QueryEditabilityInfo {
        let info = DBXFFI.analyzeQueryEditability(sql: sql)
        return QueryEditabilityInfo(
            editable: info.editable,
            tableName: info.tableName,
            schema: info.schema,
            database: info.database,
            selectStar: info.selectStar,
            editableResultColumns: info.editableResultColumns,
            reason: info.reason
        )
    }

    func findSQLStatementAtCursor(engine: DatabaseEngine, sql: String, utf16Offset: Int) -> String {
        DBXFFI.findSqlStatementAtCursor(
            engine: toNativeEngineKind(engine),
            sql: sql,
            utf16Offset: UInt32(max(0, utf16Offset))
        )
    }

    func decodeSQLFileBytes(bytes: Data, encoding: String) throws -> String {
        try DBXFFI.decodeSqlFileBytes(bytes: bytes, encoding: encoding)
    }

    func isReadOnlySQL(engine: DatabaseEngine, sql: String) -> Bool {
        DBXFFI.isReadOnlySql(engine: toNativeEngineKind(engine), sql: sql)
    }

    func scanRedisKeys(connectionId: String, dbIndex: UInt32, cursor: UInt64, pattern: String, count: UInt32) async throws -> RedisScanPage {
        let page = try await engine.redisScanKeys(
            connectionId: connectionId,
            dbIndex: dbIndex,
            cursor: cursor,
            pattern: pattern.isEmpty ? "*" : pattern,
            count: count
        )
        return RedisScanPage(
            nextCursor: page.nextCursor,
            keys: page.keys.map {
                RedisKeyItem(
                    key: $0.key,
                    keyRawBase64: $0.keyRawBase64,
                    keyType: $0.keyType,
                    ttl: $0.ttl,
                    valuePreview: ""
                )
            }
        )
    }

    func getRedisValue(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?) async throws -> RedisValueDetail {
        let detail = try await engine.redisGetValue(
            connectionId: connectionId,
            dbIndex: dbIndex,
            key: key,
            keyRawBase64: keyRawBase64
        )
        return RedisValueDetail(
            key: detail.key,
            keyRawBase64: detail.keyRawBase64,
            redisType: detail.redisType,
            ttl: detail.ttl,
            valueText: detail.valueText,
            entries: detail.entries.map {
                RedisEntryItem(
                    field: $0.field,
                    value: $0.value,
                    score: $0.score,
                    index: $0.index,
                    fieldTTL: $0.fieldTtl,
                    valueRawBase64: $0.valueRawBase64
                )
            },
            isBinary: detail.isBinary,
            rawBase64: detail.rawBase64,
            truncated: detail.truncated,
            totalBytes: detail.totalBytes,
            totalCount: detail.totalCount,
            nextCursor: detail.nextCursor,
            streamNextCursor: detail.streamNextCursor
        )
    }

    func setRedisString(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, value: String, ttl: Int64?) async throws {
        try await engine.redisSetString(
            connectionId: connectionId,
            dbIndex: dbIndex,
            key: key,
            keyRawBase64: keyRawBase64,
            value: value,
            ttl: ttl
        )
    }

    func setRedisTTL(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, ttl: Int64) async throws {
        try await engine.redisSetTtl(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64, ttl: ttl)
    }

    func deleteRedisKey(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?) async throws {
        try await engine.redisDeleteKey(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64)
    }

    func renameRedisKey(connectionId: String, dbIndex: UInt32, oldKey: String, oldKeyRawBase64: String?, newKey: String) async throws {
        try await engine.redisRenameKey(connectionId: connectionId, dbIndex: dbIndex, oldKey: oldKey, oldKeyRawBase64: oldKeyRawBase64, newKey: newKey)
    }

    func flushRedisDB(connectionId: String, dbIndex: UInt32) async throws {
        try await engine.redisFlushDb(connectionId: connectionId, dbIndex: dbIndex)
    }

    func redisHashSet(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, field: String, value: String, ttl: Int64?) async throws {
        try await engine.redisHashSet(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64, field: field, value: value, ttl: ttl)
    }

    func redisHashDel(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, field: String) async throws {
        try await engine.redisHashDel(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64, field: field)
    }

    func redisListPush(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, value: String, ttl: Int64?) async throws {
        try await engine.redisListPush(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64, value: value, ttl: ttl)
    }

    func redisListSet(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, index: Int64, value: String) async throws {
        try await engine.redisListSet(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64, index: index, value: value)
    }

    func redisListRemove(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, index: Int64) async throws {
        try await engine.redisListRemove(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64, index: index)
    }

    func redisSetAdd(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, member: String, ttl: Int64?) async throws {
        try await engine.redisSetAdd(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64, member: member, ttl: ttl)
    }

    func redisSetRemove(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, member: String) async throws {
        try await engine.redisSetRemove(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64, member: member)
    }

    func redisZAdd(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, member: String, score: Double, ttl: Int64?) async throws {
        try await engine.redisZadd(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64, member: member, score: score, ttl: ttl)
    }

    func redisZRem(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, member: String) async throws {
        try await engine.redisZrem(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64, member: member)
    }

    func redisStreamAdd(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, entryId: String, field: String, value: String, ttl: Int64?) async throws {
        try await engine.redisStreamAdd(
            connectionId: connectionId,
            dbIndex: dbIndex,
            key: key,
            keyRawBase64: keyRawBase64,
            entryId: entryId,
            field: field,
            value: value,
            ttl: ttl
        )
    }

    func executeRedisCommand(connectionId: String, dbIndex: UInt32, command: String) async throws -> String {
        try await engine.redisExecuteCommand(connectionId: connectionId, dbIndex: dbIndex, command: command)
    }

    func redisPubSubSubscribe(connectionId: String, sessionId: String, channels: [String], patterns: [String]) async throws {
        try await engine.redisPubsubSubscribe(
            connectionId: connectionId,
            sessionId: sessionId,
            channels: channels,
            patterns: patterns
        )
    }

    func redisPubSubPoll(sessionId: String) async -> [RedisPubSubMessage] {
        let raw = await engine.redisPubsubPoll(sessionId: sessionId)
        return raw.map {
            RedisPubSubMessage(
                channel: $0.channel,
                pattern: $0.pattern,
                payload: $0.payload,
                timestampMs: $0.timestampMs
            )
        }
    }

    func redisPubSubUnsubscribe(sessionId: String) async {
        await engine.redisPubsubUnsubscribe(sessionId: sessionId)
    }

    func redisJsonSet(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, value: String, ttl: Int64?) async throws {
        try await engine.redisJsonSet(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64, value: value, ttl: ttl)
    }

    func redisListPushWithSide(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, value: String, ttl: Int64?, pushLeft: Bool) async throws {
        try await engine.redisListPushWithSide(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64, value: value, ttl: ttl, pushLeft: pushLeft)
    }

    func redisHashFieldUpdate(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, oldField: String, newField: String, value: String) async throws {
        try await engine.redisHashFieldUpdate(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64, oldField: oldField, newField: newField, value: value)
    }

    func redisSetHashFieldTTL(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, field: String, ttl: Int64) async throws {
        try await engine.redisSetHashFieldTtl(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64, field: field, ttl: ttl)
    }

    func redisZSetUpdate(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, originalMember: String, expectedScore: String, member: String, score: String) async throws {
        try await engine.redisZsetUpdate(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64, originalMember: originalMember, expectedScore: expectedScore, member: member, score: score)
    }

    func redisStreamAddFields(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, entryId: String, fieldsJson: String, ttl: Int64?) async throws {
        try await engine.redisStreamAddFields(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64, entryId: entryId, fieldsJson: fieldsJson, ttl: ttl)
    }

    func redisStreamDel(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, entryIds: [String]) async throws -> UInt64 {
        try await engine.redisStreamDel(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64, entryIds: entryIds)
    }

    func redisStreamTrim(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, maxLen: UInt64, approximate: Bool) async throws -> UInt64 {
        try await engine.redisStreamTrim(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64, maxLen: maxLen, approximate: approximate)
    }

    func redisGetStreamPage(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, cursor: String?, newestFirst: Bool) async throws -> RedisStreamPage {
        let page = try await engine.redisGetStreamPage(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64, cursor: cursor, newestFirst: newestFirst)
        return RedisStreamPage(
            entries: page.entries.map {
                RedisEntryItem(field: $0.field, value: $0.value, score: $0.score, index: $0.index, fieldTTL: $0.fieldTtl, valueRawBase64: $0.valueRawBase64)
            },
            nextCursor: page.nextCursor
        )
    }

    func redisGetStreamGroups(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?) async throws -> [RedisStreamGroupInfo] {
        let raw = try await engine.redisGetStreamGroups(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64)
        return raw.map {
            RedisStreamGroupInfo(name: $0.name, consumers: $0.consumers, pending: $0.pending, lastDeliveredId: $0.lastDeliveredId, entriesRead: $0.entriesRead, lag: $0.lag)
        }
    }

    func redisGetStreamConsumers(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, group: String) async throws -> [RedisStreamConsumerInfo] {
        let raw = try await engine.redisGetStreamConsumers(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64, group: group)
        return raw.map {
            RedisStreamConsumerInfo(name: $0.name, pending: $0.pending, idleMs: $0.idleMs, inactiveMs: $0.inactiveMs)
        }
    }

    func redisGetStreamPending(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, group: String, cursor: String?, consumer: String?) async throws -> RedisStreamPendingPageInfo {
        let page = try await engine.redisGetStreamPending(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64, group: group, cursor: cursor, consumer: consumer)
        return RedisStreamPendingPageInfo(
            entries: page.entries.map {
                RedisStreamPendingEntryInfo(id: $0.id, consumer: $0.consumer, idleMs: $0.idleMs, deliveries: $0.deliveries)
            },
            nextCursor: page.nextCursor
        )
    }

    func redisLoadMoreCollection(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, keyType: String, cursor: UInt64, count: UInt32, filterQuery: String?, sortDirection: String?) async throws -> RedisCollectionPage {
        let page = try await engine.redisLoadMoreCollection(
            connectionId: connectionId,
            dbIndex: dbIndex,
            key: key,
            keyRawBase64: keyRawBase64,
            keyType: keyType,
            cursor: cursor,
            count: count,
            filterQuery: filterQuery,
            sortDirection: sortDirection
        )
        return RedisCollectionPage(
            entries: page.entries.map {
                RedisEntryItem(field: $0.field, value: $0.value, score: $0.score, index: $0.index, fieldTTL: $0.fieldTtl, valueRawBase64: $0.valueRawBase64)
            },
            nextCursor: page.nextCursor
        )
    }

    func redisGetRawValue(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?) async throws -> RedisRawValueResult {
        let raw = try await engine.redisGetRawValue(connectionId: connectionId, dbIndex: dbIndex, key: key, keyRawBase64: keyRawBase64)
        return RedisRawValueResult(rawBase64: raw.rawBase64, isBinary: raw.isBinary, textLossy: raw.textLossy, byteLen: raw.byteLen)
    }

    func redisDeleteKeys(connectionId: String, dbIndex: UInt32, keysRawBase64: [String]) async throws -> UInt64 {
        try await engine.redisDeleteKeys(connectionId: connectionId, dbIndex: dbIndex, keysRawBase64: keysRawBase64)
    }

    func redisDeleteKeysByPattern(connectionId: String, dbIndex: UInt32, pattern: String) async throws -> UInt64 {
        try await engine.redisDeleteKeysByPattern(connectionId: connectionId, dbIndex: dbIndex, pattern: pattern)
    }

    func redisSetKeysExpiry(connectionId: String, dbIndex: UInt32, keysRawBase64: [String], mode: String, value: Int64) async throws -> RedisKeysExpiryResult {
        let res = try await engine.redisSetKeysExpiry(connectionId: connectionId, dbIndex: dbIndex, keysRawBase64: keysRawBase64, mode: mode, value: value)
        return RedisKeysExpiryResult(applied: res.applied, missingKeys: res.missingKeys)
    }

    func redisScanValuesPage(connectionId: String, dbIndex: UInt32, cursor: UInt64, pattern: String, valueQuery: String, includeKeyMatches: Bool, count: UInt32) async throws -> RedisScanPage {
        let page = try await engine.redisScanValuesPage(
            connectionId: connectionId,
            dbIndex: dbIndex,
            cursor: cursor,
            pattern: pattern,
            valueQuery: valueQuery,
            includeKeyMatches: includeKeyMatches,
            count: count
        )
        return RedisScanPage(
            nextCursor: page.nextCursor,
            keys: page.keys.map {
                RedisKeyItem(key: $0.key, keyRawBase64: $0.keyRawBase64, keyType: $0.keyType, ttl: $0.ttl, valuePreview: "")
            }
        )
    }

    func redisMemoryUsageBatch(connectionId: String, dbIndex: UInt32, keysRawBase64: [String]) async throws -> [String: UInt64?] {
        let raw = try await engine.redisMemoryUsageBatch(connectionId: connectionId, dbIndex: dbIndex, keysRawBase64: keysRawBase64)
        var dict: [String: UInt64?] = [:]
        for item in raw {
            dict[item.keyRawBase64] = item.bytes
        }
        return dict
    }

    func redisMonitorStart(connectionId: String, sessionId: String) async throws {
        try await engine.redisMonitorStart(connectionId: connectionId, sessionId: sessionId)
    }

    func redisMonitorPoll(sessionId: String) async -> [RedisMonitorMessage] {
        let raw = await engine.redisMonitorPoll(sessionId: sessionId)
        return raw.map {
            RedisMonitorMessage(rawLine: $0.rawLine, timestampMs: $0.timestampMs)
        }
    }

    func redisMonitorStop(sessionId: String) async {
        await engine.redisMonitorStop(sessionId: sessionId)
    }

    private func toNativeEngineKind(_ engine: DatabaseEngine) -> NativeEngineKind {
        switch engine {
        case .mysql: .mySql
        case .mariadb: .mariaDb
        case .postgresql: .postgreSql
        case .sqlite: .sqlite
        case .redis: .redis
        }
    }

    private func toNativeRedisMode(_ mode: RedisConnectionMode) -> NativeRedisMode {
        switch mode {
        case .standalone: .standalone
        case .cluster: .cluster
        case .sentinel: .sentinel
        }
    }

    private func toNativeConfig(
        _ profile: ConnectionProfile,
        password: String,
        sshPassword: String?,
        sshPassphrase: String?,
        redisSentinelPasswordOverride: String? = nil,
        httpTunnelTokenOverride: String? = nil
    ) -> NativeConnectionConfig {
        let nativeSSH: NativeSshTunnelConfig?
        if let ssh = profile.sshTunnel, ssh.enabled, !ssh.host.trimmingCharacters(in: .whitespaces).isEmpty {
            let trimmedJump = ssh.proxyJump.trimmingCharacters(in: .whitespacesAndNewlines)
            nativeSSH = NativeSshTunnelConfig(
                host: ssh.host,
                port: ssh.port,
                username: ssh.username,
                password: sshPassword?.isEmpty == false ? sshPassword : nil,
                privateKeyPath: ssh.privateKeyPath.isEmpty ? nil : ssh.privateKeyPath,
                passphrase: sshPassphrase?.isEmpty == false ? sshPassphrase : nil,
                proxyJump: trimmedJump.isEmpty ? nil : trimmedJump
            )
        } else {
            nativeSSH = nil
        }

        let nativeHTTP: NativeHttpTunnelConfig?
        if let ht = profile.httpTunnel, ht.enabled, !ht.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let token = httpTunnelTokenOverride ?? KeychainService.loadPassword(account: "\(profile.id)::http_tunnel_token")
            nativeHTTP = NativeHttpTunnelConfig(
                mode: ht.mode.rawValue,
                url: ht.url.trimmingCharacters(in: .whitespacesAndNewlines),
                token: token.isEmpty ? nil : token
            )
        } else {
            nativeHTTP = nil
        }

        let sentinelPassword: String
        if profile.engine == .redis && profile.redisMode == .sentinel {
            sentinelPassword = redisSentinelPasswordOverride ?? KeychainService.loadPassword(account: "\(profile.id)::redis_sentinel")
        } else {
            sentinelPassword = ""
        }

        let trimmedCA = profile.caCertPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCert = profile.clientCertPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = profile.clientKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedInit = profile.initScript.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedExtra = profile.extraParams.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSentinelUser = profile.redisSentinelUsername.trimmingCharacters(in: .whitespacesAndNewlines)

        return NativeConnectionConfig(
            id: profile.id,
            name: profile.name,
            engine: toNativeEngineKind(profile.engine),
            host: profile.host,
            port: profile.port,
            username: profile.username,
            password: password,
            database: profile.database.isEmpty ? nil : profile.database,
            useTls: profile.useTLS,
            sshTunnel: nativeSSH,
            httpTunnel: nativeHTTP,
            redisMode: profile.engine == .redis ? toNativeRedisMode(profile.redisMode) : nil,
            redisNodes: profile.redisNodes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : profile.redisNodes,
            redisSentinelMaster: profile.redisSentinelMaster.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : profile.redisSentinelMaster,
            redisSentinelUsername: trimmedSentinelUser.isEmpty ? nil : trimmedSentinelUser,
            redisSentinelPassword: sentinelPassword.isEmpty ? nil : sentinelPassword,
            redisSentinelTls: profile.redisSentinelTLS,
            tlsMode: (profile.useTLS || profile.tlsMode == "disable") ? profile.tlsMode : nil,
            tlsInsecure: profile.useTLS ? profile.tlsInsecure : nil,
            caCertPath: trimmedCA.isEmpty ? nil : trimmedCA,
            clientCertPath: trimmedCert.isEmpty ? nil : trimmedCert,
            clientKeyPath: trimmedKey.isEmpty ? nil : trimmedKey,
            legacyTls: profile.legacyTLS ? true : nil,
            connectTimeoutSecs: profile.connectTimeoutSeconds > 0 ? UInt64(profile.connectTimeoutSeconds) : nil,
            queryTimeoutSecs: nil,
            keepaliveSecs: profile.keepaliveSeconds > 0 ? UInt64(profile.keepaliveSeconds) : nil,
            initScript: trimmedInit.isEmpty ? nil : trimmedInit,
            extraParams: trimmedExtra.isEmpty ? nil : trimmedExtra
        )
    }
}
