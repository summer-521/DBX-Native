import AppKit
import Foundation
import UniformTypeIdentifiers

extension AppState {
    // MARK: - Redis 完整读写、分页扫描、集合操作与命令行

    var currentRedisDBIndex: UInt32 {
        UInt32(selectedDatabase?.replacingOccurrences(of: "db", with: "") ?? "0") ?? 0
    }

    func saveCurrentRedisSnapshot() {
        guard let connID = selectedProfileID,
              let db = selectedDatabase,
              engine(for: connID) == .redis
        else { return }
        let key = databaseKey(connectionID: connID, database: db)
        cacheRedisDBSnapshot(
            RedisDBSnapshot(
                keys: redisKeys,
                nextCursor: redisNextCursor,
                pattern: redisPattern,
                selectedKey: selectedRedisKey,
                valueDetail: redisValueDetail,
                valueText: redisValueText,
                ttlInput: redisTTLInput,
                slowlogText: redisSlowlogText
            ),
            forKey: key
        )
    }

    private func restoreRedisSnapshot(_ snap: RedisDBSnapshot, database: String) {
        redisKeys = snap.keys
        bumpRedisKeyListRevision()
        redisNextCursor = snap.nextCursor
        redisPattern = snap.pattern
        selectedRedisKey = snap.selectedKey
        redisValueDetail = snap.valueDetail
        redisValueText = snap.valueText
        redisTTLInput = snap.ttlInput
        redisSlowlogText = snap.slowlogText
        statusMessage = "\(database)：共 \(snap.keys.count) 个键"
    }

    func openRedisDatabase(connectionID: String, database: String, forceReload: Bool = false) async {
        let targetKey = databaseKey(connectionID: connectionID, database: database)
        if let currentConn = selectedProfileID,
           let currentDB = selectedDatabase,
           (currentConn != connectionID || currentDB != database) {
            saveCurrentRedisSnapshot()
        }

        selectedProfileID = connectionID
        selectedDatabase = database
        selectedSchema = nil
        var list = openedRedisDatabases[connectionID] ?? []
        if !list.contains(database) {
            list.append(database)
            openedRedisDatabases[connectionID] = list
        }
        openedDatabaseKeys.insert(targetKey)

        if !forceReload, let snap = redisDBSnapshots[targetKey] {
            restoreRedisSnapshot(snap, database: database)
            return
        }

        redisKeys = []
        bumpRedisKeyListRevision()
        redisNextCursor = 0
        selectedRedisKey = nil
        redisValueDetail = nil
        redisValueText = ""
        redisTTLInput = "-1"
        redisSlowlogText = ""
        await loadRedisKeys(reset: true)
    }

    func closeRedisDatabase(connectionID: String, database: String) {
        let dbKey = databaseKey(connectionID: connectionID, database: database)
        openedDatabaseKeys.remove(dbKey)
        redisDBSnapshots.removeValue(forKey: dbKey)
        var list = openedRedisDatabases[connectionID] ?? []
        list.removeAll { $0 == database }
        openedRedisDatabases[connectionID] = list

        if selectedProfileID == connectionID && selectedDatabase == database {
            if let nextDB = list.last {
                let nextKey = databaseKey(connectionID: connectionID, database: nextDB)
                selectedDatabase = nextDB
                if let snap = redisDBSnapshots[nextKey] {
                    restoreRedisSnapshot(snap, database: nextDB)
                } else {
                    Task { await openRedisDatabase(connectionID: connectionID, database: nextDB) }
                }
            } else {
                selectedDatabase = nil
                redisKeys = []
                bumpRedisKeyListRevision()
                redisNextCursor = 0
                selectedRedisKey = nil
                redisValueDetail = nil
                redisValueText = ""
                redisTTLInput = "-1"
                redisSlowlogText = ""
                statusMessage = "已关闭 Redis 数据库 \(database)"
            }
        }
    }

