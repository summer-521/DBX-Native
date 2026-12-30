import Foundation
import Security

enum DBXBackendError: LocalizedError {
    case notConnected
    case queryFailed(String)

    var errorDescription: String? {
        switch self {
        case .notConnected: "尚未连接到数据库。"
        case .queryFailed(let message): message
        }
    }
}

/// Protocol matching the Rust `dbx-ffi` UniFFI surface.
protocol DBXBackend: Sendable {
    func connect(profile: ConnectionProfile, password: String, sshPassword: String?, sshPassphrase: String?) async throws -> String
    func disconnect(connectionId: String) async
    func testConnection(profile: ConnectionProfile, password: String, sshPassword: String?, sshPassphrase: String?, redisSentinelPassword: String?, httpTunnelToken: String?) async throws -> String
    func listDatabases(connectionId: String) async throws -> [DatabaseNode]
    func listSchemas(connectionId: String, database: String) async throws -> [String]
    func listTables(connectionId: String, database: String, schema: String?) async throws -> [TableNode]
    func listDatabaseObjects(connectionId: String, database: String, schema: String?) async throws -> [DatabaseObjectItem]
    func getColumns(connectionId: String, database: String, schema: String?, table: String) async throws -> [ColumnMetadata]
    func listTableIndexes(connectionId: String, database: String, schema: String?, table: String) async throws -> [IndexMetadata]
    func listTableForeignKeys(connectionId: String, database: String, schema: String?, table: String) async throws -> [ForeignKeyMetadata]
    func getTableDDL(connectionId: String, database: String, schema: String?, table: String) async throws -> String
    func getObjectDDL(connectionId: String, database: String, schema: String?, objectName: String, objectType: String) async throws -> String
    func executeSQL(connectionId: String, sql: String, database: String?, schema: String?, queryId: String?, maxRows: UInt32?) async throws -> QueryResultSet
    func cancelQuery(queryId: String) async
    func trustSSHHostKey(host: String, port: UInt16, publicKeyOpenSSH: String, replaceExisting: Bool) throws
    func listSSHKnownHosts() throws -> [SSHKnownHostEntry]
    func removeSSHKnownHost(lineNumber: UInt32) throws
    func executeSQLTransaction(connectionId: String, statements: [String], database: String?, schema: String?) async throws -> UInt64
    func beginTransactionSession(connectionId: String, sessionId: String, database: String?, schema: String?) async throws
    func executeSQLInSession(sessionId: String, sql: String, queryId: String?, maxRows: UInt32?) async throws -> QueryResultSet
    func commitTransactionSession(sessionId: String, reopen: Bool, schema: String?) async throws
    func rollbackTransactionSession(sessionId: String, reopen: Bool, schema: String?) async throws
    func closeTransactionSession(sessionId: String) async
    func splitSQLStatements(engine: DatabaseEngine, sql: String) -> [String]
    func isWriteSQL(engine: DatabaseEngine, sql: String) -> Bool
    func checkSQLRisk(engine: DatabaseEngine, sql: String) -> String?
    func analyzeSQLDiagnostics(engine: DatabaseEngine, sql: String) -> [SQLDiagnostic]
    func parseSQLErrorLocation(message: String, sql: String) -> SQLErrorLocation
    func buildDMLPreviewSQL(engine: DatabaseEngine, sql: String, columns: [String]?) throws -> DMLPreviewResult
    func analyzeQueryEditability(sql: String) -> QueryEditabilityInfo
    func findSQLStatementAtCursor(engine: DatabaseEngine, sql: String, utf16Offset: Int) -> String
    func decodeSQLFileBytes(bytes: Data, encoding: String) throws -> String
    func isReadOnlySQL(engine: DatabaseEngine, sql: String) -> Bool

