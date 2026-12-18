import Foundation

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
        redisDBSnapshots[key] = RedisDBSnapshot(
            keys: redisKeys,
            nextCursor: redisNextCursor,
            pattern: redisPattern,
            selectedKey: selectedRedisKey,
            valueDetail: redisValueDetail,
            valueText: redisValueText,
            ttlInput: redisTTLInput,
            slowlogText: redisSlowlogText
        )
    }

    private func restoreRedisSnapshot(_ snap: RedisDBSnapshot, database: String) {
        redisKeys = snap.keys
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
        guard let id = selectedProfileID, selectedDatabase != nil else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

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
                dbIndex: currentRedisDBIndex,
                cursor: cursor,
                pattern: effectivePattern,
                count: 200
            )
            redisNextCursor = page.nextCursor
            if reset {
                redisKeys = page.keys
                if let first = redisKeys.first {
                    await selectRedisKey(first)
                } else {
                    selectedRedisKey = nil
                    redisValueDetail = nil
                    redisValueText = ""
                    redisTTLInput = "-1"
                }
            } else {
                let existing = Set(redisKeys.map(\.key))
                let appended = page.keys.filter { !existing.contains($0.key) }
                redisKeys.append(contentsOf: appended)
            }
            statusMessage = redisNextCursor == 0
                ? "共扫描到 \(redisKeys.count) 个键"
                : "已加载 \(redisKeys.count) 个键（还有更多）"
            saveCurrentRedisSnapshot()
        } catch {
            errorMessage = formatError(error)
        }
    }

    func selectRedisKey(_ item: RedisKeyItem) async {
        selectedRedisKey = item
        guard let id = selectedProfileID else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        do {
            let detail = try await backend.getRedisValue(
                connectionId: id,
                dbIndex: currentRedisDBIndex,
                key: item.key
            )
            redisValueDetail = detail
            redisValueText = detail.valueText
            redisTTLInput = String(detail.ttl)
            if let idx = redisKeys.firstIndex(where: { $0.key == item.key }) {
                redisKeys[idx].ttl = detail.ttl
                redisKeys[idx].valuePreview = detail.valueText
                selectedRedisKey = redisKeys[idx]
            }
            saveCurrentRedisSnapshot()
        } catch {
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

    func saveCurrentRedisString() async {
        guard let id = selectedProfileID, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        let ttlVal = Int64(redisTTLInput.trimmingCharacters(in: .whitespaces))
        let effectiveTTL: Int64? = (ttlVal ?? -1) > 0 ? ttlVal : nil

        do {
            try await backend.setRedisString(
                connectionId: id,
                dbIndex: currentRedisDBIndex,
                key: item.key,
                value: redisValueText,
                ttl: effectiveTTL
            )
            statusMessage = "已保存键 \(item.key)"
            await selectRedisKey(item)
        } catch {
            errorMessage = formatError(error)
        }
    }

    func updateCurrentRedisTTL() async {
        guard let id = selectedProfileID, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        guard let ttl = Int64(redisTTLInput.trimmingCharacters(in: .whitespaces)) else {
            errorMessage = "TTL 必须为整数（-1 表示永不过期）"
            return
        }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        do {
            try await backend.setRedisTTL(
                connectionId: id,
                dbIndex: currentRedisDBIndex,
                key: item.key,
                ttl: ttl
            )
            statusMessage = "已更新 TTL：\(ttl < 0 ? "永不过期" : "\(ttl) 秒")"
            await selectRedisKey(item)
        } catch {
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
        guard let id = selectedProfileID, !key.isEmpty else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        do {
            switch type.lowercased() {
            case "hash":
                let f = field.isEmpty ? "field1" : field
                try await backend.redisHashSet(connectionId: id, dbIndex: currentRedisDBIndex, key: key, field: f, value: value, ttl: ttl)
            case "list":
                try await backend.redisListPush(connectionId: id, dbIndex: currentRedisDBIndex, key: key, value: value, ttl: ttl)
            case "set":
                try await backend.redisSetAdd(connectionId: id, dbIndex: currentRedisDBIndex, key: key, member: value, ttl: ttl)
            case "zset":
                try await backend.redisZAdd(connectionId: id, dbIndex: currentRedisDBIndex, key: key, member: value, score: score, ttl: ttl)
            default:
                try await backend.setRedisString(connectionId: id, dbIndex: currentRedisDBIndex, key: key, value: value, ttl: ttl)
            }
            statusMessage = "已创建键 \(key)"
            await loadRedisKeys(reset: true)
            if let created = redisKeys.first(where: { $0.key == key }) {
                await selectRedisKey(created)
            }
        } catch {
            errorMessage = formatError(error)
        }
    }

    func renameSelectedRedisKey(to newKey: String) async {
        guard let id = selectedProfileID, let item = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        let trimmed = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != item.key else { return }

        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        do {
            try await backend.renameRedisKey(connectionId: id, dbIndex: currentRedisDBIndex, oldKey: item.key, newKey: trimmed)
            statusMessage = "已重命名键：\(item.key) -> \(trimmed)"
            await loadRedisKeys(reset: true)
            if let renamed = redisKeys.first(where: { $0.key == trimmed }) {
                await selectRedisKey(renamed)
            }
        } catch {
            errorMessage = formatError(error)
        }
    }

    func deleteSelectedRedisKey() async {
        guard let id = selectedProfileID, let keyItem = selectedRedisKey else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        do {
            try await backend.deleteRedisKey(connectionId: id, dbIndex: currentRedisDBIndex, key: keyItem.key)
            statusMessage = "已删除键 \(keyItem.key)"
            await loadRedisKeys(reset: true)
        } catch {
            errorMessage = formatError(error)
        }
    }

    func deleteRedisKeys(_ keys: [String]) async {
        guard let id = selectedProfileID, !keys.isEmpty else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        var deleted = 0
        do {
            for key in keys {
                try await backend.deleteRedisKey(connectionId: id, dbIndex: currentRedisDBIndex, key: key)
                deleted += 1
            }
            statusMessage = "已删除 \(deleted) 个键"
            await loadRedisKeys(reset: true)
        } catch {
            errorMessage = formatError(error)
        }
    }

    func batchUpdateRedisTTL(keys: [String], ttl: Int64) async {
        guard let id = selectedProfileID, !keys.isEmpty else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        var updated = 0
        do {
            for key in keys {
                try await backend.setRedisTTL(connectionId: id, dbIndex: currentRedisDBIndex, key: key, ttl: ttl)
                updated += 1
            }
            statusMessage = "已批量更新 \(updated) 个键的 TTL（\(ttl < 0 ? "永不过期" : "\(ttl) 秒")）"
            await loadRedisKeys(reset: true)
        } catch {
            errorMessage = formatError(error)
        }
    }

    func loadRedisServerInfo() async {
        guard let id = selectedProfileID else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        do {
            let output = try await backend.executeRedisCommand(
                connectionId: id,
                dbIndex: currentRedisDBIndex,
                command: "INFO"
            )
            redisServerInfoRaw = output
            statusMessage = "已刷新 Redis 服务器信息"
        } catch {
            errorMessage = formatError(error)
            redisServerInfoRaw = "获取 INFO 失败：\(formatError(error))"
        }
    }

    func loadRedisSlowlog() async {
        guard let id = selectedProfileID else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        do {
            let output = try await backend.executeRedisCommand(
                connectionId: id,
                dbIndex: currentRedisDBIndex,
                command: "SLOWLOG GET 30"
            )
            redisSlowlogText = output
            statusMessage = "已获取慢日志"
        } catch {
            errorMessage = formatError(error)
            redisSlowlogText = "获取慢日志失败：\(formatError(error))"
        }
    }

    func flushCurrentRedisDB() async {
        guard let id = selectedProfileID else { return }
        guard !blockIfRedisReadOnly(id) else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        do {
            try await backend.flushRedisDB(connectionId: id, dbIndex: currentRedisDBIndex)
            statusMessage = "已清空 \(selectedDatabase ?? "db0")"
            await loadRedisKeys(reset: true)
        } catch {
            errorMessage = formatError(error)
        }
    }

    // MARK: - Hash / List / Set / ZSet 结构化操作

    func setRedisHashField(field: String, value: String) async {
        guard let id = selectedProfileID, let item = selectedRedisKey, !field.isEmpty else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            try await backend.redisHashSet(connectionId: id, dbIndex: currentRedisDBIndex, key: item.key, field: field, value: value, ttl: nil)
            statusMessage = "已更新 Hash 字段 \(field)"
            await selectRedisKey(item)
        } catch {
            errorMessage = formatError(error)
        }
    }

    func deleteRedisHashField(field: String) async {
        guard let id = selectedProfileID, let item = selectedRedisKey else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            try await backend.redisHashDel(connectionId: id, dbIndex: currentRedisDBIndex, key: item.key, field: field)
            statusMessage = "已删除 Hash 字段 \(field)"
            await selectRedisKey(item)
        } catch {
            errorMessage = formatError(error)
        }
    }

    func pushRedisListItem(value: String) async {
        guard let id = selectedProfileID, let item = selectedRedisKey else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            try await backend.redisListPush(connectionId: id, dbIndex: currentRedisDBIndex, key: item.key, value: value, ttl: nil)
            statusMessage = "已追加 List 元素"
            await selectRedisKey(item)
        } catch {
            errorMessage = formatError(error)
        }
    }

    func updateRedisListItem(index: Int64, value: String) async {
        guard let id = selectedProfileID, let item = selectedRedisKey else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            try await backend.redisListSet(connectionId: id, dbIndex: currentRedisDBIndex, key: item.key, index: index, value: value)
            statusMessage = "已更新 List[\(index)]"
            await selectRedisKey(item)
        } catch {
            errorMessage = formatError(error)
        }
    }

    func removeRedisListItem(index: Int64) async {
        guard let id = selectedProfileID, let item = selectedRedisKey else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            try await backend.redisListRemove(connectionId: id, dbIndex: currentRedisDBIndex, key: item.key, index: index)
            statusMessage = "已移除 List[\(index)]"
            await selectRedisKey(item)
        } catch {
            errorMessage = formatError(error)
        }
    }

    func addRedisSetMember(member: String) async {
        guard let id = selectedProfileID, let item = selectedRedisKey else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            try await backend.redisSetAdd(connectionId: id, dbIndex: currentRedisDBIndex, key: item.key, member: member, ttl: nil)
            statusMessage = "已添加 Set 成员"
            await selectRedisKey(item)
        } catch {
            errorMessage = formatError(error)
        }
    }

    func removeRedisSetMember(member: String) async {
        guard let id = selectedProfileID, let item = selectedRedisKey else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            try await backend.redisSetRemove(connectionId: id, dbIndex: currentRedisDBIndex, key: item.key, member: member)
            statusMessage = "已移除 Set 成员"
            await selectRedisKey(item)
        } catch {
            errorMessage = formatError(error)
        }
    }

    func addRedisZSetMember(member: String, score: Double) async {
        guard let id = selectedProfileID, let item = selectedRedisKey else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            try await backend.redisZAdd(connectionId: id, dbIndex: currentRedisDBIndex, key: item.key, member: member, score: score, ttl: nil)
            statusMessage = "已更新 ZSet 成员"
            await selectRedisKey(item)
        } catch {
            errorMessage = formatError(error)
        }
    }

    func removeRedisZSetMember(member: String) async {
        guard let id = selectedProfileID, let item = selectedRedisKey else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            try await backend.redisZRem(connectionId: id, dbIndex: currentRedisDBIndex, key: item.key, member: member)
            statusMessage = "已移除 ZSet 成员"
            await selectRedisKey(item)
        } catch {
            errorMessage = formatError(error)
        }
    }

    func runRedisCLI() async {
        guard let id = selectedProfileID else { return }
        let cmd = redisCLIInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return }

        if redisCLIHistory.last != cmd {
            redisCLIHistory.append(cmd)
            if redisCLIHistory.count > 100 {
                redisCLIHistory.removeFirst()
            }
        }

        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        do {
            let output = try await backend.executeRedisCommand(
                connectionId: id,
                dbIndex: currentRedisDBIndex,
                command: cmd
            )
            let entry = "redis> \(cmd)\n\(output)"
            redisCLIOutput = redisCLIOutput.isEmpty ? entry : "\(redisCLIOutput)\n\n\(entry)"
            redisCLIInput = ""
            statusMessage = "Redis 命令已执行"
        } catch {
            let errText = formatError(error)
            let entry = "redis> \(cmd)\n(error) \(errText)"
            redisCLIOutput = redisCLIOutput.isEmpty ? entry : "\(redisCLIOutput)\n\n\(entry)"
            errorMessage = errText
        }
    }
}