    func loadRedisKeys(reset: Bool = true, patternOverride: String? = nil) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        let cursor: UInt64 = reset ? 0 : redisNextCursor
        if !reset && cursor == 0 {
            return
        }

        let effectivePattern: String = {
            if let override = patternOverride, !override.isEmpty {
                return override
            }
            let trimmed = redisPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "*" : trimmed
        }()

        do {
            let page = try await backend.scanRedisKeys(
                connectionId: id,
                dbIndex: dbIndex,
                cursor: cursor,
                pattern: effectivePattern,
                count: 200
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            redisNextCursor = page.nextCursor
            if reset {
                redisKeys = page.keys
                bumpRedisKeyListRevision()
                if let first = redisKeys.first {
                    await selectRedisKey(first)
                } else {
                    selectedRedisKey = nil
                    redisValueDetail = nil
                    redisValueText = ""
                    redisTTLInput = "-1"
                }
            } else {
                let existing = Set(redisKeys.map(\.id))
                let appended = page.keys.filter { !existing.contains($0.id) }
                if !appended.isEmpty {
                    redisKeys.append(contentsOf: appended)
                    bumpRedisKeyListRevision()
                }
            }
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = redisNextCursor == 0
                ? "共扫描到 \(redisKeys.count) 个键"
                : "已加载 \(redisKeys.count) 个键（还有更多）"
            saveCurrentRedisSnapshot()
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func selectRedisKey(_ item: RedisKeyItem) async {
        selectedRedisKey = item
        guard let id = selectedProfileID, let targetDB = selectedDatabase else { return }
        let dbIndex = currentRedisDBIndex
        let requestedID = item.id
        let requestedKey = item.key
        let requestedRaw = item.keyRawBase64
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            let detail = try await backend.getRedisValue(
                connectionId: id,
                dbIndex: dbIndex,
                key: requestedKey,
                keyRawBase64: requestedRaw
            )
            guard selectedProfileID == id,
                  selectedDatabase == targetDB,
                  selectedRedisKey?.id == requestedID
            else { return }
            redisValueDetail = detail
            redisValueText = detail.valueText
            redisTTLInput = String(detail.ttl)
            if let idx = redisKeys.firstIndex(where: { $0.id == requestedID }) {
                let oldTTL = redisKeys[idx].ttl
                redisKeys[idx].ttl = detail.ttl
                redisKeys[idx].valuePreview = detail.isBinary
                    ? "[Binary] \(String(detail.valueText.prefix(120)))"
                    : String(detail.valueText.prefix(256))
                selectedRedisKey = redisKeys[idx]
                if (oldTTL < 0) != (detail.ttl < 0) {
                    bumpRedisKeyListRevision()
                }
            }
            saveCurrentRedisSnapshot()
        } catch {
            guard selectedProfileID == id,
                  selectedDatabase == targetDB,
                  selectedRedisKey?.id == requestedID
            else { return }
            errorMessage = formatError(error)
        }
    }

    func formatRedisValueJSON() {
        guard let data = redisValueText.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: pretty, encoding: .utf8)
        else {
            errorMessage = "当前内容不是合法的 JSON 格式"
            return
        }
        redisValueText = str
        statusMessage = "已格式化 JSON"
    }

    private func blockIfRedisReadOnly(_ connectionID: String) -> Bool {
        guard isReadOnlyConnection(connectionID) else { return false }
        errorMessage = "当前 Redis 连接已开启只读保护模式，已阻止写入/删除操作。"
        statusMessage = "只读模式已拦截"
        return true
    }