    func scanRedisKeys(connectionId: String, dbIndex: UInt32, cursor: UInt64, pattern: String, count: UInt32) async throws -> RedisScanPage
    func getRedisValue(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?) async throws -> RedisValueDetail
    func setRedisString(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, value: String, ttl: Int64?) async throws
    func setRedisTTL(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, ttl: Int64) async throws
    func deleteRedisKey(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?) async throws
    func renameRedisKey(connectionId: String, dbIndex: UInt32, oldKey: String, oldKeyRawBase64: String?, newKey: String) async throws
    func flushRedisDB(connectionId: String, dbIndex: UInt32) async throws
    func redisHashSet(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, field: String, value: String, ttl: Int64?) async throws
    func redisHashDel(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, field: String) async throws
    func redisListPush(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, value: String, ttl: Int64?) async throws
    func redisListSet(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, index: Int64, value: String) async throws
    func redisListRemove(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, index: Int64) async throws
    func redisSetAdd(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, member: String, ttl: Int64?) async throws
    func redisSetRemove(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, member: String) async throws
    func redisZAdd(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, member: String, score: Double, ttl: Int64?) async throws
    func redisZRem(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, member: String) async throws
    func redisStreamAdd(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, entryId: String, field: String, value: String, ttl: Int64?) async throws
    func executeRedisCommand(connectionId: String, dbIndex: UInt32, command: String) async throws -> String
    func redisPubSubSubscribe(connectionId: String, sessionId: String, channels: [String], patterns: [String]) async throws
    func redisPubSubPoll(sessionId: String) async -> [RedisPubSubMessage]
    func redisPubSubUnsubscribe(sessionId: String) async

    // M4 Redis Advanced Operations
    func redisJsonSet(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, value: String, ttl: Int64?) async throws
    func redisListPushWithSide(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, value: String, ttl: Int64?, pushLeft: Bool) async throws
    func redisHashFieldUpdate(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, oldField: String, newField: String, value: String) async throws
    func redisSetHashFieldTTL(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, field: String, ttl: Int64) async throws
    func redisZSetUpdate(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, originalMember: String, expectedScore: String, member: String, score: String) async throws
    func redisStreamAddFields(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, entryId: String, fieldsJson: String, ttl: Int64?) async throws
    func redisStreamDel(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, entryIds: [String]) async throws -> UInt64
    func redisStreamTrim(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, maxLen: UInt64, approximate: Bool) async throws -> UInt64
    func redisGetStreamPage(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, cursor: String?, newestFirst: Bool) async throws -> RedisStreamPage
    func redisGetStreamGroups(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?) async throws -> [RedisStreamGroupInfo]
    func redisGetStreamConsumers(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, group: String) async throws -> [RedisStreamConsumerInfo]
    func redisGetStreamPending(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, group: String, cursor: String?, consumer: String?) async throws -> RedisStreamPendingPageInfo
    func redisLoadMoreCollection(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, keyType: String, cursor: UInt64, count: UInt32, filterQuery: String?, sortDirection: String?) async throws -> RedisCollectionPage
    func redisGetRawValue(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?) async throws -> RedisRawValueResult
    func redisDeleteKeys(connectionId: String, dbIndex: UInt32, keysRawBase64: [String]) async throws -> UInt64
    func redisDeleteKeysByPattern(connectionId: String, dbIndex: UInt32, pattern: String) async throws -> UInt64
    func redisSetKeysExpiry(connectionId: String, dbIndex: UInt32, keysRawBase64: [String], mode: String, value: Int64) async throws -> RedisKeysExpiryResult
    func redisScanValuesPage(connectionId: String, dbIndex: UInt32, cursor: UInt64, pattern: String, valueQuery: String, includeKeyMatches: Bool, count: UInt32) async throws -> RedisScanPage
    func redisMemoryUsageBatch(connectionId: String, dbIndex: UInt32, keysRawBase64: [String]) async throws -> [String: UInt64?]
    func redisMonitorStart(connectionId: String, sessionId: String) async throws
    func redisMonitorPoll(sessionId: String) async -> [RedisMonitorMessage]
    func redisMonitorStop(sessionId: String) async
}

extension DBXBackend {
    func executeSQL(
        connectionId: String,
        sql: String,
        database: String?,
        schema: String?
    ) async throws -> QueryResultSet {
        try await executeSQL(
            connectionId: connectionId,
            sql: sql,
            database: database,
            schema: schema,
            queryId: nil,
            maxRows: 10_000
        )
    }

    func executeSQL(
        connectionId: String,
        sql: String,
        database: String?,
        schema: String?,
        queryId: String?
    ) async throws -> QueryResultSet {
        try await executeSQL(
            connectionId: connectionId,
            sql: sql,
            database: database,
            schema: schema,
            queryId: queryId,
            maxRows: 10_000
        )
    }
}

