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
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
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
            "HTTL", "HPTTL", "HEXPIRETIME", "HPEXPIRETIME",
            "EVAL_RO", "EVALSHA_RO",
            "FT.SEARCH", "FT.INFO", "FT._LIST", "FT.EXPLAIN", "FT.PROFILE", "FT.AGGREGATE",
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
        case "PUBSUB":
            return ["CHANNELS", "NUMSUB", "NUMPAT", "SHARDCHANNELS", "SHARDNUMSUB"].contains(sub)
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
        let isJSONType = detail.redisType.lowercased() == "rejson-rl" || detail.redisType.lowercased() == "json"

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            if isJSONType {
                try await backend.redisJsonSet(
                    connectionId: id,
                    dbIndex: dbIndex,
                    key: item.key,
                    keyRawBase64: item.keyRawBase64,
                    value: valueToSave,
                    ttl: effectiveTTL
                )
            } else {
                try await backend.setRedisString(
                    connectionId: id,
                    dbIndex: dbIndex,
                    key: item.key,
                    keyRawBase64: item.keyRawBase64,
                    value: valueToSave,
                    ttl: effectiveTTL
                )
            }
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = isJSONType ? "已通过 JSON.SET 保存键 \(item.key)" : "已保存键 \(item.key)"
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
        let rawKeys: [String] = keyIDs.map { keyID in
            if let b64 = itemByID[keyID]?.keyRawBase64, !b64.isEmpty {
                return b64
            }
            let rawStr = itemByID[keyID]?.key ?? keyID
            return Data(rawStr.utf8).base64EncodedString()
        }
        do {
            let deleted = try await backend.redisDeleteKeys(
                connectionId: id,
                dbIndex: dbIndex,
                keysRawBase64: rawKeys
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已通过 Pipeline 删除 \(deleted) 个键"
            await loadRedisKeys(reset: true)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func deleteRedisKeysByPattern(_ pattern: String) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            let deleted = try await backend.redisDeleteKeysByPattern(
                connectionId: id,
                dbIndex: dbIndex,
                pattern: trimmed
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已按模式 \(trimmed) 服务端删除 \(deleted) 个键"
            await loadRedisKeys(reset: true)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func batchUpdateRedisTTL(keys keyIDs: [String], ttl: Int64) async {
        await batchSetRedisExpiry(keys: keyIDs, mode: ttl < 0 ? "persist" : "ttl", value: ttl)
    }

    func batchUpdateRedisExpireAt(keys keyIDs: [String], expireAt: Int64) async {
        await batchSetRedisExpiry(keys: keyIDs, mode: "expire_at", value: expireAt)
    }

    private func batchSetRedisExpiry(keys keyIDs: [String], mode: String, value: Int64) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, !keyIDs.isEmpty else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        let itemByID = Dictionary(redisKeys.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let rawKeys: [String] = keyIDs.map { keyID in
            if let b64 = itemByID[keyID]?.keyRawBase64, !b64.isEmpty {
                return b64
            }
            let rawStr = itemByID[keyID]?.key ?? keyID
            return Data(rawStr.utf8).base64EncodedString()
        }
        do {
            let res = try await backend.redisSetKeysExpiry(
                connectionId: id,
                dbIndex: dbIndex,
                keysRawBase64: rawKeys,
                mode: mode,
                value: value
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            let desc: String = {
                switch mode {
                case "persist": return "永不过期"
                case "expire_at": return "指定时间过期"
                default: return "\(value) 秒"
                }
            }()
            statusMessage = "已通过 Pipeline 更新 \(res.applied) 个键的 TTL（\(desc)）"
            await loadRedisKeys(reset: true)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func loadRedisServerInfo() async {
        guard let id = selectedProfileID, connectedIDs.contains(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            async let infoTask = backend.executeRedisCommand(
                connectionId: id,
                dbIndex: dbIndex,
                command: "INFO"
            )
            async let dbsTask = try? backend.listDatabases(connectionId: id)
            let (output, refreshedDBs) = try await (infoTask, dbsTask)
            guard selectedProfileID == id else { return }
            redisServerInfoRaw = output
            if let refreshedDBs, !refreshedDBs.isEmpty {
                databasesByConnection[id] = refreshedDBs
            }
            statusMessage = "已刷新 Redis 服务器信息"
        } catch {
            guard selectedProfileID == id else { return }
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

    func pushRedisListItem(value: String, pushLeft: Bool = false) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            try await backend.redisListPushWithSide(
                connectionId: id,
                dbIndex: dbIndex,
                key: item.key,
                keyRawBase64: item.keyRawBase64,
                value: value,
                ttl: nil,
                pushLeft: pushLeft
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = pushLeft ? "已从左侧推入 List 元素 (LPUSH)" : "已从右侧追加 List 元素 (RPUSH)"
            await selectRedisKey(item)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func updateRedisHashField(oldField: String, newField: String, value: String) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            try await backend.redisHashFieldUpdate(
                connectionId: id,
                dbIndex: dbIndex,
                key: item.key,
                keyRawBase64: item.keyRawBase64,
                oldField: oldField,
                newField: newField,
                value: value
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已原子更新 Hash 字段 \(newField)"
            await selectRedisKey(item)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func setRedisHashFieldTTL(field: String, ttl: Int64) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            try await backend.redisSetHashFieldTTL(
                connectionId: id,
                dbIndex: dbIndex,
                key: item.key,
                keyRawBase64: item.keyRawBase64,
                field: field,
                ttl: ttl
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = ttl < 0 ? "已移除字段 \(field) 过期时间" : "已设置字段 \(field) TTL = \(ttl)s"
            await selectRedisKey(item)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func updateRedisZSetMember(originalMember: String, expectedScore: String, member: String, score: String) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            try await backend.redisZSetUpdate(
                connectionId: id,
                dbIndex: dbIndex,
                key: item.key,
                keyRawBase64: item.keyRawBase64,
                originalMember: originalMember,
                expectedScore: expectedScore,
                member: member,
                score: score
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已原子更新 ZSet 成员 \(member)"
            await selectRedisKey(item)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func addRedisStreamEntry(entryID: String, fieldsJSON: String) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            try await backend.redisStreamAddFields(
                connectionId: id,
                dbIndex: dbIndex,
                key: item.key,
                keyRawBase64: item.keyRawBase64,
                entryId: entryID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "*" : entryID,
                fieldsJson: fieldsJSON,
                ttl: nil
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已向 Stream \(item.key) 写入新消息"
            await selectRedisKey(item)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func deleteRedisStreamEntries(_ entryIDs: [String]) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let item = selectedRedisKey, !entryIDs.isEmpty else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            let deleted = try await backend.redisStreamDel(
                connectionId: id,
                dbIndex: dbIndex,
                key: item.key,
                keyRawBase64: item.keyRawBase64,
                entryIds: entryIDs
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已从 Stream 删除 \(deleted) 条消息 (XDEL)"
            await selectRedisKey(item)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func trimRedisStream(maxLen: UInt64, approximate: Bool = true) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            let trimmed = try await backend.redisStreamTrim(
                connectionId: id,
                dbIndex: dbIndex,
                key: item.key,
                keyRawBase64: item.keyRawBase64,
                maxLen: maxLen,
                approximate: approximate
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已裁剪 Stream，共移除 \(trimmed) 条旧消息 (XTRIM)"
            await selectRedisKey(item)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func loadMoreRedisCollection(filterQuery: String? = nil, sortDirection: String? = nil, reset: Bool = false) async {
        guard let id = selectedProfileID,
              let targetDB = selectedDatabase,
              let detail = redisValueDetail,
              let item = selectedRedisKey
        else { return }
        let cursor: UInt64 = reset ? 0 : (detail.nextCursor ?? 0)
        if !reset && detail.nextCursor == nil { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            let page = try await backend.redisLoadMoreCollection(
                connectionId: id,
                dbIndex: dbIndex,
                key: detail.key,
                keyRawBase64: detail.keyRawBase64,
                keyType: detail.redisType.lowercased(),
                cursor: cursor,
                count: 200,
                filterQuery: filterQuery?.isEmpty == true ? nil : filterQuery,
                sortDirection: sortDirection
            )
            guard selectedProfileID == id, selectedDatabase == targetDB, selectedRedisKey?.id == item.id else { return }
            let mergedEntries = reset ? page.entries : (detail.entries + page.entries)
            let isTrunc = page.nextCursor != nil
            redisValueDetail = RedisValueDetail(
                key: detail.key,
                keyRawBase64: detail.keyRawBase64,
                redisType: detail.redisType,
                ttl: detail.ttl,
                valueText: detail.valueText,
                entries: mergedEntries,
                isBinary: detail.isBinary,
                rawBase64: detail.rawBase64,
                truncated: isTrunc,
                totalBytes: detail.totalBytes,
                totalCount: detail.totalCount,
                nextCursor: page.nextCursor,
                streamNextCursor: detail.streamNextCursor
            )
            statusMessage = "已加载 \(mergedEntries.count) 条集合成员"
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func loadMoreRedisStream(newestFirst: Bool = false, reset: Bool = false) async {
        guard let id = selectedProfileID,
              let targetDB = selectedDatabase,
              let detail = redisValueDetail,
              let item = selectedRedisKey
        else { return }
        let cursor = reset ? nil : detail.streamNextCursor
        if !reset && cursor == nil { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            let page = try await backend.redisGetStreamPage(
                connectionId: id,
                dbIndex: dbIndex,
                key: detail.key,
                keyRawBase64: detail.keyRawBase64,
                cursor: cursor,
                newestFirst: newestFirst
            )
            guard selectedProfileID == id, selectedDatabase == targetDB, selectedRedisKey?.id == item.id else { return }
            let merged = reset ? page.entries : (detail.entries + page.entries)
            redisValueDetail = RedisValueDetail(
                key: detail.key,
                keyRawBase64: detail.keyRawBase64,
                redisType: detail.redisType,
                ttl: detail.ttl,
                valueText: detail.valueText,
                entries: merged,
                isBinary: detail.isBinary,
                rawBase64: detail.rawBase64,
                truncated: page.nextCursor != nil,
                totalBytes: detail.totalBytes,
                totalCount: detail.totalCount,
                nextCursor: detail.nextCursor,
                streamNextCursor: page.nextCursor
            )
            statusMessage = "已加载 \(merged.count) 条 Stream 消息"
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func loadFullRedisRawValue() async {
        guard let id = selectedProfileID,
              let targetDB = selectedDatabase,
              let detail = redisValueDetail,
              let item = selectedRedisKey
        else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            let raw = try await backend.redisGetRawValue(
                connectionId: id,
                dbIndex: dbIndex,
                key: detail.key,
                keyRawBase64: detail.keyRawBase64
            )
            guard selectedProfileID == id, selectedDatabase == targetDB, selectedRedisKey?.id == item.id else { return }
            redisValueDetail = RedisValueDetail(
                key: detail.key,
                keyRawBase64: detail.keyRawBase64,
                redisType: detail.redisType,
                ttl: detail.ttl,
                valueText: raw.textLossy,
                entries: detail.entries,
                isBinary: raw.isBinary,
                rawBase64: raw.rawBase64,
                truncated: false,
                totalBytes: raw.byteLen,
                totalCount: detail.totalCount,
                nextCursor: detail.nextCursor,
                streamNextCursor: detail.streamNextCursor
            )
            redisValueText = raw.textLossy
            statusMessage = "已加载完整值（\(ByteCountFormatter.string(fromByteCount: Int64(clamping: raw.byteLen), countStyle: .binary))）"
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func downloadCurrentRedisRawValue() async {
        guard let id = selectedProfileID, let detail = redisValueDetail else { return }
        let panel = NSSavePanel()
        let safeName = detail.key.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        panel.nameFieldStringValue = "\(safeName).bin"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            let raw = try await backend.redisGetRawValue(
                connectionId: id,
                dbIndex: dbIndex,
                key: detail.key,
                keyRawBase64: detail.keyRawBase64
            )
            guard let data = Data(base64Encoded: raw.rawBase64) else {
                errorMessage = "解码原始字节失败"
                return
            }
            try data.write(to: url, options: .atomic)
            statusMessage = "已下载完整原始值至 \(url.lastPathComponent)（\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .binary))）"
        } catch {
            errorMessage = formatError(error)
        }
    }

    func searchRedisKeysByValue(valueQuery: String, reset: Bool = true) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase else { return }
        let trimmed = valueQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            await loadRedisKeys(reset: true)
            return
        }
        let dbIndex = currentRedisDBIndex
        let cursor: UInt64 = reset ? 0 : redisNextCursor
        let pattern = redisPattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "*" : redisPattern
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            let page = try await backend.redisScanValuesPage(
                connectionId: id,
                dbIndex: dbIndex,
                cursor: cursor,
                pattern: pattern,
                valueQuery: trimmed,
                includeKeyMatches: false,
                count: 200
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            if reset {
                redisKeys = page.keys
            } else {
                let existing = Set(redisKeys.map(\.id))
                redisKeys.append(contentsOf: page.keys.filter { !existing.contains($0.id) })
            }
            redisNextCursor = page.nextCursor
            redisKeyListRevision &+= 1
            statusMessage = "按值搜索「\(trimmed)」命中 \(redisKeys.count) 个键\(page.nextCursor == 0 ? "（扫描完毕）" : "（可继续加载）")"
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func moveCurrentRedisKey(toDB targetDBIndex: Int) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let dbIndex = currentRedisDBIndex
        let escapedKey = item.key.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            _ = try await backend.executeRedisCommand(
                connectionId: id,
                dbIndex: dbIndex,
                command: "MOVE \"\(escapedKey)\" \(targetDBIndex)"
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已将键 \(item.key) 移动至 db\(targetDBIndex)"
            selectedRedisKey = nil
            redisValueDetail = nil
            await loadRedisKeys(reset: true)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func copyCurrentRedisKey(to newKey: String, replace: Bool = false) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let trimmed = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let dbIndex = currentRedisDBIndex
        let escSrc = item.key.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let escDst = trimmed.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        do {
            let cmd = replace ? "COPY \"\(escSrc)\" \"\(escDst)\" REPLACE" : "COPY \"\(escSrc)\" \"\(escDst)\""
            _ = try await backend.executeRedisCommand(connectionId: id, dbIndex: dbIndex, command: cmd)
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已复制键 \(item.key) → \(trimmed)"
            await loadRedisKeys(reset: true)
        } catch {
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            errorMessage = formatError(error)
        }
    }

    func batchRenameRedisPrefix(oldPrefix: String, newPrefix: String, keys: [RedisKeyItem]) async {
        guard let id = selectedProfileID, let targetDB = selectedDatabase else { return }
        guard !blockIfRedisReadOnly(id), !oldPrefix.isEmpty, oldPrefix != newPrefix else { return }
        let dbIndex = currentRedisDBIndex
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }
        var renamed = 0
        do {
            for item in keys where item.key.hasPrefix(oldPrefix) {
                let targetKey = newPrefix + item.key.dropFirst(oldPrefix.count)
                try await backend.renameRedisKey(
                    connectionId: id,
                    dbIndex: dbIndex,
                    oldKey: item.key,
                    oldKeyRawBase64: item.keyRawBase64,
                    newKey: targetKey
                )
                renamed += 1
            }
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            statusMessage = "已批量重命名 \(renamed) 个键（\(oldPrefix) → \(newPrefix)）"
            await loadRedisKeys(reset: true)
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
        let startTime = Date()
        let connName = profile(for: id)?.name ?? id

        do {
            let output = try await backend.executeRedisCommand(
                connectionId: id,
                dbIndex: dbIndex,
                command: cmd
            )
            let elapsedMs = max(0, Int(Date().timeIntervalSince(startTime) * 1000))
            recordRedisCommandLog(
                connectionID: id,
                connectionName: connName,
                dbIndex: dbIndex,
                command: cmd,
                output: output,
                succeeded: true,
                durationMs: elapsedMs
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            appendRedisCLIEntry("redis> \(cmd)\n\(output)")
            redisCLIInput = ""
            statusMessage = "Redis 命令已执行"
            if showInspector {
                Task { await self.loadRedisServerInfo() }
            }
        } catch {
            let elapsedMs = max(0, Int(Date().timeIntervalSince(startTime) * 1000))
            let errText = formatError(error)
            recordRedisCommandLog(
                connectionID: id,
                connectionName: connName,
                dbIndex: dbIndex,
                command: cmd,
                output: errText,
                succeeded: false,
                durationMs: elapsedMs
            )
            guard selectedProfileID == id, selectedDatabase == targetDB else { return }
            appendRedisCLIEntry("redis> \(cmd)\n(error) \(errText)")
            errorMessage = errText
        }
    }

    private func recordRedisCommandLog(
        connectionID: String,
        connectionName: String,
        dbIndex: UInt32,
        command: String,
        output: String,
        succeeded: Bool,
        durationMs: Int
    ) {
        let trimmedOut = output
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = trimmedOut.count > 160 ? String(trimmedOut.prefix(160)) + "…" : trimmedOut
        let entry = RedisCommandLogEntry(
            id: UUID(),
            connectionID: connectionID,
            connectionName: connectionName,
            dbIndex: dbIndex,
            command: command,
            outputPreview: preview,
            succeeded: succeeded,
            durationMs: durationMs,
            executedAt: Date()
        )
        redisCommandLogs.insert(entry, at: 0)
        if redisCommandLogs.count > 100 {
            redisCommandLogs.removeLast(redisCommandLogs.count - 100)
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
                var isTrunc = detail.truncated
                var stringValue = detail.valueText
                if detail.redisType.lowercased() == "string" && detail.truncated {
                    if let fullRaw = try? await backend.redisGetRawValue(
                        connectionId: id,
                        dbIndex: dbIndex,
                        key: item.key,
                        keyRawBase64: item.keyRawBase64
                    ) {
                        stringValue = fullRaw.textLossy
                        isTrunc = false
                    }
                }
                if isTrunc { truncatedCount += 1 }
                if detail.isBinary { binaryCount += 1 }
                var record: [String: Any] = [
                    "key": detail.key,
                    "type": detail.redisType,
                    "ttl": detail.ttl,
                ]
                if isTrunc { record["truncated"] = true }
                if detail.isBinary { record["isBinary"] = true }
                switch detail.redisType.lowercased() {
                case "string":
                    record["value"] = stringValue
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

            let data = try JSONSerialization.data(withJSONObject: exported, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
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