    func isReadOnlyRedisCommand(_ raw: String) -> Bool {
        let tokens = tokenizeRedisCommand(raw).map { $0.uppercased() }
        guard let cmd = tokens.first, !cmd.isEmpty else { return true }

        let singleReadCommands: Set<String> = [
            "GET", "MGET", "STRLEN", "GETRANGE", "SUBSTR", "EXISTS", "TYPE",
            "TTL", "PTTL", "EXPIRETIME", "PEXPIRETIME", "KEYS", "SCAN", "RANDOMKEY",
            "HGET", "HMGET", "HGETALL", "HKEYS", "HVALS", "HLEN", "HEXISTS", "HSTRLEN", "HRANDFIELD", "HSCAN",
            "LRANGE", "LLEN", "LINDEX", "LPOS",
            "SMEMBERS", "SCARD", "SISMEMBER", "SMISMEMBER", "SRANDMEMBER", "SDIFF", "SINTER", "SINTERCARD", "SUNION", "SSCAN",
            "ZRANGE", "ZREVRANGE", "ZRANGEBYSCORE", "ZREVRANGEBYSCORE", "ZRANGEBYLEX", "ZREVRANGEBYLEX",
            "ZCARD", "ZCOUNT", "ZLEXCOUNT", "ZSCORE", "ZMSCORE", "ZRANK", "ZREVRANK", "ZRANDMEMBER", "ZSCAN",
            "INFO", "DBSIZE", "PING", "ECHO", "TIME", "ROLE", "LASTSAVE",
            "XLEN", "XRANGE", "XREVRANGE", "XPENDING",
            "PFCOUNT", "GEOPOS", "GEODIST", "GEOHASH", "GEOSEARCH",
            "BITCOUNT", "GETBIT", "BITPOS",
            "JSON.GET", "JSON.MGET", "JSON.TYPE", "JSON.STRLEN", "JSON.ARRLEN", "JSON.OBJKEYS", "JSON.OBJLEN",
            "SELECT"
        ]
        if singleReadCommands.contains(cmd) {
            return true
        }

        let sub = tokens.count > 1 ? tokens[1] : ""
        switch cmd {
        case "CONFIG":
            return sub == "GET"
        case "CLIENT":
            return ["LIST", "ID", "INFO", "GETNAME", "TRACKINGINFO"].contains(sub)
        case "SLOWLOG":
            return sub == "GET" || sub == "LEN"
        case "MEMORY":
            return ["USAGE", "STATS", "DOCTOR", "MALLOC-STATS"].contains(sub)
        case "OBJECT":
            return ["ENCODING", "FREQ", "IDLETIME", "REFCOUNT"].contains(sub)
        case "XINFO":
            return ["STREAM", "GROUPS", "CONSUMERS"].contains(sub)
        case "CLUSTER":
            return ["INFO", "NODES", "SLOTS", "SHARDS", "KEYSLOT", "COUNTKEYSINSLOT", "GETKEYSINSLOT", "MYID", "MYSHARDID"].contains(sub)
        case "ACL":
            if ["LIST", "WHOAMI", "USERS", "GETUSER", "CAT"].contains(sub) { return true }
            if sub == "LOG" { return tokens.count < 3 || tokens[2] != "RESET" }
            return false
        case "COMMAND":
            return sub.isEmpty || ["COUNT", "INFO", "DOCS", "LIST", "GETKEYS", "GETKEYSANDFLAGS"].contains(sub)
        case "LATENCY":
            return ["LATEST", "HISTORY", "DOCTOR", "GRAPH", "HISTOGRAM"].contains(sub)
        case "MODULE":
            return sub == "LIST"
        case "FUNCTION":
            return sub == "LIST" || sub == "STATS"
        case "SCRIPT":
            return sub == "EXISTS"
        default:
            return false
        }
    }

