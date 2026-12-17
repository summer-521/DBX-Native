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
    func testConnection(profile: ConnectionProfile, password: String, sshPassword: String?, sshPassphrase: String?) async throws -> String
    func listDatabases(connectionId: String) async throws -> [DatabaseNode]
    func listSchemas(connectionId: String, database: String) async throws -> [String]
    func listTables(connectionId: String, database: String, schema: String?) async throws -> [TableNode]
    func listDatabaseObjects(connectionId: String, database: String, schema: String?) async throws -> [DatabaseObjectItem]
    func getColumns(connectionId: String, database: String, schema: String?, table: String) async throws -> [ColumnMetadata]
    func listTableIndexes(connectionId: String, database: String, schema: String?, table: String) async throws -> [IndexMetadata]
    func getTableDDL(connectionId: String, database: String, schema: String?, table: String) async throws -> String
    func getObjectDDL(connectionId: String, database: String, schema: String?, objectName: String, objectType: String) async throws -> String
    func executeSQL(connectionId: String, sql: String, database: String?, schema: String?) async throws -> QueryResultSet
    func executeSQLTransaction(connectionId: String, statements: [String], database: String?, schema: String?) async throws -> UInt64
    func splitSQLStatements(engine: DatabaseEngine, sql: String) -> [String]
    func checkSQLRisk(engine: DatabaseEngine, sql: String) -> String?

    func scanRedisKeys(connectionId: String, dbIndex: UInt32, cursor: UInt64, pattern: String, count: UInt32) async throws -> RedisScanPage
    func getRedisValue(connectionId: String, dbIndex: UInt32, key: String) async throws -> RedisValueDetail
    func setRedisString(connectionId: String, dbIndex: UInt32, key: String, value: String, ttl: Int64?) async throws
    func setRedisTTL(connectionId: String, dbIndex: UInt32, key: String, ttl: Int64) async throws
    func deleteRedisKey(connectionId: String, dbIndex: UInt32, key: String) async throws
    func renameRedisKey(connectionId: String, dbIndex: UInt32, oldKey: String, newKey: String) async throws
    func flushRedisDB(connectionId: String, dbIndex: UInt32) async throws
    func redisHashSet(connectionId: String, dbIndex: UInt32, key: String, field: String, value: String, ttl: Int64?) async throws
    func redisHashDel(connectionId: String, dbIndex: UInt32, key: String, field: String) async throws
    func redisListPush(connectionId: String, dbIndex: UInt32, key: String, value: String, ttl: Int64?) async throws
    func redisListSet(connectionId: String, dbIndex: UInt32, key: String, index: Int64, value: String) async throws
    func redisListRemove(connectionId: String, dbIndex: UInt32, key: String, index: Int64) async throws
    func redisSetAdd(connectionId: String, dbIndex: UInt32, key: String, member: String, ttl: Int64?) async throws
    func redisSetRemove(connectionId: String, dbIndex: UInt32, key: String, member: String) async throws
    func redisZAdd(connectionId: String, dbIndex: UInt32, key: String, member: String, score: Double, ttl: Int64?) async throws
    func redisZRem(connectionId: String, dbIndex: UInt32, key: String, member: String) async throws
    func executeRedisCommand(connectionId: String, dbIndex: UInt32, command: String) async throws -> String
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

    func testConnection(profile: ConnectionProfile, password: String, sshPassword: String?, sshPassphrase: String?) async throws -> String {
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

    func getTableDDL(connectionId: String, database: String, schema: String?, table: String) async throws -> String {
        "CREATE TABLE `\(table)` (`id` BIGINT NOT NULL PRIMARY KEY);"
    }

    func getObjectDDL(connectionId: String, database: String, schema: String?, objectName: String, objectType: String) async throws -> String {
        "-- \(objectType) \(objectName)"
    }

    func executeSQL(connectionId: String, sql: String, database: String?, schema: String?) async throws -> QueryResultSet {
        QueryResultSet(columns: ["id", "email"], columnTypes: ["BIGINT", "VARCHAR"], rows: [["1", "alice@dbx.dev"]], affectedRows: 1, executionTimeMs: 4)
    }

    func executeSQLTransaction(connectionId: String, statements: [String], database: String?, schema: String?) async throws -> UInt64 {
        UInt64(statements.count)
    }

    nonisolated func splitSQLStatements(engine: DatabaseEngine, sql: String) -> [String] {
        sql.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    nonisolated func checkSQLRisk(engine: DatabaseEngine, sql: String) -> String? {
        nil
    }

    func scanRedisKeys(connectionId: String, dbIndex: UInt32, cursor: UInt64, pattern: String, count: UInt32) async throws -> RedisScanPage {
        RedisScanPage(nextCursor: 0, keys: redisKeys)
    }

    func getRedisValue(connectionId: String, dbIndex: UInt32, key: String) async throws -> RedisValueDetail {
        if let item = redisKeys.first(where: { $0.key == key }) {
            let entries: [RedisEntryItem] = item.keyType == "hash"
                ? [RedisEntryItem(field: "userId", value: "1001"), RedisEntryItem(field: "role", value: "admin")]
                : []
            return RedisValueDetail(key: item.key, redisType: item.keyType, ttl: item.ttl, valueText: item.valuePreview, entries: entries)
        }
        throw DBXBackendError.queryFailed("Key not found: \(key)")
    }

    func setRedisString(connectionId: String, dbIndex: UInt32, key: String, value: String, ttl: Int64?) async throws {
        if let idx = redisKeys.firstIndex(where: { $0.key == key }) {
            redisKeys[idx].valuePreview = value
            if let ttl { redisKeys[idx].ttl = ttl }
        } else {
            redisKeys.append(RedisKeyItem(key: key, keyType: "string", ttl: ttl ?? -1, valuePreview: value))
        }
    }

    func setRedisTTL(connectionId: String, dbIndex: UInt32, key: String, ttl: Int64) async throws {
        if let idx = redisKeys.firstIndex(where: { $0.key == key }) {
            redisKeys[idx].ttl = ttl
        }
    }

    func deleteRedisKey(connectionId: String, dbIndex: UInt32, key: String) async throws {
        redisKeys.removeAll { $0.key == key }
    }

    func renameRedisKey(connectionId: String, dbIndex: UInt32, oldKey: String, newKey: String) async throws {}
    func flushRedisDB(connectionId: String, dbIndex: UInt32) async throws { redisKeys.removeAll() }
    func redisHashSet(connectionId: String, dbIndex: UInt32, key: String, field: String, value: String, ttl: Int64?) async throws {}
    func redisHashDel(connectionId: String, dbIndex: UInt32, key: String, field: String) async throws {}
    func redisListPush(connectionId: String, dbIndex: UInt32, key: String, value: String, ttl: Int64?) async throws {}
    func redisListSet(connectionId: String, dbIndex: UInt32, key: String, index: Int64, value: String) async throws {}
    func redisListRemove(connectionId: String, dbIndex: UInt32, key: String, index: Int64) async throws {}
    func redisSetAdd(connectionId: String, dbIndex: UInt32, key: String, member: String, ttl: Int64?) async throws {}
    func redisSetRemove(connectionId: String, dbIndex: UInt32, key: String, member: String) async throws {}
    func redisZAdd(connectionId: String, dbIndex: UInt32, key: String, member: String, score: Double, ttl: Int64?) async throws {}
    func redisZRem(connectionId: String, dbIndex: UInt32, key: String, member: String) async throws {}

    func executeRedisCommand(connectionId: String, dbIndex: UInt32, command: String) async throws -> String {
        "OK (\(command))"
    }
}

enum KeychainService {
    private static let serviceName = "com.dbx.native.connections"

    static func savePassword(_ password: String, account: String) {
        if password.isEmpty {
            deletePassword(account: account)
            return
        }
        let data = Data(password.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData as String] = data
        SecItemAdd(attributes as CFDictionary, nil)
    }

    static func deletePassword(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    static func loadPassword(account: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            return ""
        }
        return String(data: data, encoding: .utf8) ?? ""
    }
}