/// Built-in interactive preview backend for SwiftUI Previews and offline testing.
actor PreviewDBXBackend: DBXBackend {
    private var connectedProfiles: [String: ConnectionProfile] = [:]
    private var redisKeys: [RedisKeyItem] = [
        RedisKeyItem(key: "session:user:1001", keyType: "hash", ttl: 3420, valuePreview: "{\n  \"userId\": \"1001\",\n  \"role\": \"admin\"\n}"),
        RedisKeyItem(key: "cache:feature_flags", keyType: "string", ttl: -1, valuePreview: "{\"liquidGlass\":true}"),
    ]

    func connect(profile: ConnectionProfile, password: String, sshPassword: String?, sshPassphrase: String?) async throws -> String {
        connectedProfiles[profile.id] = profile
        return "已连接 \(profile.name)（预览模式）"
    }

    func disconnect(connectionId: String) async {
        connectedProfiles.removeValue(forKey: connectionId)
    }

    func testConnection(profile: ConnectionProfile, password: String, sshPassword: String?, sshPassphrase: String?, redisSentinelPassword: String?, httpTunnelToken: String?) async throws -> String {
        "OK — \(profile.engine.displayName) @ \(profile.host):\(profile.port)"
    }

    func listDatabases(connectionId: String) async throws -> [DatabaseNode] {
        guard let profile = connectedProfiles[connectionId] else { throw DBXBackendError.notConnected }
        return profile.engine == .redis
            ? [DatabaseNode(name: "db0", sizeBytes: Int64(redisKeys.count), comment: nil)]
            : [DatabaseNode(name: "app_prod", sizeBytes: 42_800_000, comment: nil)]
    }

    func listSchemas(connectionId: String, database: String) async throws -> [String] {
        guard let profile = connectedProfiles[connectionId], profile.engine == .postgresql else { return [] }
        return ["public"]
    }

    func listTables(connectionId: String, database: String, schema: String?) async throws -> [TableNode] {
        [TableNode(name: "users", tableType: "TABLE", comment: nil)]
    }

    func listDatabaseObjects(connectionId: String, database: String, schema: String?) async throws -> [DatabaseObjectItem] {
        [
            DatabaseObjectItem(
                name: "users",
                kind: .table,
                engine: "InnoDB",
                rowCount: 19,
                comment: "用户表",
                sizeBytes: 32768,
                createdAt: "2026-10-27 18:18:19",
                updatedAt: nil,
                collation: "utf8mb4_general_ci"
            )
        ]
    }

    func getColumns(connectionId: String, database: String, schema: String?, table: String) async throws -> [ColumnMetadata] {
        [ColumnMetadata(name: "id", dataType: "BIGINT", isNullable: false, isPrimaryKey: true, columnDefault: nil, comment: nil, extra: "auto_increment")]
    }

    func listTableIndexes(connectionId: String, database: String, schema: String?, table: String) async throws -> [IndexMetadata] {
        [IndexMetadata(name: "PRIMARY", columns: ["id"], isUnique: true, isPrimary: true, indexType: "BTREE")]
    }

    func listTableForeignKeys(connectionId: String, database: String, schema: String?, table: String) async throws -> [ForeignKeyMetadata] {
        []
    }

    func getTableDDL(connectionId: String, database: String, schema: String?, table: String) async throws -> String {
        "CREATE TABLE `\(table)` (`id` BIGINT NOT NULL PRIMARY KEY);"
    }

    func getObjectDDL(connectionId: String, database: String, schema: String?, objectName: String, objectType: String) async throws -> String {
        "-- \(objectType) \(objectName)"
    }

    func executeSQL(connectionId: String, sql: String, database: String?, schema: String?, queryId: String?, maxRows: UInt32?) async throws -> QueryResultSet {
        QueryResultSet(columns: ["id", "email"], columnTypes: ["BIGINT", "VARCHAR"], rows: [["1", "alice@dbx.dev"]], affectedRows: 1, executionTimeMs: 4)
    }

    func cancelQuery(queryId: String) async {}

    nonisolated func trustSSHHostKey(host: String, port: UInt16, publicKeyOpenSSH: String, replaceExisting: Bool) throws {}
    nonisolated func listSSHKnownHosts() throws -> [SSHKnownHostEntry] { [] }
    nonisolated func removeSSHKnownHost(lineNumber: UInt32) throws {}

    func executeSQLTransaction(connectionId: String, statements: [String], database: String?, schema: String?) async throws -> UInt64 {
        UInt64(statements.count)
    }

    func beginTransactionSession(connectionId: String, sessionId: String, database: String?, schema: String?) async throws {}

    func executeSQLInSession(sessionId: String, sql: String, queryId: String?, maxRows: UInt32?) async throws -> QueryResultSet {
        QueryResultSet(columns: ["id", "email"], columnTypes: ["BIGINT", "VARCHAR"], rows: [["1", "alice@dbx.dev"]], affectedRows: 1, executionTimeMs: 4)
    }

    func commitTransactionSession(sessionId: String, reopen: Bool, schema: String?) async throws {}

    func rollbackTransactionSession(sessionId: String, reopen: Bool, schema: String?) async throws {}

    func closeTransactionSession(sessionId: String) async {}

    nonisolated func splitSQLStatements(engine: DatabaseEngine, sql: String) -> [String] {
        sql.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    nonisolated func isWriteSQL(engine: DatabaseEngine, sql: String) -> Bool {
        if engine == .redis { return false }
        var s = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        while true {
            if s.hasPrefix("--") || (engine != .postgresql && s.hasPrefix("#")) {
                if let nl = s.firstIndex(of: "\n") {
                    s = String(s[s.index(after: nl)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    continue
                }
                return false
            }
            if s.hasPrefix("/*"), let endRange = s.range(of: "*/") {
                s = String(s[endRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                continue
            }
            break
        }
        guard !s.isEmpty else { return false }
        let readKeywords: Set<String> = ["SELECT", "SHOW", "DESCRIBE", "DESC", "EXPLAIN"]
        let upperTokens = s.uppercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" })
        guard let first = upperTokens.first else { return false }
        if first == "WITH" {
            let mutating: Set<String> = ["INSERT", "UPDATE", "DELETE", "MERGE", "REPLACE", "CREATE", "ALTER", "DROP", "TRUNCATE"]
            return upperTokens.dropFirst().contains { mutating.contains(String($0)) }
        }
        if first == "EXPLAIN" && upperTokens.dropFirst().contains("ANALYZE") {
            let mutating: Set<String> = ["INSERT", "UPDATE", "DELETE", "MERGE", "REPLACE", "CREATE", "ALTER", "DROP", "TRUNCATE"]
            return upperTokens.contains { mutating.contains(String($0)) }
        }
        return !readKeywords.contains(String(first))
    }

    nonisolated func checkSQLRisk(engine: DatabaseEngine, sql: String) -> String? {
        nil
    }

    nonisolated func analyzeSQLDiagnostics(engine: DatabaseEngine, sql: String) -> [SQLDiagnostic] {
        []
    }

    nonisolated func parseSQLErrorLocation(message: String, sql: String) -> SQLErrorLocation {
        SQLErrorLocation(cleanMessage: message, line: nil, column: nil, offset: nil)
    }

    nonisolated func buildDMLPreviewSQL(engine: DatabaseEngine, sql: String, columns: [String]?) throws -> DMLPreviewResult {
        throw DBXBackendError.queryFailed("预览模式暂不支持 DML 变更预览。")
    }

    nonisolated func analyzeQueryEditability(sql: String) -> QueryEditabilityInfo {
        QueryEditabilityInfo(
            editable: false,
            tableName: nil,
            schema: nil,
            database: nil,
            selectStar: false,
            editableResultColumns: [],
            reason: "预览模式"
        )
    }

    nonisolated func findSQLStatementAtCursor(engine: DatabaseEngine, sql: String, utf16Offset: Int) -> String {
        sql.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated func decodeSQLFileBytes(bytes: Data, encoding: String) throws -> String {
        String(decoding: bytes, as: UTF8.self)
    }

    nonisolated func isReadOnlySQL(engine: DatabaseEngine, sql: String) -> Bool {
        !isWriteSQL(engine: engine, sql: sql)
    }

    func scanRedisKeys(connectionId: String, dbIndex: UInt32, cursor: UInt64, pattern: String, count: UInt32) async throws -> RedisScanPage {
        RedisScanPage(nextCursor: 0, keys: redisKeys)
    }

    func getRedisValue(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?) async throws -> RedisValueDetail {
        if let item = redisKeys.first(where: { $0.key == key }) {
            let entries: [RedisEntryItem] = item.keyType == "hash"
                ? [RedisEntryItem(field: "userId", value: "1001"), RedisEntryItem(field: "role", value: "admin")]
                : []
            return RedisValueDetail(key: item.key, keyRawBase64: item.keyRawBase64, redisType: item.keyType, ttl: item.ttl, valueText: item.valuePreview, entries: entries)
        }
        throw DBXBackendError.queryFailed("Key not found: \(key)")
    }

    func setRedisString(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, value: String, ttl: Int64?) async throws {
        if let idx = redisKeys.firstIndex(where: { $0.key == key }) {
            redisKeys[idx].valuePreview = value
            if let ttl { redisKeys[idx].ttl = ttl }
        } else {
            redisKeys.append(RedisKeyItem(key: key, keyRawBase64: keyRawBase64, keyType: "string", ttl: ttl ?? -1, valuePreview: value))
        }
    }

    func setRedisTTL(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, ttl: Int64) async throws {
        if let idx = redisKeys.firstIndex(where: { $0.key == key }) {
            redisKeys[idx].ttl = ttl
        }
    }

    func deleteRedisKey(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?) async throws {
        redisKeys.removeAll { $0.key == key }
    }

    func renameRedisKey(connectionId: String, dbIndex: UInt32, oldKey: String, oldKeyRawBase64: String?, newKey: String) async throws {}
    func flushRedisDB(connectionId: String, dbIndex: UInt32) async throws { redisKeys.removeAll() }
    func redisHashSet(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, field: String, value: String, ttl: Int64?) async throws {}
    func redisHashDel(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, field: String) async throws {}
    func redisListPush(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, value: String, ttl: Int64?) async throws {}
    func redisListSet(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, index: Int64, value: String) async throws {}
    func redisListRemove(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, index: Int64) async throws {}
    func redisSetAdd(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, member: String, ttl: Int64?) async throws {}
    func redisSetRemove(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, member: String) async throws {}
    func redisZAdd(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, member: String, score: Double, ttl: Int64?) async throws {}
    func redisZRem(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, member: String) async throws {}
    func redisStreamAdd(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, entryId: String, field: String, value: String, ttl: Int64?) async throws {}

    func executeRedisCommand(connectionId: String, dbIndex: UInt32, command: String) async throws -> String {
        "OK (\(command))"
    }

    func redisPubSubSubscribe(connectionId: String, sessionId: String, channels: [String], patterns: [String]) async throws {}
    func redisPubSubPoll(sessionId: String) async -> [RedisPubSubMessage] { [] }
    func redisPubSubUnsubscribe(sessionId: String) async {}

    func redisJsonSet(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, value: String, ttl: Int64?) async throws {}
    func redisListPushWithSide(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, value: String, ttl: Int64?, pushLeft: Bool) async throws {}
    func redisHashFieldUpdate(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, oldField: String, newField: String, value: String) async throws {}
    func redisSetHashFieldTTL(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, field: String, ttl: Int64) async throws {}
    func redisZSetUpdate(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, originalMember: String, expectedScore: String, member: String, score: String) async throws {}
    func redisStreamAddFields(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, entryId: String, fieldsJson: String, ttl: Int64?) async throws {}
    func redisStreamDel(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, entryIds: [String]) async throws -> UInt64 { 0 }
    func redisStreamTrim(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, maxLen: UInt64, approximate: Bool) async throws -> UInt64 { 0 }
    func redisGetStreamPage(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, cursor: String?, newestFirst: Bool) async throws -> RedisStreamPage {
        RedisStreamPage(entries: [], nextCursor: nil)
    }
    func redisGetStreamGroups(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?) async throws -> [RedisStreamGroupInfo] { [] }
    func redisGetStreamConsumers(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, group: String) async throws -> [RedisStreamConsumerInfo] { [] }
    func redisGetStreamPending(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, group: String, cursor: String?, consumer: String?) async throws -> RedisStreamPendingPageInfo {
        RedisStreamPendingPageInfo(entries: [], nextCursor: nil)
    }
    func redisLoadMoreCollection(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?, keyType: String, cursor: UInt64, count: UInt32, filterQuery: String?, sortDirection: String?) async throws -> RedisCollectionPage {
        RedisCollectionPage(entries: [], nextCursor: nil)
    }
    func redisGetRawValue(connectionId: String, dbIndex: UInt32, key: String, keyRawBase64: String?) async throws -> RedisRawValueResult {
        RedisRawValueResult(rawBase64: "", isBinary: false, textLossy: "", byteLen: 0)
    }
    func redisDeleteKeys(connectionId: String, dbIndex: UInt32, keysRawBase64: [String]) async throws -> UInt64 { 0 }
    func redisDeleteKeysByPattern(connectionId: String, dbIndex: UInt32, pattern: String) async throws -> UInt64 { 0 }
    func redisSetKeysExpiry(connectionId: String, dbIndex: UInt32, keysRawBase64: [String], mode: String, value: Int64) async throws -> RedisKeysExpiryResult {
        RedisKeysExpiryResult(applied: 0, missingKeys: [])
    }
    func redisScanValuesPage(connectionId: String, dbIndex: UInt32, cursor: UInt64, pattern: String, valueQuery: String, includeKeyMatches: Bool, count: UInt32) async throws -> RedisScanPage {
        RedisScanPage(nextCursor: 0, keys: [])
    }
    func redisMemoryUsageBatch(connectionId: String, dbIndex: UInt32, keysRawBase64: [String]) async throws -> [String: UInt64?] { [:] }
    func redisMonitorStart(connectionId: String, sessionId: String) async throws {}
    func redisMonitorPoll(sessionId: String) async -> [RedisMonitorMessage] { [] }
    func redisMonitorStop(sessionId: String) async {}
}

enum KeychainService {
    private static let serviceName = "com.dbx.native.connections"
    private static let vaultAccount = "__dbx_vault_v1__"
    private static let lock = NSLock()
    private nonisolated(unsafe) static var cachedVault: [String: String]?
    private nonisolated(unsafe) static var checkedLegacyAccounts: Set<String> = []

    private enum VaultLoadResult {
        case loaded([String: String])
        case unavailable(OSStatus)
    }

    private enum LegacyLoadResult {
        case found(String)
        case notFound
        case unavailable(OSStatus)
    }

    @discardableResult
    static func savePassword(_ password: String, account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard case .loaded(var vault) = loadVaultLocked() else {
            return false
        }
        if password.isEmpty {
            vault.removeValue(forKey: account)
        } else {
            vault[account] = password
        }
        guard saveVaultLocked(vault) else {
            return false
        }
        cachedVault = vault
        checkedLegacyAccounts.insert(account)
        deleteLegacyItemLocked(account: account)
        return true
    }

    @discardableResult
    static func deletePassword(account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard case .loaded(var vault) = loadVaultLocked() else {
            return false
        }
        if vault.removeValue(forKey: account) != nil {
            guard saveVaultLocked(vault) else {
                return false
            }
            cachedVault = vault
        }
        checkedLegacyAccounts.insert(account)
        deleteLegacyItemLocked(account: account)
        return true
    }

    static func loadPassword(account: String) -> String {
        lock.lock()
        defer { lock.unlock() }

        switch loadVaultLocked() {
        case .loaded(var vault):
            if let hit = vault[account] {
                return hit
            }

            // 自动迁移旧版按连接独立存储的钥匙串记录（仅在写入 vault 成功后才删除旧记录）
            if !checkedLegacyAccounts.contains(account) {
                switch loadLegacyItemLocked(account: account) {
                case .notFound:
                    checkedLegacyAccounts.insert(account)
                    return ""
                case .unavailable:
                    return ""
                case .found(let legacy):
                    if legacy.isEmpty {
                        checkedLegacyAccounts.insert(account)
                        return ""
                    }
                    vault[account] = legacy
                    if saveVaultLocked(vault) {
                        cachedVault = vault
                        checkedLegacyAccounts.insert(account)
                        deleteLegacyItemLocked(account: account)
                    }
                    return legacy
                }
            }
            return ""
        case .unavailable:
            // Vault 不可用时仅只读回退旧条目，绝不覆写 vault 或删除旧条目
            if case .found(let legacy) = loadLegacyItemLocked(account: account) {
                return legacy
            }
            return ""
        }
    }

    // MARK: - 单条聚合钥匙串底层读写（优先 SecItemUpdate 以保留授权记录）

    private static func loadVaultLocked() -> VaultLoadResult {
        if let cachedVault {
            return .loaded(cachedVault)
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: vaultAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            let empty: [String: String] = [:]
            cachedVault = empty
            return .loaded(empty)
        }
        if status == errSecSuccess {
            guard let data = item as? Data,
                  let decoded = try? JSONDecoder().decode([String: String].self, from: data)
            else {
                return .unavailable(errSecDecode)
            }
            cachedVault = decoded
            return .loaded(decoded)
        }
        return .unavailable(status)
    }

    private static func saveVaultLocked(_ vault: [String: String]) -> Bool {
        guard let data = try? JSONEncoder().encode(vault) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: vaultAccount,
        ]
        let updateStatus = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if updateStatus == errSecSuccess {
            return true
        }
        if updateStatus == errSecItemNotFound {
            var attributes = query
            attributes[kSecValueData as String] = data
            return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    private static func loadLegacyItemLocked(account: String) -> LegacyLoadResult {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return .notFound
        }
        guard status == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8)
        else {
            return .unavailable(status == errSecSuccess ? errSecDecode : status)
        }
        return .found(value)
    }

    private static func deleteLegacyItemLocked(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