    private func tokenizeRedisCommand(_ raw: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character? = nil
        var escaping = false

        for ch in raw {
            if escaping {
                current.append(ch)
                escaping = false
                continue
            }
            if ch == "\\" && quote != "'" {
                escaping = true
                continue
            }
            if let q = quote {
                if ch == q {
                    quote = nil
                } else {
                    current.append(ch)
                }
                continue
            }
            if ch == "\"" || ch == "'" {
                quote = ch
                continue
            }
            if ch.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    func saveCurrentRedisString() async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        guard let detail = redisValueDetail,
              detail.key == item.key,
              detail.keyRawBase64 == item.keyRawBase64
        else {
            errorMessage = "键值详情尚未加载完成，请稍候重试保存。"
            return
        }
        if detail.isBinary {
            errorMessage = "当前键包含二进制数据，暂不支持纯文本覆盖保存，避免破坏原始字节。"
            statusMessage = "二进制键只读保护"
            return
        }
        if detail.truncated {
            errorMessage = "当前键的值超出 64 KB 预览上限，仅加载了截断预览；已阻止覆盖保存以防丢失尾部数据。"
            statusMessage = "大值截断只读保护"
            return
        }
        let dbIndex = currentRedisDBIndex
        let valueToSave = redisValueText
        let ttlVal = Int64(redisTTLInput.trimmingCharacters(in: .whitespaces))
        let effectiveTTL: Int64? = (ttlVal ?? -1) > 0 ? ttlVal : nil

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            try await backend.setRedisString(
                connectionId: id,
                dbIndex: dbIndex,
                key: item.key,
                keyRawBase64: item.keyRawBase64,
                value: valueToSave,
                ttl: effectiveTTL
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已保存键 \(item.key)"
            await selectRedisKey(item)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func updateCurrentRedisTTL() async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        guard let ttl = Int64(redisTTLInput.trimmingCharacters(in: .whitespaces)) else {
            errorMessage = "TTL 必须为整数（-1 表示永不过期）"
            return
        }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            try await backend.setRedisTTL(
                connectionId: id,
                dbIndex: dbIndex,
                key: item.key,
                keyRawBase64: item.keyRawBase64,
                ttl: ttl
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已更新 TTL：\(ttl < 0 ? "永不过期" : "\(ttl) 秒")"
            await selectRedisKey(item)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func createRedisKey(
        key: String,
        type: String = "string",
        value: String,
        field: String = "",
        score: Double = 0,
        ttl: Int64?
    ) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, !key.isEmpty else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            switch type.lowercased() {
            case "hash":
                let f = field.isEmpty ? "field1" : field
                try await backend.redisHashSet(connectionId: id, dbIndex: dbIndex, key: key, keyRawBase64: nil, field: f, value: value, ttl: ttl)
            case "list":
                try await backend.redisListPush(connectionId: id, dbIndex: dbIndex, key: key, keyRawBase64: nil, value: value, ttl: ttl)
            case "set":
                try await backend.redisSetAdd(connectionId: id, dbIndex: dbIndex, key: key, keyRawBase64: nil, member: value, ttl: ttl)
            case "zset":
                try await backend.redisZAdd(connectionId: id, dbIndex: dbIndex, key: key, keyRawBase64: nil, member: value, score: score, ttl: ttl)
            default:
                try await backend.setRedisString(connectionId: id, dbIndex: dbIndex, key: key, keyRawBase64: nil, value: value, ttl: ttl)
            }
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已创建键 \(key)"
            await loadRedisKeys(reset: true)
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            if let created = redisKeys.first(where: { $0.key == key }) {
                await selectRedisKey(created)
            }
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func renameSelectedRedisKey(to newKey: String) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let trimmed = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != item.key else { return }
        let dbIndex = currentRedisDBIndex

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            try await backend.renameRedisKey(
                connectionId: id,
                dbIndex: dbIndex,
                oldKey: item.key,
                oldKeyRawBase64: item.keyRawBase64,
                newKey: trimmed
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已重命名键：\(item.key) -> \(trimmed)"
            await loadRedisKeys(reset: true)
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            if let renamed = redisKeys.first(where: { $0.key == trimmed }) {
                await selectRedisKey(renamed)
            }
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func deleteSelectedRedisKey() async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let keyItem = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            try await backend.deleteRedisKey(
                connectionId: id,
                dbIndex: dbIndex,
                key: keyItem.key,
                keyRawBase64: keyItem.keyRawBase64
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已删除键 \(keyItem.key)"
            await loadRedisKeys(reset: true)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func deleteRedisKeys(_ keyIDs: [String]) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, !keyIDs.isEmpty else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        let itemByID = Dictionary(redisKeys.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var deleted = 0
        do {
            for keyID in keyIDs {
                let targetKey = itemByID[keyID]?.key ?? keyID
                let targetRaw = itemByID[keyID]?.keyRawBase64
                try await backend.deleteRedisKey(
                    connectionId: id,
                    dbIndex: dbIndex,
                    key: targetKey,
                    keyRawBase64: targetRaw
                )
                deleted += 1
            }
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已删除 \(deleted) 个键"
            await loadRedisKeys(reset: true)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func batchUpdateRedisTTL(keys keyIDs: [String], ttl: Int64) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, !keyIDs.isEmpty else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        let itemByID = Dictionary(redisKeys.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var updated = 0
        do {
            for keyID in keyIDs {
                let targetKey = itemByID[keyID]?.key ?? keyID
                let targetRaw = itemByID[keyID]?.keyRawBase64
                try await backend.setRedisTTL(
                    connectionId: id,
                    dbIndex: dbIndex,
                    key: targetKey,
                    keyRawBase64: targetRaw,
                    ttl: ttl
                )
                updated += 1
            }
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已批量更新 \(updated) 个键的 TTL（\(ttl < 0 ? "永不过期" : "\(ttl) 秒")）"
            await loadRedisKeys(reset: true)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func loadRedisServerInfo() async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            let output = try await backend.executeRedisCommand(
                connectionId: id,
                dbIndex: dbIndex,
                command: "INFO"
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            redisServerInfoRaw = output
            statusMessage = "已刷新 Redis 服务器信息"
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
            redisServerInfoRaw = "获取 INFO 失败：\(formatError(error))"
        }
    }

    func loadRedisSlowlog() async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            let output = try await backend.executeRedisCommand(
                connectionId: id,
                dbIndex: dbIndex,
                command: "SLOWLOG GET 30"
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            redisSlowlogText = output
            statusMessage = "已获取慢日志"
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
            redisSlowlogText = "获取慢日志失败：\(formatError(error))"
        }
    }

    func flushCurrentRedisDB() async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            try await backend.flushRedisDB(connectionId: id, dbIndex: dbIndex)
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已清空 \(targetDB)"
            await loadRedisKeys(reset: true)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    // MARK: - Hash / List / Set / ZSet 结构化操作

    func setRedisHashField(field: String, value: String) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let item = selectedRedisKey, !field.isEmpty else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            try await backend.redisHashSet(connectionId: id, dbIndex: dbIndex, key: item.key, keyRawBase64: item.keyRawBase64, field: field, value: value, ttl: nil)
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已更新 Hash 字段 \(field)"
            await selectRedisKey(item)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func deleteRedisHashField(field: String) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            try await backend.redisHashDel(connectionId: id, dbIndex: dbIndex, key: item.key, keyRawBase64: item.keyRawBase64, field: field)
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已删除 Hash 字段 \(field)"
            await selectRedisKey(item)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func pushRedisListItem(value: String) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            try await backend.redisListPush(connectionId: id, dbIndex: dbIndex, key: item.key, keyRawBase64: item.keyRawBase64, value: value, ttl: nil)
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已追加 List 元素"
            await selectRedisKey(item)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func updateRedisListItem(index: Int64, value: String) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            try await backend.redisListSet(connectionId: id, dbIndex: dbIndex, key: item.key, keyRawBase64: item.keyRawBase64, index: index, value: value)
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已更新 List[\(index)]"
            await selectRedisKey(item)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func removeRedisListItem(index: Int64) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            try await backend.redisListRemove(connectionId: id, dbIndex: dbIndex, key: item.key, keyRawBase64: item.keyRawBase64, index: index)
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已移除 List[\(index)]"
            await selectRedisKey(item)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func addRedisSetMember(member: String) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            try await backend.redisSetAdd(connectionId: id, dbIndex: dbIndex, key: item.key, keyRawBase64: item.keyRawBase64, member: member, ttl: nil)
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已添加 Set 成员"
            await selectRedisKey(item)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func removeRedisSetMember(member: String) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            try await backend.redisSetRemove(connectionId: id, dbIndex: dbIndex, key: item.key, keyRawBase64: item.keyRawBase64, member: member)
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已移除 Set 成员"
            await selectRedisKey(item)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func addRedisZSetMember(member: String, score: Double) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            try await backend.redisZAdd(connectionId: id, dbIndex: dbIndex, key: item.key, keyRawBase64: item.keyRawBase64, member: member, score: score, ttl: nil)
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已更新 ZSet 成员"
            await selectRedisKey(item)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func removeRedisZSetMember(member: String) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            try await backend.redisZRem(connectionId: id, dbIndex: dbIndex, key: item.key, keyRawBase64: item.keyRawBase64, member: member)
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已移除 ZSet 成员"
            await selectRedisKey(item)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func runRedisCLI() async {
        guard let id = selectedProfileID else { return }
        let targetDB = selectedDatabase
        let dbIndex = currentRedisDBIndex
        let cmd = redisCLIInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return }

        if isReadOnlyConnection(id) && !isReadOnlyRedisCommand(cmd) {
            let roMsg = "只读模式已拦截非只读 Redis 命令：\(cmd)"
            appendRedisCLIEntry("redis> \(cmd)\n(blocked) \(roMsg)")
            errorMessage = roMsg
            statusMessage = "只读模式已拦截"
            return
        }

        if redisCLIHistory.last != cmd {
            redisCLIHistory.append(cmd)
            if redisCLIHistory.count > 100 {
                redisCLIHistory.removeFirst()
            }
        }

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            let output = try await backend.executeRedisCommand(
                connectionId: id,
                dbIndex: dbIndex,
                command: cmd
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            appendRedisCLIEntry("redis> \(cmd)\n\(output)")
            redisCLIInput = ""
            statusMessage = "Redis 命令已执行"
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            let errText = formatError(error)
            appendRedisCLIEntry("redis> \(cmd)\n(error) \(errText)")
            errorMessage = errText
        }
    }

    // MARK: - 批量导出 / 导入 Redis Keys (JSON)

    func exportRedisKeysJSON(keys: [RedisKeyItem]? = nil) async {
        guard let id = selectedProfileID else { return }
        let targets = keys ?? redisKeys
        guard !targets.isEmpty else {
            statusMessage = "当前没有可导出的 Redis 键"
            return
        }

        let panel = NSSavePanel()
        panel.nameFieldStringValue = "redis_db\(currentRedisDBIndex)_keys.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            var exported: [[String: Any]] = []
            var truncatedCount = 0
            var binaryCount = 0
            for (idx, item) in targets.enumerated() {
                let detail = try await backend.getRedisValue(
                    connectionId: id,
                    dbIndex: dbIndex,
                    key: item.key,
                    keyRawBase64: item.keyRawBase64
                )
                if detail.truncated { truncatedCount += 1 }
                if detail.isBinary { binaryCount += 1 }
                var record: [String: Any] = [
                    "key": detail.key,
                    "type": detail.redisType,
                    "ttl": detail.ttl,
                ]
                if detail.truncated { record["truncated"] = true }
                if detail.isBinary { record["isBinary"] = true }
                switch detail.redisType.lowercased() {
                case "string":
                    record["value"] = detail.valueText
                case "hash":
                    var dict: [String: String] = [:]
                    for e in detail.entries {
                        if let f = e.field { dict[f] = e.value }
                    }
                    record["entries"] = dict
                case "list", "set":
                    record["entries"] = detail.entries.map(\.value)
                case "zset":
                    record["entries"] = detail.entries.map { ["member": $0.value, "score": $0.score ?? 0] }
                default:
                    record["value"] = detail.valueText
                }
                exported.append(record)
                if (idx + 1) % 25 == 0 || idx + 1 == targets.count {
                    statusMessage = "正在导出 Redis 键：\(idx + 1)/\(targets.count)…"
                }
            }

            let data = try JSONSerialization.data(withJSONObject: exported, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: url, options: .atomic)
            var warnings: [String] = []
            if truncatedCount > 0 { warnings.append("\(truncatedCount) 个已截断") }
            if binaryCount > 0 { warnings.append("\(binaryCount) 个含二进制") }
            if warnings.isEmpty {
                statusMessage = "已导出 \(exported.count) 个 Redis 键至 \(url.lastPathComponent)"
            } else {
                statusMessage = "已导出 \(exported.count) 个 Redis 键至 \(url.lastPathComponent)（注意：\(warnings.joined(separator: "、"))）"
            }
        } catch {
            errorMessage = formatError(error)
            statusMessage = "导出 Redis 键失败"
        }
    }

    func importRedisKeysJSON() async {
        guard let id = selectedProfileID else { return }
        guard !blockIfRedisReadOnly(id) else { return }

        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            let data = try Data(contentsOf: url)
            guard let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                errorMessage = "JSON 格式无效：根节点应为键对象数组。"
                return
            }

            var imported = 0
            for item in items {
                guard let key = item["key"] as? String, !key.isEmpty else { continue }
                let type = (item["type"] as? String ?? "string").lowercased()
                let ttlRaw = (item["ttl"] as? NSNumber)?.int64Value ?? -1
                let ttl: Int64? = ttlRaw > 0 ? ttlRaw : nil

                switch type {
                case "hash":
                    if let dict = item["entries"] as? [String: Any] {
                        try? await backend.deleteRedisKey(connectionId: id, dbIndex: dbIndex, key: key, keyRawBase64: nil)
                        for (field, val) in dict {
                            try await backend.redisHashSet(
                                connectionId: id,
                                dbIndex: dbIndex,
                                key: key,
                                keyRawBase64: nil,
                                field: field,
                                value: "\(val)",
                                ttl: ttl
                            )
                        }
                    }
                case "list":
                    if let arr = item["entries"] as? [Any] {
                        try? await backend.deleteRedisKey(connectionId: id, dbIndex: dbIndex, key: key, keyRawBase64: nil)
                        for val in arr {
                            try await backend.redisListPush(
                                connectionId: id,
                                dbIndex: dbIndex,
                                key: key,
                                keyRawBase64: nil,
                                value: "\(val)",
                                ttl: ttl
                            )
                        }
                    }
                case "set":
                    if let arr = item["entries"] as? [Any] {
                        try? await backend.deleteRedisKey(connectionId: id, dbIndex: dbIndex, key: key, keyRawBase64: nil)
                        for val in arr {
                            try await backend.redisSetAdd(
                                connectionId: id,
                                dbIndex: dbIndex,
                                key: key,
                                keyRawBase64: nil,
                                member: "\(val)",
                                ttl: ttl
                            )
                        }
                    }
                case "zset":
                    if let arr = item["entries"] as? [[String: Any]] {
                        try? await backend.deleteRedisKey(connectionId: id, dbIndex: dbIndex, key: key, keyRawBase64: nil)
                        for entry in arr {
                            guard let member = entry["member"] as? String else { continue }
                            let score = (entry["score"] as? NSNumber)?.doubleValue ?? 0
                            try await backend.redisZAdd(
                                connectionId: id,
                                dbIndex: dbIndex,
                                key: key,
                                keyRawBase64: nil,
                                member: member,
                                score: score,
                                ttl: ttl
                            )
                        }
                    }
                default:
                    let val = item["value"] as? String ?? ""
                    try await backend.setRedisString(
                        connectionId: id,
                        dbIndex: dbIndex,
                        key: key,
                        keyRawBase64: nil,
                        value: val,
                        ttl: ttl
                    )
                }
                imported += 1
            }

            statusMessage = "已从 \(url.lastPathComponent) 导入 \(imported) 个 Redis 键"
            await loadRedisKeys(reset: true)
        } catch {
            errorMessage = formatError(error)
            statusMessage = "导入 Redis 键失败"
        }
    }
}
