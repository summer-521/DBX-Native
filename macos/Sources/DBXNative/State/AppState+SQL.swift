import AppKit
import Foundation
import UniformTypeIdentifiers

extension AppState {
    // MARK: - 多标签页 SQL 工作区

    func openNewQuery(connectionID: String, database: String, schema: String? = nil) {
        selectedProfileID = connectionID
        if !database.isEmpty {
            selectedDatabase = database
        }
        if isPostgreSQL(connectionID: connectionID) {
            if let schema, !schema.isEmpty {
                selectedSchema = schema
            }
        } else {
            selectedSchema = nil
        }
        selectedTable = nil
        errorMessage = nil
        activeDesignerID = nil

        let queryCount = sqlTabs.filter { $0.tableName == nil }.count + 1
        let effectiveSchema = isPostgreSQL(connectionID: connectionID) ? (schema ?? selectedSchema) : nil
        let contextLabel = [database.isEmpty ? nil : database, effectiveSchema].compactMap { $0 }.joined(separator: ".")
        let tab = SQLWorkspaceTab(
            title: "查询 \(queryCount)",
            connectionID: connectionID,
            database: database.isEmpty ? nil : database,
            schema: effectiveSchema,
            tableName: nil,
            sqlText: contextLabel.isEmpty ? "" : "-- 当前上下文：\(contextLabel)\n",
            statusMessage: "新建查询"
        )
        sqlTabs.append(tab)
        activeTabID = tab.id
        showingObjectBrowser = false
        statusMessage = "已新建查询"
        persistSessionTabs()
    }

    func selectTab(_ tabID: UUID) async {
        activeTabID = tabID
        activeDesignerID = nil
        showingObjectBrowser = false
        activeEditorSelectedSQL = ""
        guard let tab = activeTab else { return }
        selectedProfileID = tab.connectionID
        selectedDatabase = tab.database
        selectedSchema = tab.schema
        selectedTable = tab.tableName
        errorMessage = tab.errorMessage
        statusMessage = tab.statusMessage

        if let db = tab.database, let table = tab.tableName, tab.columns.isEmpty {
            do {
                let loaded = try await backend.getColumns(
                    connectionId: tab.connectionID,
                    database: db,
                    schema: tab.schema,
                    table: table
                )
                if let idx = sqlTabs.firstIndex(where: { $0.id == tabID }) {
                    sqlTabs[idx].columns = loaded
                }
                cacheTableColumns(loaded, forKey: tableCacheKey(connectionID: tab.connectionID, database: db, schema: tab.schema, table: table))
            } catch {
                errorMessage = formatError(error)
            }
        }
    }

    func guardPendingGridChanges(
        tabID: UUID? = nil,
        actionName: String,
        proceed: @escaping @MainActor () async -> Void
    ) {
        let resolvedID = tabID ?? activeTabID
        guard let idx = tabIndex(for: resolvedID),
              (!sqlTabs[idx].pendingEdits.isEmpty || !sqlTabs[idx].pendingInserts.isEmpty)
        else {
            Task { await proceed() }
            return
        }
        let editCount = sqlTabs[idx].pendingEdits.count
        let insertCount = sqlTabs[idx].pendingInserts.count
        var parts: [String] = []
        if editCount > 0 { parts.append("\(editCount) 处单元格修改") }
        if insertCount > 0 { parts.append("\(insertCount) 条待插入行") }
        let targetID = sqlTabs[idx].id
        pendingGridDiscardPrompt = PendingGridDiscardPrompt(
            actionName: actionName,
            message: "当前标签页有 \(parts.joined(separator: "、")) 尚未保存，\(actionName)将会丢弃这些修改，确认继续吗？",
            onDiscard: { [weak self] in
                guard let self else { return }
                if let currentIdx = self.tabIndex(for: targetID) {
                    self.sqlTabs[currentIdx].pendingEdits = [:]
                    self.sqlTabs[currentIdx].pendingInserts = []
                }
                await proceed()
            }
        )
    }

    func closeTab(_ tabID: UUID, forceDiscard: Bool = false) {
        guard let idx = sqlTabs.firstIndex(where: { $0.id == tabID }) else { return }
        if !forceDiscard && (!sqlTabs[idx].pendingEdits.isEmpty || !sqlTabs[idx].pendingInserts.isEmpty) {
            guardPendingGridChanges(tabID: tabID, actionName: "关闭标签页") { [weak self] in
                self?.closeTab(tabID, forceDiscard: true)
            }
            return
        }
        if runningQueriesByTab[tabID] != nil {
            cancelActiveQuery(tabID: tabID)
        }
        let hadTx = sqlTabs[idx].hasOpenTransaction || sqlTabs[idx].manualTransactionMode
        sqlTabs.remove(at: idx)
        if hadTx {
            let sid = tabID.uuidString
            Task { await backend.closeTransactionSession(sessionId: sid) }
        }
        persistSessionTabs()
        if activeTabID == tabID {
            let nextIdx = min(idx, sqlTabs.count - 1)
            activeTabID = nextIdx >= 0 ? sqlTabs[nextIdx].id : nil
            if let tab = activeTab {
                selectedProfileID = tab.connectionID
                selectedDatabase = tab.database
                selectedSchema = tab.schema
                selectedTable = tab.tableName
                errorMessage = tab.errorMessage
                statusMessage = tab.statusMessage
            } else {
                selectedTable = nil
                if activeDesignerID == nil {
                    if let connID = selectedProfileID, connectedIDs.contains(connID) {
                        if let db = selectedDatabase,
                           openedDatabaseKeys.contains(databaseKey(connectionID: connID, database: db)) {
                            showingObjectBrowser = true
                        } else {
                            selectedDatabase = nil
                            selectedSchema = nil
                            showingObjectBrowser = false
                        }
                    } else {
                        selectedProfileID = nil
                        selectedDatabase = nil
                        selectedSchema = nil
                        showingObjectBrowser = false
                    }
                }
            }
        }
    }

    func togglePinTab(_ tabID: UUID) {
        guard let idx = sqlTabs.firstIndex(where: { $0.id == tabID }) else { return }
        sqlTabs[idx].isPinned.toggle()
        let isNowPinned = sqlTabs[idx].isPinned
        let pinned = sqlTabs.filter(\.isPinned)
        let unpinned = sqlTabs.filter { !$0.isPinned }
        sqlTabs = pinned + unpinned
        statusMessage = isNowPinned ? "已固定标签页「\(sqlTabs.first(where: { $0.id == tabID })?.title ?? "")」" : "已取消固定标签页"
        persistSessionTabs()
    }

    func moveTab(fromID sourceID: UUID, toID targetID: UUID) {
        guard sourceID != targetID,
              let fromIdx = sqlTabs.firstIndex(where: { $0.id == sourceID }),
              let toIdx = sqlTabs.firstIndex(where: { $0.id == targetID })
        else { return }
        // Only reorder within the same pinned/unpinned group so pinned tabs always stay on the left
        guard sqlTabs[fromIdx].isPinned == sqlTabs[toIdx].isPinned else { return }
        let moved = sqlTabs.remove(at: fromIdx)
        sqlTabs.insert(moved, at: toIdx)
        persistSessionTabs()
    }

    func duplicateTab(_ tabID: UUID) {
        guard let source = sqlTabs.first(where: { $0.id == tabID }) else { return }
        let newTab = SQLWorkspaceTab(
            title: "\(source.title) 副本",
            connectionID: source.connectionID,
            database: source.database,
            schema: source.schema,
            tableName: nil,
            sqlText: source.sqlText,
            statusMessage: "已复制标签页"
        )
        if let idx = sqlTabs.firstIndex(where: { $0.id == tabID }) {
            let insertAt = min(idx + 1, sqlTabs.count)
            // Keep unpinned duplicate after all pinned tabs
            let firstUnpinned = sqlTabs.firstIndex(where: { !$0.isPinned }) ?? sqlTabs.count
            sqlTabs.insert(newTab, at: max(insertAt, firstUnpinned))
        } else {
            sqlTabs.append(newTab)
        }
        activeTabID = newTab.id
        activeDesignerID = nil
        showingObjectBrowser = false
        persistSessionTabs()
    }

    func closeOtherTabs(keeping tabID: UUID) {
        let targets = sqlTabs.filter { $0.id != tabID && !$0.isPinned }
        closeTabsBatch(targets, preferredActiveID: tabID)
    }

    func closeTabsToRight(of tabID: UUID) {
        guard let idx = sqlTabs.firstIndex(where: { $0.id == tabID }) else { return }
        let targets = Array(sqlTabs.suffix(from: idx + 1)).filter { !$0.isPinned }
        closeTabsBatch(targets, preferredActiveID: tabID)
    }

    func closeAllUnpinnedTabs() {
        let targets = sqlTabs.filter { !$0.isPinned }
        closeTabsBatch(targets, preferredActiveID: nil)
    }

    private func closeTabsBatch(_ targets: [SQLWorkspaceTab], preferredActiveID: UUID?) {
        guard !targets.isEmpty else { return }
        let dirtyTargets = targets.filter { !$0.pendingEdits.isEmpty || !$0.pendingInserts.isEmpty }
        let performClose: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            let targetIDs = Set(targets.map(\.id))
            for tab in targets {
                if self.runningQueriesByTab[tab.id] != nil {
                    self.cancelActiveQuery(tabID: tab.id)
                }
                if tab.hasOpenTransaction || tab.manualTransactionMode {
                    let sid = tab.id.uuidString
                    Task { await self.backend.closeTransactionSession(sessionId: sid) }
                }
            }
            self.sqlTabs.removeAll { targetIDs.contains($0.id) }
            self.persistSessionTabs()
            if let activeID = self.activeTabID, !self.sqlTabs.contains(where: { $0.id == activeID }) {
                if let preferred = preferredActiveID, self.sqlTabs.contains(where: { $0.id == preferred }) {
                    self.activeTabID = preferred
                } else {
                    self.activeTabID = self.sqlTabs.first?.id
                }
                if let tab = self.activeTab {
                    self.selectedProfileID = tab.connectionID
                    self.selectedDatabase = tab.database
                    self.selectedSchema = tab.schema
                    self.selectedTable = tab.tableName
                    self.errorMessage = tab.errorMessage
                    self.statusMessage = tab.statusMessage
                } else {
                    self.selectedTable = nil
                }
            }
        }

        if dirtyTargets.isEmpty {
            performClose()
        } else {
            let names = dirtyTargets.prefix(3).map(\.title).joined(separator: "、")
            let suffix = dirtyTargets.count > 3 ? " 等 \(dirtyTargets.count) 个标签页" : ""
            pendingGridDiscardPrompt = PendingGridDiscardPrompt(
                actionName: "批量关闭标签页",
                message: "「\(names)」\(suffix)存在未提交的表格修改。放弃这些修改并继续关闭吗？",
                onDiscard: {
                    performClose()
                }
            )
        }
    }

    func selectTable(connectionID: String, database: String, schema: String? = nil, tableName: String) async {
        let effectiveSchema = isPostgreSQL(connectionID: connectionID)
            ? ((schema?.isEmpty == false) ? schema : (selectedSchema ?? "public"))
            : nil

        selectedProfileID = connectionID
        selectedDatabase = database
        selectedSchema = effectiveSchema
        selectedTable = tableName

        if let existing = sqlTabs.first(where: {
            $0.connectionID == connectionID
                && $0.database == database
                && $0.schema == effectiveSchema
                && $0.tableName == tableName
        }) {
            await selectTab(existing.id)
            return
        }

        let target = qualifiedTableTarget(
            connectionID: connectionID,
            database: database,
            schema: effectiveSchema,
            tableName: tableName
        )
        let defaultPageSize = max(50, preferences.defaultPageSize)
        let quotedSQL = "SELECT *\nFROM \(target)\nLIMIT \(defaultPageSize);"

        let tab = SQLWorkspaceTab(
            title: tableName,
            connectionID: connectionID,
            database: database,
            schema: effectiveSchema,
            tableName: tableName,
            sqlText: quotedSQL,
            pageSize: defaultPageSize
        )
        sqlTabs.append(tab)
        activeTabID = tab.id
        activeDesignerID = nil
        showingObjectBrowser = false

        let tabID = tab.id
        do {
            let loadedCols = try await backend.getColumns(
                connectionId: connectionID,
                database: database,
                schema: effectiveSchema,
                table: tableName
            )
            if let idx = tabIndex(for: tabID) {
                sqlTabs[idx].columns = loadedCols
                if shouldSelectPGCTID(connectionID: connectionID, database: database, schema: effectiveSchema, tableName: tableName, columns: loadedCols) {
                    sqlTabs[idx].sqlText = "SELECT ctid::text AS \"__dbx_ctid\", *\nFROM \(target)\nLIMIT \(defaultPageSize);"
                }
            }
            cacheTableColumns(loadedCols, forKey: tableCacheKey(connectionID: connectionID, database: database, schema: effectiveSchema, table: tableName))
        } catch {
            errorMessage = formatError(error)
        }

        await runCurrentSQL(bypassSafetyCheck: true, targetTabID: tabID)
        await fetchCurrentTableRowCount(tabID: tabID)
        await loadCurrentTabIndexesAndDDL(tabID: tabID)
    }

    /// 新开目标表标签页并自动带上 `WHERE <columnName> = <value>` 筛选（用于外键一键跳转与右键关联查表）
    func openTableWithFilter(
        connectionID: String,
        database: String,
        schema: String? = nil,
        tableName: String,
        columnName: String,
        value: String
    ) async {
        let isPG = isPostgreSQL(connectionID: connectionID)
        let effectiveSchema = isPG
            ? ((schema?.isEmpty == false) ? schema : (selectedSchema ?? "public"))
            : nil

        selectedProfileID = connectionID
        selectedDatabase = database
        selectedSchema = effectiveSchema
        selectedTable = tableName

        let quotedCol = quoteIdent(columnName, isPG: isPG)
        let literal = SQLBuilder.sqlLiteral(value, isPG: isPG)
        let whereClause = "\(quotedCol) = \(literal)"

        let target = qualifiedTableTarget(
            connectionID: connectionID,
            database: database,
            schema: effectiveSchema,
            tableName: tableName
        )
        let defaultPageSize = max(50, preferences.defaultPageSize)
        let shortVal = value.count > 16 ? String(value.prefix(14)) + "…" : value
        let tabTitle = "\(tableName) (\(columnName)=\(shortVal))"

        let tab = SQLWorkspaceTab(
            title: tabTitle,
            connectionID: connectionID,
            database: database,
            schema: effectiveSchema,
            tableName: tableName,
            sqlText: "SELECT *\nFROM \(target)\nWHERE \(whereClause)\nLIMIT \(defaultPageSize);",
            pageSize: defaultPageSize,
            filterWhere: whereClause
        )
        tab.showVisualFilterBar = true
        tab.filterRules = [TableFilterRule(column: columnName, op: .equals, value: value)]

        sqlTabs.append(tab)
        activeTabID = tab.id
        activeDesignerID = nil
        showingObjectBrowser = false

        let tabID = tab.id
        do {
            let loadedCols = try await backend.getColumns(
                connectionId: connectionID,
                database: database,
                schema: effectiveSchema,
                table: tableName
            )
            if let idx = tabIndex(for: tabID) {
                sqlTabs[idx].columns = loadedCols
                if shouldSelectPGCTID(
                    connectionID: connectionID,
                    database: database,
                    schema: effectiveSchema,
                    tableName: tableName,
                    columns: loadedCols
                ) {
                    sqlTabs[idx].sqlText = "SELECT ctid::text AS \"__dbx_ctid\", *\nFROM \(target)\nWHERE \(whereClause)\nLIMIT \(defaultPageSize);"
                }
            }
            cacheTableColumns(
                loadedCols,
                forKey: tableCacheKey(connectionID: connectionID, database: database, schema: effectiveSchema, table: tableName)
            )
        } catch {
            errorMessage = formatError(error)
        }

        statusMessage = "已跳转到 \(tableName) · WHERE \(whereClause)"
        await runCurrentSQL(bypassSafetyCheck: true, targetTabID: tabID)
        await fetchCurrentTableRowCount(tabID: tabID)
        await loadCurrentTabIndexesAndDDL(tabID: tabID)
    }

    private func shouldSelectPGCTID(
        connectionID: String,
        database: String,
        schema: String?,
        tableName: String,
        columns: [ColumnMetadata]
    ) -> Bool {
        guard isPostgreSQL(connectionID: connectionID) else { return false }
        guard !columns.contains(where: \.isPrimaryKey) else { return false }
        let scopeKey = objectCacheKey(connectionID: connectionID, database: database, schema: schema)
        if objectsByDatabase[scopeKey]?.first(where: { $0.name == tableName })?.kind == .view {
            return false
        }
        return true
    }

    // MARK: - 表分页、排序、筛选与刷新

    func rebuildTableSQLAndRun() async {
        guard let idx = activeTabIndex,
              let db = sqlTabs[idx].database,
              let table = sqlTabs[idx].tableName
        else { return }

        let tabID = sqlTabs[idx].id
        let connID = sqlTabs[idx].connectionID
        let schema = sqlTabs[idx].schema
        let isPG = isPostgreSQL(connectionID: connID)
        let target = qualifiedTableTarget(connectionID: connID, database: db, schema: schema, tableName: table)

        let whereTrimmed = sqlTabs[idx].filterWhere.trimmingCharacters(in: .whitespacesAndNewlines)
        let wherePart = whereTrimmed.isEmpty ? "" : "\nWHERE \(whereTrimmed)"

        let orderPart: String
        if let sortCol = sqlTabs[idx].sortColumn, !sortCol.isEmpty {
            let dir = sqlTabs[idx].sortAscending ? "ASC" : "DESC"
            orderPart = "\nORDER BY \(quoteIdent(sortCol, isPG: isPG)) \(dir)"
        } else {
            orderPart = ""
        }

        let limit = sqlTabs[idx].pageSize
        let offset = sqlTabs[idx].pageIndex * limit
        let offsetPart = offset > 0 ? " OFFSET \(offset)" : ""
        let selectList = shouldSelectPGCTID(
            connectionID: connID,
            database: db,
            schema: schema,
            tableName: table,
            columns: sqlTabs[idx].columns
        ) ? "ctid::text AS \"__dbx_ctid\", *" : "*"

        sqlTabs[idx].sqlText = "SELECT \(selectList)\nFROM \(target)\(wherePart)\(orderPart)\nLIMIT \(limit)\(offsetPart);"
        await runCurrentSQL(bypassSafetyCheck: true, targetTabID: tabID)
        await fetchCurrentTableRowCount(tabID: tabID)
    }

    func fetchCurrentTableRowCount(tabID: UUID? = nil) async {
        let targetTabID = tabID ?? activeTabID
        guard let idx = tabIndex(for: targetTabID),
              let db = sqlTabs[idx].database,
              let table = sqlTabs[idx].tableName
        else { return }
        let resolvedTabID = sqlTabs[idx].id
        let connID = sqlTabs[idx].connectionID
        let schema = sqlTabs[idx].schema
        let target = qualifiedTableTarget(connectionID: connID, database: db, schema: schema, tableName: table)
        let whereTrimmed = sqlTabs[idx].filterWhere.trimmingCharacters(in: .whitespacesAndNewlines)
        let wherePart = whereTrimmed.isEmpty ? "" : " WHERE \(whereTrimmed)"
        let countSQL = "SELECT COUNT(*) AS total FROM \(target)\(wherePart);"
        if let res = try? await backend.executeSQL(connectionId: connID, sql: countSQL, database: db, schema: schema),
           let raw = res.rows.first?.first ?? nil,
           let count = Int64(raw) {
            if let currentIdx = tabIndex(for: resolvedTabID) {
                sqlTabs[currentIdx].totalRowCount = count
            }
        }
    }

    func toggleSort(column: String) async {
        guard let idx = activeTabIndex, sqlTabs[idx].tableName != nil else { return }
        if !sqlTabs[idx].pendingEdits.isEmpty || !sqlTabs[idx].pendingInserts.isEmpty {
            let targetID = sqlTabs[idx].id
            guardPendingGridChanges(tabID: targetID, actionName: "切换排序") { [weak self] in
                await self?.toggleSort(column: column)
            }
            return
        }
        if sqlTabs[idx].sortColumn == column {
            if sqlTabs[idx].sortAscending {
                sqlTabs[idx].sortAscending = false
            } else {
                sqlTabs[idx].sortColumn = nil
                sqlTabs[idx].sortAscending = true
            }
        } else {
            sqlTabs[idx].sortColumn = column
            sqlTabs[idx].sortAscending = true
        }
        sqlTabs[idx].pageIndex = 0
        await rebuildTableSQLAndRun()
    }

    func refreshCurrentTableData() async {
        if let idx = activeTabIndex,
           (!sqlTabs[idx].pendingEdits.isEmpty || !sqlTabs[idx].pendingInserts.isEmpty) {
            let targetID = sqlTabs[idx].id
            guardPendingGridChanges(tabID: targetID, actionName: "刷新数据") { [weak self] in
                await self?.rebuildTableSQLAndRun()
            }
            return
        }
        await rebuildTableSQLAndRun()
    }

    func nextPage() async {
        guard let idx = activeTabIndex else { return }
        if !sqlTabs[idx].pendingEdits.isEmpty || !sqlTabs[idx].pendingInserts.isEmpty {
            let targetID = sqlTabs[idx].id
            guardPendingGridChanges(tabID: targetID, actionName: "翻到下一页") { [weak self] in
                await self?.nextPage()
            }
            return
        }
        sqlTabs[idx].pageIndex += 1
        await rebuildTableSQLAndRun()
    }

    func prevPage() async {
        guard let idx = activeTabIndex, sqlTabs[idx].pageIndex > 0 else { return }
        if !sqlTabs[idx].pendingEdits.isEmpty || !sqlTabs[idx].pendingInserts.isEmpty {
            let targetID = sqlTabs[idx].id
            guardPendingGridChanges(tabID: targetID, actionName: "翻到上一页") { [weak self] in
                await self?.prevPage()
            }
            return
        }
        sqlTabs[idx].pageIndex -= 1
        await rebuildTableSQLAndRun()
    }

    func setPageSize(_ size: Int) async {
        guard let idx = activeTabIndex else { return }
        if !sqlTabs[idx].pendingEdits.isEmpty || !sqlTabs[idx].pendingInserts.isEmpty {
            let targetID = sqlTabs[idx].id
            guardPendingGridChanges(tabID: targetID, actionName: "调整分页大小") { [weak self] in
                await self?.setPageSize(size)
            }
            return
        }
        sqlTabs[idx].pageSize = size
        sqlTabs[idx].pageIndex = 0
        await rebuildTableSQLAndRun()
    }

    func applyTableFilter(_ whereExpr: String) async {
        guard let idx = activeTabIndex else { return }
        if !sqlTabs[idx].pendingEdits.isEmpty || !sqlTabs[idx].pendingInserts.isEmpty {
            let targetID = sqlTabs[idx].id
            guardPendingGridChanges(tabID: targetID, actionName: "应用筛选条件") { [weak self] in
                await self?.applyTableFilter(whereExpr)
            }
            return
        }
        sqlTabs[idx].filterWhere = whereExpr
        sqlTabs[idx].pageIndex = 0
        await rebuildTableSQLAndRun()
    }

    func switchTableViewMode(_ mode: TableTabMode) async {
        guard let idx = activeTabIndex else { return }
        let tabID = sqlTabs[idx].id
        sqlTabs[idx].viewMode = mode
        if (mode == .structure && sqlTabs[idx].columns.isEmpty)
            || (mode == .ddl && sqlTabs[idx].tableDDL.isEmpty) {
            await loadCurrentTabIndexesAndDDL(tabID: tabID)
        }
    }

    func loadCurrentTabIndexesAndDDL(tabID: UUID? = nil) async {
        let targetTabID = tabID ?? activeTabID
        guard let idx = tabIndex(for: targetTabID),
              let db = sqlTabs[idx].database,
              let table = sqlTabs[idx].tableName
        else { return }
        let resolvedTabID = sqlTabs[idx].id
        let connID = sqlTabs[idx].connectionID
        let schema = sqlTabs[idx].schema

        do {
            async let cols = backend.getColumns(connectionId: connID, database: db, schema: schema, table: table)
            async let idxs = backend.listTableIndexes(connectionId: connID, database: db, schema: schema, table: table)
            async let ddl = backend.getTableDDL(connectionId: connID, database: db, schema: schema, table: table)
            async let fks = backend.listTableForeignKeys(connectionId: connID, database: db, schema: schema, table: table)
            let loadedCols = try await cols
            let loadedIdxs = try await idxs
            let loadedDDL = try await ddl
            let loadedFks = (try? await fks) ?? []
            if let currentIdx = tabIndex(for: resolvedTabID) {
                sqlTabs[currentIdx].columns = loadedCols
                sqlTabs[currentIdx].indexes = loadedIdxs
                sqlTabs[currentIdx].foreignKeys = loadedFks
                sqlTabs[currentIdx].tableDDL = loadedDDL
            }
            cacheTableColumns(loadedCols, forKey: tableCacheKey(connectionID: connID, database: db, schema: schema, table: table))
        } catch {
            errorMessage = formatError(error)
        }
    }

    func refreshCurrentTableStructure() async {
        await loadCurrentTabIndexesAndDDL()
        statusMessage = "已刷新表结构与索引"
    }

    // MARK: - 编辑器连接 / 数据库 / Schema 切换 & 多结果集切换

    func switchTabConnection(tabID: UUID, toConnectionID: String) async {
        guard sqlTabs.contains(where: { $0.id == tabID }),
              let targetProfile = profile(for: toConnectionID),
              targetProfile.engine.isSQL
        else { return }

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            if !connectedIDs.contains(toConnectionID) {
                let password = KeychainService.loadPassword(account: targetProfile.id)
                let sshPass = KeychainService.loadPassword(account: "\(targetProfile.id)::ssh")
                let sshPhrase = KeychainService.loadPassword(account: "\(targetProfile.id)::ssh_passphrase")
                _ = try await backend.connect(
                    profile: targetProfile,
                    password: password,
                    sshPassword: sshPass.isEmpty ? nil : sshPass,
                    sshPassphrase: sshPhrase.isEmpty ? nil : sshPhrase
                )
                connectedIDs.insert(toConnectionID)
            }

            if (databasesByConnection[toConnectionID] ?? []).isEmpty {
                let dbs = try await backend.listDatabases(connectionId: toConnectionID)
                databasesByConnection[toConnectionID] = dbs
            }

            guard let idxAfterConnect = sqlTabs.firstIndex(where: { $0.id == tabID }) else { return }
            if sqlTabs[idxAfterConnect].hasOpenTransaction || sqlTabs[idxAfterConnect].manualTransactionMode {
                sqlTabs[idxAfterConnect].hasOpenTransaction = false
                sqlTabs[idxAfterConnect].manualTransactionMode = false
                await backend.closeTransactionSession(sessionId: tabID.uuidString)
            }
            guard let idxReady = sqlTabs.firstIndex(where: { $0.id == tabID }) else { return }
            sqlTabs[idxReady].connectionID = toConnectionID
            sqlTabs[idxReady].database = nil
            sqlTabs[idxReady].schema = nil

            if activeTabID == tabID {
                selectedProfileID = toConnectionID
                selectedDatabase = nil
                selectedSchema = nil
            }

            let dbs = databasesByConnection[toConnectionID] ?? []
            let defDB = targetProfile.database.trimmingCharacters(in: .whitespacesAndNewlines)
            if !defDB.isEmpty, dbs.contains(where: { $0.name == defDB }) {
                await switchTabDatabase(tabID: tabID, toDatabase: defDB)
            } else {
                statusMessage = "已切换连接至「\(targetProfile.name)」，请选择数据库"
            }
            persistSessionTabs()
        } catch {
            if let prompt = extractSSHHostKeyPrompt(from: error) {
                pendingSSHHostKeyPrompt = prompt
                pendingSSHHostKeyRetry = { [weak self] in
                    await self?.switchTabConnection(tabID: tabID, toConnectionID: toConnectionID)
                }
                statusMessage = "等待确认 SSH 主机指纹"
                return
            }
            let formatted = formatError(error)
            errorMessage = formatted
            statusMessage = "切换连接失败"
        }
    }

    func switchTabDatabase(tabID: UUID, toDatabase: String) async {
        guard let idx = sqlTabs.firstIndex(where: { $0.id == tabID }) else { return }
        if sqlTabs[idx].hasOpenTransaction || sqlTabs[idx].manualTransactionMode {
            sqlTabs[idx].hasOpenTransaction = false
            sqlTabs[idx].manualTransactionMode = false
            await backend.closeTransactionSession(sessionId: tabID.uuidString)
        }
        guard let idx = sqlTabs.firstIndex(where: { $0.id == tabID }) else { return }
        let connID = sqlTabs[idx].connectionID
        sqlTabs[idx].database = toDatabase

        if isPostgreSQL(connectionID: connID) {
            await loadDatabaseSchemas(connectionID: connID, database: toDatabase)
            let schs = schemasByDatabase[databaseKey(connectionID: connID, database: toDatabase)] ?? []
            let nextSchema = schs.contains("public") ? "public" : (schs.first ?? "public")
            if let currentIdx = sqlTabs.firstIndex(where: { $0.id == tabID }) {
                sqlTabs[currentIdx].schema = nextSchema
            }
            await loadDatabaseObjects(connectionID: connID, database: toDatabase, schema: nextSchema)
            if activeTabID == tabID {
                selectedProfileID = connID
                selectedDatabase = toDatabase
                selectedSchema = nextSchema
            }
            statusMessage = "已切换上下文至 \(toDatabase).\(nextSchema)"
        } else {
            sqlTabs[idx].schema = nil
            await loadDatabaseObjects(connectionID: connID, database: toDatabase, schema: nil)
            if activeTabID == tabID {
                selectedProfileID = connID
                selectedDatabase = toDatabase
                selectedSchema = nil
            }
            statusMessage = "已切换数据库至 \(toDatabase)"
        }
        persistSessionTabs()
    }

    func switchTabSchema(tabID: UUID, toSchema: String) async {
        guard let idx = sqlTabs.firstIndex(where: { $0.id == tabID }),
              let db = sqlTabs[idx].database
        else { return }
        let connID = sqlTabs[idx].connectionID
        sqlTabs[idx].schema = toSchema
        await loadDatabaseObjects(connectionID: connID, database: db, schema: toSchema)
        if activeTabID == tabID {
            selectedProfileID = connID
            selectedDatabase = db
            selectedSchema = toSchema
        }
        statusMessage = "已切换 Schema 至 \(db).\(toSchema)"
        persistSessionTabs()
    }

    func selectResultSet(index: Int, forceDiscard: Bool = false) {
        guard let idx = activeTabIndex,
              index >= 0,
              index < sqlTabs[idx].resultSets.count
        else { return }
        if !forceDiscard && (!sqlTabs[idx].pendingEdits.isEmpty || !sqlTabs[idx].pendingInserts.isEmpty) {
            let targetID = sqlTabs[idx].id
            guardPendingGridChanges(tabID: targetID, actionName: "切换结果集") { [weak self] in
                self?.selectResultSet(index: index, forceDiscard: true)
            }
            return
        }
        sqlTabs[idx].showingMessages = false
        sqlTabs[idx].activePinnedResultID = nil
        sqlTabs[idx].activeResultIndex = index
        let selected = sqlTabs[idx].resultSets[index]
        sqlTabs[idx].result = selected.result
        sqlTabs[idx].lastResultSQL = selected.sql
        sqlTabs[idx].selectedRowIndex = selected.result.rows.isEmpty ? nil : 0
        sqlTabs[idx].pendingEdits = [:]
        sqlTabs[idx].pendingInserts = []
        if sqlTabs[idx].tableName == nil {
            let tabID = sqlTabs[idx].id
            let connID = sqlTabs[idx].connectionID
            let db = sqlTabs[idx].database
            let schema = sqlTabs[idx].schema
            Task {
                await resolveInferredEditableTable(
                    tabID: tabID,
                    sql: selected.sql,
                    connectionID: connID,
                    defaultDatabase: db,
                    defaultSchema: schema
                )
            }
        }
    }

    func pinCurrentResult(for tabID: UUID? = nil) {
        let resolvedID = tabID ?? activeTabID
        guard let idx = tabIndex(for: resolvedID),
              let current = sqlTabs[idx].result,
              !current.columns.isEmpty
        else { return }

        let nextNumber = sqlTabs[idx].pinnedResults.count + 1
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let timeLabel = formatter.string(from: Date())
        let baseName = sqlTabs[idx].effectiveEditableTableName ?? "结果"
        let pin = PinnedQueryResult(
            title: "Pin #\(nextNumber) · \(baseName) (\(timeLabel))",
            sql: sqlTabs[idx].lastResultSQL ?? sqlTabs[idx].sqlText,
            pinnedAt: Date(),
            result: current
        )
        sqlTabs[idx].pinnedResults.append(pin)
        if sqlTabs[idx].pinnedResults.count > 10 {
            sqlTabs[idx].pinnedResults.removeFirst()
        }
        statusMessage = "已固定结果快照：\(pin.title)（\(current.rows.count) 行）"
    }

    func selectPinnedResult(id: UUID, for tabID: UUID? = nil) {
        let resolvedID = tabID ?? activeTabID
        guard let idx = tabIndex(for: resolvedID),
              sqlTabs[idx].pinnedResults.contains(where: { $0.id == id })
        else { return }
        sqlTabs[idx].showingMessages = false
        sqlTabs[idx].activePinnedResultID = id
    }

    func unpinResult(id: UUID, for tabID: UUID? = nil) {
        let resolvedID = tabID ?? activeTabID
        guard let idx = tabIndex(for: resolvedID) else { return }
        sqlTabs[idx].pinnedResults.removeAll { $0.id == id }
        if sqlTabs[idx].activePinnedResultID == id {
            sqlTabs[idx].activePinnedResultID = nil
        }
    }

    func selectLiveResult(for tabID: UUID? = nil) {
        let resolvedID = tabID ?? activeTabID
        guard let idx = tabIndex(for: resolvedID) else { return }
        sqlTabs[idx].showingMessages = false
        sqlTabs[idx].activePinnedResultID = nil
    }

    /// 识别简单单表 SELECT（无 JOIN / UNION / GROUP BY / DISTINCT / 子查询），用于允许 SQL 查询结果直接编辑。
    private static let singleTableSelectRegex = try? NSRegularExpression(
        pattern: #"(?is)^SELECT\b.*?\bFROM\s+(?:(`[^`]+`|"[^"]+"|[A-Za-z0-9_]+)\.)?(`[^`]+`|"[^"]+"|[A-Za-z0-9_]+)(?:\s+(?:AS\s+)?(?:`[^`]+`|"[^"]+"|[A-Za-z0-9_]+))?(?:\s+(?:WHERE|ORDER|LIMIT|OFFSET|FOR|FETCH|LOCK)\b|\s*;?\s*$)"#
    )
    private static let nonEditableSelectClauseRegex = try? NSRegularExpression(
        pattern: #"(?i)(?:\b(?:JOIN|UNION|INTERSECT|EXCEPT|GROUP\s+BY|HAVING|DISTINCT)\b|\b(?:COUNT|SUM|AVG|MIN|MAX|GROUP_CONCAT|STRING_AGG|ARRAY_AGG|JSON_AGG|JSONB_AGG|BOOL_AND|BOOL_OR|BIT_AND|BIT_OR)\s*\(|\bOVER\s*\()"#
    )
    private static let stringLiteralMaskRegex = try? NSRegularExpression(
        pattern: #"'(?:''|[^'])*'"#
    )

    func inferSingleTableTarget(
        from rawSQL: String,
        defaultDatabase: String?,
        defaultSchema: String?,
        isPG: Bool
    ) -> (database: String?, schema: String?, tableName: String)? {
        var sql = rawSQL.trimmingCharacters(in: .whitespacesAndNewlines)
        while true {
            if sql.hasPrefix("--") || (!isPG && sql.hasPrefix("#")) {
                if let nl = sql.firstIndex(of: "\n") {
                    sql = String(sql[sql.index(after: nl)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    continue
                }
                return nil
            }
            if sql.hasPrefix("/*"), let endRange = sql.range(of: "*/") {
                sql = String(sql[endRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                continue
            }
            break
        }
        guard sql.uppercased().hasPrefix("SELECT") else { return nil }

        let masked: String
        if let maskRegex = Self.stringLiteralMaskRegex {
            let fullRange = NSRange(location: 0, length: (sql as NSString).length)
            masked = maskRegex.stringByReplacingMatches(in: sql, range: fullRange, withTemplate: "''")
        } else {
            masked = sql
        }

        let nsMasked = masked as NSString
        let fullRange = NSRange(location: 0, length: nsMasked.length)
        if let badRegex = Self.nonEditableSelectClauseRegex,
           badRegex.firstMatch(in: masked, range: fullRange) != nil {
            return nil
        }

        guard let regex = Self.singleTableSelectRegex,
              let match = regex.firstMatch(in: masked, range: fullRange),
              match.numberOfRanges >= 3,
              match.range(at: 2).location != NSNotFound
        else { return nil }

        let trimQuotes = CharacterSet(charactersIn: "`\"")
        let rawTable = nsMasked.substring(with: match.range(at: 2)).trimmingCharacters(in: trimQuotes)
        guard !rawTable.isEmpty else { return nil }

        let qualifier: String? = match.range(at: 1).location != NSNotFound
            ? nsMasked.substring(with: match.range(at: 1)).trimmingCharacters(in: trimQuotes)
            : nil

        if isPG {
            return (database: defaultDatabase, schema: qualifier ?? defaultSchema ?? "public", tableName: rawTable)
        } else {
            return (database: qualifier ?? defaultDatabase, schema: nil, tableName: rawTable)
        }
    }

    func resolveInferredEditableTable(
        tabID: UUID,
        sql: String,
        connectionID: String,
        defaultDatabase: String?,
        defaultSchema: String?
    ) async {
        let isPG = isPostgreSQL(connectionID: connectionID)
        guard let inferred = inferSingleTableTarget(
            from: sql,
            defaultDatabase: defaultDatabase,
            defaultSchema: defaultSchema,
            isPG: isPG
        ), let targetDB = inferred.database, !targetDB.isEmpty else {
            if let idx = tabIndex(for: tabID), sqlTabs[idx].tableName == nil {
                sqlTabs[idx].inferredTableName = nil
                sqlTabs[idx].inferredDatabase = nil
                sqlTabs[idx].inferredSchema = nil
            }
            return
        }

        let cacheKey = tableCacheKey(
            connectionID: connectionID,
            database: targetDB,
            schema: inferred.schema,
            table: inferred.tableName
        )
        let cols: [ColumnMetadata]
        if let cached = columnsByTable[cacheKey], !cached.isEmpty {
            cols = cached
        } else if let loaded = try? await backend.getColumns(
            connectionId: connectionID,
            database: targetDB,
            schema: inferred.schema,
            table: inferred.tableName
        ), !loaded.isEmpty {
            cacheTableColumns(loaded, forKey: cacheKey)
            cols = loaded
        } else {
            if let idx = tabIndex(for: tabID), sqlTabs[idx].tableName == nil {
                sqlTabs[idx].inferredTableName = nil
                sqlTabs[idx].inferredDatabase = nil
                sqlTabs[idx].inferredSchema = nil
            }
            return
        }

        if let idx = tabIndex(for: tabID),
           sqlTabs[idx].tableName == nil,
           sqlTabs[idx].connectionID == connectionID,
           sqlTabs[idx].lastResultSQL == sql {
            sqlTabs[idx].inferredTableName = inferred.tableName
            sqlTabs[idx].inferredDatabase = targetDB
            sqlTabs[idx].inferredSchema = inferred.schema
            sqlTabs[idx].columns = cols
        }
    }

    func clearExecutionLogs() {
        guard let idx = activeTabIndex else { return }
        sqlTabs[idx].executionLogs = []
    }

    private func appendExecutionLog(_ entry: QueryLogEntry, toTabAt idx: Int) {
        sqlTabs[idx].executionLogs.append(entry)
        let maxLogs = 200
        if sqlTabs[idx].executionLogs.count > maxLogs {
            sqlTabs[idx].executionLogs.removeFirst(sqlTabs[idx].executionLogs.count - maxLogs)
        }
    }

    // MARK: - 只读保护检测、查询中止与手动事务控制

    func isWriteSQL(_ sql: String, engine: DatabaseEngine? = nil) -> Bool {
        let resolvedEngine: DatabaseEngine = {
            if let engine { return engine }
            if let connID = activeTab?.connectionID ?? selectedProfileID {
                return self.engine(for: connID)
            }
            return .mysql
        }()
        return backend.isWriteSQL(engine: resolvedEngine, sql: sql)
    }

    func cancelActiveQuery(tabID: UUID? = nil) {
        let queryKey = tabID ?? activeTabID ?? runningQueriesByTab.keys.first
        guard let queryKey, let running = runningQueriesByTab.removeValue(forKey: queryKey) else {
            return
        }
        endBusy(running.busyToken)
        running.task?.cancel()
        let prevQueryID = running.queryID
        Task { await backend.cancelQuery(queryId: prevQueryID) }
        if let idx = tabIndex(for: queryKey) {
            let wasTx = sqlTabs[idx].manualTransactionMode && sqlTabs[idx].hasOpenTransaction
            let sessionID = sqlTabs[idx].id.uuidString
            if wasTx {
                sqlTabs[idx].hasOpenTransaction = false
                sqlTabs[idx].manualTransactionMode = false
                Task { await backend.closeTransactionSession(sessionId: sessionID) }
            }
            sqlTabs[idx].statusMessage = wasTx ? "查询已取消（事务会话已自动断开并回滚）" : "查询已取消"
            appendExecutionLog(
                QueryLogEntry(
                    timestamp: Date(),
                    sql: "CANCEL",
                    succeeded: false,
                    durationMs: 0,
                    affectedRows: 0,
                    rowCount: 0,
                    message: wasTx ? "用户手动中止了查询，独占事务会话已断开并回滚" : "用户手动中止了查询执行"
                ),
                toTabAt: idx
            )
        }
        statusMessage = "查询已中止"
    }

    func toggleTransactionMode() async {
        guard let idx = activeTabIndex else { return }
        let targetTabID = sqlTabs[idx].id
        let sessionID = targetTabID.uuidString
        let connID = sqlTabs[idx].connectionID
        let db = sqlTabs[idx].database
        let schema = sqlTabs[idx].schema
        if isReadOnlyConnection(connID) {
            errorMessage = "当前连接已开启只读保护模式，无法开启写入事务。"
            return
        }
        let nextManual = !sqlTabs[idx].manualTransactionMode
        if nextManual {
            sqlTabs[idx].manualTransactionMode = true
            do {
                try await backend.beginTransactionSession(
                    connectionId: connID,
                    sessionId: sessionID,
                    database: db,
                    schema: schema
                )
                if let currentIdx = tabIndex(for: targetTabID) {
                    sqlTabs[currentIdx].hasOpenTransaction = true
                    appendExecutionLog(
                        QueryLogEntry(timestamp: Date(), sql: "BEGIN", succeeded: true, durationMs: 0, affectedRows: 0, rowCount: 0, message: "已绑定独占会话并开启手动事务（BEGIN）"),
                        toTabAt: currentIdx
                    )
                }
                statusMessage = "已开启手动事务（独占会话已绑定）"
            } catch {
                if let currentIdx = tabIndex(for: targetTabID) {
                    sqlTabs[currentIdx].manualTransactionMode = false
                    sqlTabs[currentIdx].hasOpenTransaction = false
                }
                errorMessage = formatError(error)
            }
        } else {
            let hadOpen = sqlTabs[idx].hasOpenTransaction
            sqlTabs[idx].manualTransactionMode = false
            if hadOpen {
                let committed = await commitTransaction(tabID: targetTabID)
                guard committed else {
                    if let currentIdx = tabIndex(for: targetTabID) {
                        sqlTabs[currentIdx].manualTransactionMode = true
                        sqlTabs[currentIdx].hasOpenTransaction = true
                    }
                    return
                }
            } else {
                await backend.closeTransactionSession(sessionId: sessionID)
            }
            if let currentIdx = tabIndex(for: targetTabID) {
                sqlTabs[currentIdx].manualTransactionMode = false
                sqlTabs[currentIdx].hasOpenTransaction = false
            }
            statusMessage = "已切换回自动提交模式并释放事务会话"
        }
    }

    @discardableResult
    func commitTransaction(tabID: UUID? = nil) async -> Bool {
        let resolvedTabID = tabID ?? activeTabID
        guard let idx = tabIndex(for: resolvedTabID) else { return false }
        let tab = sqlTabs[idx]
        let targetTabID = tab.id
        let sessionID = targetTabID.uuidString
        let shouldReopen = tab.manualTransactionMode
        do {
            try await backend.commitTransactionSession(
                sessionId: sessionID,
                reopen: shouldReopen,
                schema: tab.schema
            )
            if let currentIdx = tabIndex(for: targetTabID) {
                sqlTabs[currentIdx].hasOpenTransaction = shouldReopen
                appendExecutionLog(
                    QueryLogEntry(
                        timestamp: Date(),
                        sql: "COMMIT",
                        succeeded: true,
                        durationMs: 0,
                        affectedRows: 0,
                        rowCount: 0,
                        message: shouldReopen ? "事务已提交 (COMMIT) 并自动开启新事务" : "事务已提交 (COMMIT) 并释放会话"
                    ),
                    toTabAt: currentIdx
                )
            }
            statusMessage = "事务已提交 (COMMIT)"
            return true
        } catch {
            errorMessage = formatError(error)
            return false
        }
    }

    func rollbackTransaction(tabID: UUID? = nil) async {
        let resolvedTabID = tabID ?? activeTabID
        guard let idx = tabIndex(for: resolvedTabID) else { return }
        let tab = sqlTabs[idx]
        let targetTabID = tab.id
        let sessionID = targetTabID.uuidString
        let shouldReopen = tab.manualTransactionMode
        do {
            try await backend.rollbackTransactionSession(
                sessionId: sessionID,
                reopen: shouldReopen,
                schema: tab.schema
            )
            if let currentIdx = tabIndex(for: targetTabID) {
                sqlTabs[currentIdx].hasOpenTransaction = shouldReopen
                appendExecutionLog(
                    QueryLogEntry(
                        timestamp: Date(),
                        sql: "ROLLBACK",
                        succeeded: true,
                        durationMs: 0,
                        affectedRows: 0,
                        rowCount: 0,
                        message: shouldReopen ? "事务已回滚 (ROLLBACK) 并自动开启新事务" : "事务已回滚 (ROLLBACK) 并释放会话"
                    ),
                    toTabAt: currentIdx
                )
            }
            statusMessage = "事务已回滚 (ROLLBACK)"
        } catch {
            if let currentIdx = tabIndex(for: targetTabID) {
                sqlTabs[currentIdx].hasOpenTransaction = false
                sqlTabs[currentIdx].manualTransactionMode = false
            }
            errorMessage = formatError(error)
        }
    }

    func requestOpenFindBar(showReplace: Bool) {
        if let tab = activeTab, tab.tableName != nil, tab.viewMode == .data, !showReplace {
            requestOpenResultSearch()
            return
        }
        findBarShowReplace = showReplace
        findBarTriggerToken &+= 1
    }

    func requestOpenResultSearch() {
        resultFindTriggerToken &+= 1
    }

    // MARK: - SQL 格式化、文件读写、EXPLAIN、执行与高危拦截

    func formatCurrentSQL() {
        guard !sqlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let isPG = activeTab.map { isPostgreSQL(connectionID: $0.connectionID) } ?? false
        sqlText = SQLFormatter.format(sqlText, isPostgreSQL: isPG)
        statusMessage = "已格式化 SQL"
    }

    func openSQLFileIntoEditor() {
        guard let connID = selectedProfileID else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.plainText, UTType(filenameExtension: "sql") ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let content = try String(contentsOf: url, encoding: .utf8)
            let tab = SQLWorkspaceTab(
                title: url.lastPathComponent,
                connectionID: connID,
                database: activeTab?.database ?? selectedDatabase,
                schema: activeTab?.schema ?? selectedSchema,
                tableName: nil,
                sqlText: content,
                statusMessage: "已打开 \(url.lastPathComponent)"
            )
            sqlTabs.append(tab)
            activeTabID = tab.id
            activeDesignerID = nil
            showingObjectBrowser = false
            statusMessage = "已打开 SQL 文件：\(url.lastPathComponent)"
        } catch {
            errorMessage = "读取 SQL 文件失败：\(error.localizedDescription)"
        }
    }

    func saveCurrentSQLToFile() {
        guard let tab = activeTab else { return }
        let panel = NSSavePanel()
        let baseName = tab.title.hasSuffix(".sql") ? tab.title : "\(tab.title).sql"
        panel.nameFieldStringValue = baseName
        panel.allowedContentTypes = [.plainText, UTType(filenameExtension: "sql") ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            try tab.sqlText.write(to: url, atomically: true, encoding: .utf8)
            statusMessage = "已保存 SQL 至 \(url.lastPathComponent)"
        } catch {
            errorMessage = "保存 SQL 失败：\(error.localizedDescription)"
        }
    }

    func runExplainSQL(overrideSQL: String? = nil) async {
        guard let idx = activeTabIndex else { return }
        let tab = sqlTabs[idx]
        let source = (overrideSQL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? overrideSQL!
            : tab.sqlText
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let connEngine = engine(for: tab.connectionID)
        let stmts = backend.splitSQLStatements(engine: connEngine, sql: trimmed)
        let firstStmt = stmts.first ?? trimmed
        let explainSQL: String
        if firstStmt.uppercased().hasPrefix("EXPLAIN") {
            explainSQL = firstStmt
        } else if connEngine == .sqlite {
            explainSQL = "EXPLAIN QUERY PLAN \(firstStmt)"
        } else {
            explainSQL = "EXPLAIN \(firstStmt)"
        }
        await runCurrentSQL(overrideSQL: explainSQL, bypassSafetyCheck: true)
    }

    func runCurrentSQL(
        overrideSQL: String? = nil,
        bypassSafetyCheck: Bool = false,
        bypassParameterPrompt: Bool = false,
        connectionIDOverride: String? = nil,
        databaseOverride: String? = nil,
        schemaOverride: String? = nil,
        targetTabID: UUID? = nil
    ) async {
        let resolvedTabID = targetTabID ?? activeTabID
        let initialIdx = tabIndex(for: resolvedTabID)
        let connID = connectionIDOverride ?? (initialIdx.map { sqlTabs[$0].connectionID }) ?? selectedProfileID
        guard let connID else { return }
        let db = databaseOverride ?? (initialIdx.map { sqlTabs[$0].database ?? selectedDatabase } ?? selectedDatabase)
        let schema = schemaOverride ?? (initialIdx.map { sqlTabs[$0].schema ?? selectedSchema } ?? selectedSchema)

        let sourceSQL = overrideSQL ?? (initialIdx.map { sqlTabs[$0].sqlText } ?? "")
        let trimmed = sourceSQL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let isQueryTab = initialIdx.map { sqlTabs[$0].tableName == nil } ?? true
        if !bypassParameterPrompt && isQueryTab {
            let isPG = isPostgreSQL(connectionID: connID)
            let paramNames = SQLParameterExtractor.extractNames(from: trimmed, isPostgreSQL: isPG)
            if !paramNames.isEmpty {
                pendingSQLParameterRequest = SQLParameterPromptRequest(
                    rawSQL: trimmed,
                    isPostgreSQL: isPG,
                    targetTabID: resolvedTabID,
                    parameterNames: paramNames
                )
                return
            }
        }

        let eng = engine(for: connID)
        let statements = backend.splitSQLStatements(engine: eng, sql: trimmed)
        let execList = statements.isEmpty ? [trimmed] : statements

        // 只读保护拦截
        if isReadOnlyConnection(connID), execList.contains(where: { isWriteSQL($0, engine: eng) }) {
            let roMsg = "当前连接已开启只读保护模式，已阻止写入/修改/删除操作。如需修改请在连接设置中关闭只读保护。"
            if let idx = tabIndex(for: resolvedTabID) {
                sqlTabs[idx].errorMessage = roMsg
                sqlTabs[idx].statusMessage = "只读模式已拦截"
                appendExecutionLog(
                    QueryLogEntry(timestamp: Date(), sql: trimmed, succeeded: false, durationMs: 0, affectedRows: 0, rowCount: 0, message: roMsg),
                    toTabAt: idx
                )
            }
            errorMessage = roMsg
            statusMessage = "只读模式已拦截"
            return
        }

        if !bypassSafetyCheck, let reason = backend.checkSQLRisk(engine: eng, sql: trimmed) {
            pendingDangerousSQL = trimmed
            pendingDangerousConnectionID = connID
            pendingDangerousDatabase = db
            pendingDangerousSchema = schema
            pendingDangerousTabID = resolvedTabID
            dangerousSQLReason = reason
            return
        }

        // 若当前连接尚未建立（例如会话恢复后首次执行），自动建立连接
        if !connectedIDs.contains(connID), let targetProfile = profile(for: connID) {
            await selectAndConnect(profile: targetProfile)
            guard connectedIDs.contains(connID) else { return }
        }

        let queryKey = resolvedTabID ?? Self.fallbackQueryTabKey
        if let prev = runningQueriesByTab.removeValue(forKey: queryKey) {
            prev.task?.cancel()
            endBusy(prev.busyToken)
            let prevQueryID = prev.queryID
            Task { await backend.cancelQuery(queryId: prevQueryID) }
        }

        let runID = UUID()
        let queryID = UUID().uuidString
        let busyToken = beginBusy()
        runningQueriesByTab[queryKey] = RunningTabQuery(
            runID: runID,
            queryID: queryID,
            busyToken: busyToken,
            task: nil
        )
        errorMessage = nil
        if let idx = tabIndex(for: resolvedTabID) {
            sqlTabs[idx].errorMessage = nil
            sqlTabs[idx].showingMessages = false
        }

        let task = Task { @MainActor in
            defer {
                endBusy(busyToken)
                if runningQueriesByTab[queryKey]?.runID == runID {
                    runningQueriesByTab.removeValue(forKey: queryKey)
                }
            }

            do {
                var collectedResults: [NamedQueryResult] = []
                var lastResult: QueryResultSet?
                var totalAffected: UInt64 = 0
                var totalTimeMs: UInt64 = 0

                let usePinnedTxSession: Bool = {
                    guard let resolvedTabID, let idx = tabIndex(for: resolvedTabID) else { return false }
                    return sqlTabs[idx].manualTransactionMode && sqlTabs[idx].hasOpenTransaction
                }()
                let pinnedSessionID = resolvedTabID?.uuidString

                for (stmtIdx, stmt) in execList.enumerated() {
                    try Task.checkCancellation()
                    let res: QueryResultSet
                    if usePinnedTxSession, let pinnedSessionID {
                        res = try await backend.executeSQLInSession(
                            sessionId: pinnedSessionID,
                            sql: stmt,
                            queryId: queryID,
                            maxRows: 10_000
                        )
                    } else {
                        res = try await backend.executeSQL(
                            connectionId: connID,
                            sql: stmt,
                            database: db,
                            schema: schema,
                            queryId: queryID
                        )
                    }
                    try Task.checkCancellation()
                    totalAffected += res.affectedRows
                    totalTimeMs += res.executionTimeMs
                    lastResult = res
                    collectedResults.append(
                        NamedQueryResult(
                            title: "结果 \(stmtIdx + 1)",
                            sql: stmt,
                            result: res
                        )
                    )
                    if let idx = tabIndex(for: resolvedTabID) {
                        let truncNote = res.truncated ? "（已截断）" : ""
                        let summary = res.columns.isEmpty
                            ? "影响 \(res.affectedRows) 行 · \(res.executionTimeMs) ms"
                            : "返回 \(res.rows.count) 行\(truncNote) · \(res.executionTimeMs) ms"
                        appendExecutionLog(
                            QueryLogEntry(
                                timestamp: Date(),
                                sql: stmt,
                                succeeded: true,
                                durationMs: res.executionTimeMs,
                                affectedRows: res.affectedRows,
                                rowCount: res.rows.count,
                                message: summary
                            ),
                            toTabAt: idx
                        )
                    }
                }

                if let finalRes = lastResult {
                    let combinedResult: QueryResultSet
                    if execList.count > 1 && finalRes.columns.isEmpty {
                        combinedResult = QueryResultSet(
                            columns: [],
                            columnTypes: [],
                            rows: [],
                            affectedRows: totalAffected,
                            executionTimeMs: totalTimeMs
                        )
                    } else {
                        combinedResult = finalRes
                    }

                    if let idx = tabIndex(for: resolvedTabID) {
                        // 仅将有结果集的查询放入结果页签；INSERT/UPDATE/DELETE/DDL 统一记录在「消息」中，避免几十条写语句撑爆结果栏
                        let tabularResults: [NamedQueryResult] = collectedResults
                            .filter { !$0.result.columns.isEmpty }
                            .enumerated()
                            .map { i, item in
                                NamedQueryResult(
                                    title: "结果 \(i + 1)",
                                    sql: item.sql,
                                    result: item.result
                                )
                            }

                        let displayResult: QueryResultSet
                        let displaySQL: String?
                        if tabularResults.count > 1 {
                            sqlTabs[idx].resultSets = tabularResults
                            sqlTabs[idx].activeResultIndex = 0
                            displayResult = tabularResults[0].result
                            displaySQL = tabularResults[0].sql
                        } else if let onlyTabular = tabularResults.first {
                            sqlTabs[idx].resultSets = []
                            sqlTabs[idx].activeResultIndex = 0
                            displayResult = onlyTabular.result
                            displaySQL = onlyTabular.sql
                        } else {
                            sqlTabs[idx].resultSets = []
                            sqlTabs[idx].activeResultIndex = 0
                            displayResult = combinedResult
                            displaySQL = nil
                            if sqlTabs[idx].tableName == nil && execList.count > 1 {
                                sqlTabs[idx].showingMessages = true
                            }
                        }

                        sqlTabs[idx].result = displayResult
                        sqlTabs[idx].activePinnedResultID = nil
                        sqlTabs[idx].lastResultSQL = displaySQL
                        sqlTabs[idx].pendingEdits = [:]
                        sqlTabs[idx].pendingInserts = []
                        sqlTabs[idx].selectedRowIndex = displayResult.rows.isEmpty ? nil : 0

                        if sqlTabs[idx].tableName == nil {
                            if let displaySQL, !displayResult.columns.isEmpty {
                                await resolveInferredEditableTable(
                                    tabID: sqlTabs[idx].id,
                                    sql: displaySQL,
                                    connectionID: connID,
                                    defaultDatabase: db,
                                    defaultSchema: schema
                                )
                            } else {
                                sqlTabs[idx].inferredTableName = nil
                                sqlTabs[idx].inferredDatabase = nil
                                sqlTabs[idx].inferredSchema = nil
                            }
                        }

                        let msg: String
                        if execList.count > 1 {
                            let anyTruncated = tabularResults.contains { $0.result.truncated }
                            let truncSuffix = anyTruncated ? " · 部分结果已截断" : ""
                            let affectedSuffix = tabularResults.isEmpty ? " · 共影响 \(totalAffected) 行" : ""
                            msg = "已执行 \(execList.count) 条语句\(affectedSuffix) · 总耗时 \(totalTimeMs) ms\(truncSuffix)"
                        } else {
                            let truncSuffix = displayResult.truncated ? "（结果已截断，仅显示前 \(displayResult.rows.count) 行）" : ""
                            msg = displayResult.columns.isEmpty
                                ? "执行成功 · 影响 \(displayResult.affectedRows) 行 · \(displayResult.executionTimeMs) ms"
                                : "共 \(displayResult.rows.count) 行\(truncSuffix) · 耗时 \(displayResult.executionTimeMs) ms"
                        }
                        sqlTabs[idx].statusMessage = msg
                        statusMessage = msg
                    } else {
                        statusMessage = "执行成功 · 影响 \(totalAffected) 行 · \(totalTimeMs) ms"
                    }

                    recordHistory(
                        sql: trimmed,
                        database: db,
                        durationMs: totalTimeMs,
                        rowCount: combinedResult.rows.count,
                        error: nil
                    )
                }

                let upper = trimmed.uppercased()
                if (upper.contains("DROP ") || upper.contains("CREATE ") || upper.contains("ALTER ") || upper.contains("TRUNCATE ") || upper.contains("RENAME ")),
                   let db {
                    let dbPrefix = "\(databaseKey(connectionID: connID, database: db))::"
                    columnsByTable = columnsByTable.filter { !$0.key.hasPrefix(dbPrefix) }
                    columnsCacheOrder.removeAll { $0.hasPrefix(dbPrefix) }
                    if upper.contains("DATABASE") || upper.contains("SCHEMA") {
                        if let dbs = try? await backend.listDatabases(connectionId: connID) {
                            databasesByConnection[connID] = dbs
                        }
                        if isPostgreSQL(connectionID: connID) {
                            await loadDatabaseSchemas(connectionID: connID, database: db, forceRefresh: true)
                        }
                    } else {
                        await loadDatabaseObjects(connectionID: connID, database: db, schema: schema, forceRefresh: true)
                    }
                }
            } catch {
                if isQueryCanceledError(error) {
                    if let idx = tabIndex(for: resolvedTabID) {
                        sqlTabs[idx].statusMessage = "查询已取消"
                    }
                    if runningQueriesByTab[queryKey]?.runID == runID {
                        statusMessage = "查询已取消"
                    }
                    return
                }
                let formatted = formatError(error)
                if let idx = tabIndex(for: resolvedTabID) {
                    if sqlTabs[idx].tableName == nil {
                        sqlTabs[idx].result = nil
                        sqlTabs[idx].resultSets = []
                        sqlTabs[idx].activeResultIndex = 0
                        sqlTabs[idx].pendingEdits = [:]
                        sqlTabs[idx].selectedRowIndex = nil
                    }
                    sqlTabs[idx].errorMessage = formatted
                    sqlTabs[idx].statusMessage = "查询出错"
                    appendExecutionLog(
                        QueryLogEntry(
                            timestamp: Date(),
                            sql: trimmed,
                            succeeded: false,
                            durationMs: 0,
                            affectedRows: 0,
                            rowCount: 0,
                            message: formatted
                        ),
                        toTabAt: idx
                    )
                }
                errorMessage = formatted
                statusMessage = "查询出错"
                recordHistory(
                    sql: trimmed,
                    database: db,
                    durationMs: 0,
                    rowCount: 0,
                    error: formatted
                )
            }
        }
        if runningQueriesByTab[queryKey]?.runID == runID {
            runningQueriesByTab[queryKey]?.task = task
        }
        await task.value
    }

    struct DangerousSQLSnapshot: Sendable {
        let sql: String
        let connectionID: String?
        let database: String?
        let schema: String?
        let tabID: UUID?
        let reason: String
    }

    var currentDangerousSQLSnapshot: DangerousSQLSnapshot? {
        guard let sql = pendingDangerousSQL else { return nil }
        return DangerousSQLSnapshot(
            sql: sql,
            connectionID: pendingDangerousConnectionID,
            database: pendingDangerousDatabase,
            schema: pendingDangerousSchema,
            tabID: pendingDangerousTabID,
            reason: dangerousSQLReason ?? "该 SQL 语句可能会修改或删除大量数据，确认继续执行吗？"
        )
    }

    func confirmAndRunDangerousSQL(snapshot: DangerousSQLSnapshot? = nil) async {
        let sql = snapshot?.sql ?? pendingDangerousSQL
        let connID = snapshot?.connectionID ?? pendingDangerousConnectionID
        let db = snapshot?.database ?? pendingDangerousDatabase
        let schema = snapshot?.schema ?? pendingDangerousSchema
        let tabID = snapshot?.tabID ?? pendingDangerousTabID
        clearPendingDangerousSQL()
        guard let sql, !sql.isEmpty else { return }
        await runCurrentSQL(
            overrideSQL: sql,
            bypassSafetyCheck: true,
            bypassParameterPrompt: true,
            connectionIDOverride: connID,
            databaseOverride: db,
            schemaOverride: schema,
            targetTabID: tabID
        )
    }

    func cancelDangerousSQL() {
        clearPendingDangerousSQL()
    }

    private func clearPendingDangerousSQL() {
        pendingDangerousSQL = nil
        pendingDangerousConnectionID = nil
        pendingDangerousDatabase = nil
        pendingDangerousSchema = nil
        pendingDangerousTabID = nil
        dangerousSQLReason = nil
    }

    // MARK: - 数据网格内联编辑、插入与删除

    func recordCellEdit(row: Int, col: Int, newValue: String?) {
        guard let idx = activeTabIndex,
              let result = sqlTabs[idx].result,
              row >= 0, col >= 0, col < result.columns.count
        else { return }

        if row >= result.rows.count {
            let draftIdx = row - result.rows.count
            guard draftIdx < sqlTabs[idx].pendingInserts.count else { return }
            if sqlTabs[idx].pendingInserts[draftIdx].count < result.columns.count {
                sqlTabs[idx].pendingInserts[draftIdx].append(
                    contentsOf: repeatElement(nil, count: result.columns.count - sqlTabs[idx].pendingInserts[draftIdx].count)
                )
            }
            sqlTabs[idx].pendingInserts[draftIdx][col] = newValue
            return
        }

        guard col < result.rows[row].count else { return }
        let coord = CellCoordinate(row: row, col: col)
        let original = result.rows[row][col]
        if newValue == original {
            sqlTabs[idx].pendingEdits.removeValue(forKey: coord)
        } else {
            sqlTabs[idx].pendingEdits[coord] = newValue
        }
    }

    func appendEmptyDraftRow() {
        guard let idx = activeTabIndex,
              canEditCurrentGrid,
              let result = sqlTabs[idx].result
        else { return }
        let connID = sqlTabs[idx].connectionID
        guard !blockIfSQLReadOnly(connID, action: "新增数据行") else { return }

        let emptyRow = [String?](repeating: nil, count: result.columns.count)
        sqlTabs[idx].pendingInserts.append(emptyRow)
        sqlTabs[idx].selectedRowIndex = result.rows.count + sqlTabs[idx].pendingInserts.count - 1
        statusMessage = "已在表格底部新增 1 行空白草稿，单击单元格填值（按 Tab 切换字段）后点击「提交修改」入库"
    }

    func duplicateRowsAsDraft(at rowIndices: [Int]) {
        guard let idx = activeTabIndex,
              canEditCurrentGrid,
              let result = sqlTabs[idx].result
        else { return }
        let connID = sqlTabs[idx].connectionID
        guard !blockIfSQLReadOnly(connID, action: "复制为新行") else { return }

        let uniqueRows = Array(Set(rowIndices)).filter { $0 >= 0 && $0 < result.rows.count }.sorted()
        guard !uniqueRows.isEmpty else { return }

        let metaByName = Dictionary(
            sqlTabs[idx].columns.map { ($0.name, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var addedCount = 0
        for rowIdx in uniqueRows {
            let sourceRow = result.rows[rowIdx]
            var cloned: [String?] = []
            cloned.reserveCapacity(result.columns.count)
            for colIdx in 0..<result.columns.count {
                let colName = result.columns[colIdx]
                if colName == "__dbx_ctid" {
                    cloned.append(nil)
                    continue
                }
                if metaByName[colName]?.isAutoIncrement == true {
                    cloned.append(nil)
                    continue
                }
                let coord = CellCoordinate(row: rowIdx, col: colIdx)
                if let edited = sqlTabs[idx].pendingEdits[coord] {
                    cloned.append(edited)
                } else {
                    cloned.append(colIdx < sourceRow.count ? sourceRow[colIdx] : nil)
                }
            }
            sqlTabs[idx].pendingInserts.append(cloned)
            addedCount += 1
        }

        if addedCount > 0 {
            sqlTabs[idx].selectedRowIndex = result.rows.count + sqlTabs[idx].pendingInserts.count - 1
            statusMessage = "已复制 \(addedCount) 行到表格底部（自增主键已自动清空），修改后点击「提交修改」入库"
        }
    }

    func removeDraftInsertRows(at gridRowIndices: [Int]) {
        guard let idx = activeTabIndex,
              let result = sqlTabs[idx].result
        else { return }
        let base = result.rows.count
        let draftIndices = Array(Set(gridRowIndices.compactMap { r -> Int? in
            let d = r - base
            return (d >= 0 && d < sqlTabs[idx].pendingInserts.count) ? d : nil
        })).sorted(by: >)
        guard !draftIndices.isEmpty else { return }

        for d in draftIndices {
            sqlTabs[idx].pendingInserts.remove(at: d)
        }
        let totalRows = base + sqlTabs[idx].pendingInserts.count
        if let sel = sqlTabs[idx].selectedRowIndex, sel >= totalRows {
            sqlTabs[idx].selectedRowIndex = totalRows > 0 ? totalRows - 1 : nil
        }
        statusMessage = "已移除 \(draftIndices.count) 条未提交的新增草稿行"
    }

    func discardPendingEdits() {
        guard let idx = activeTabIndex else { return }
        sqlTabs[idx].pendingEdits = [:]
        sqlTabs[idx].pendingInserts = []
        errorMessage = nil
        if let result = sqlTabs[idx].result,
           let sel = sqlTabs[idx].selectedRowIndex,
           sel >= result.rows.count {
            sqlTabs[idx].selectedRowIndex = result.rows.isEmpty ? nil : result.rows.count - 1
        }
        statusMessage = "已放弃未提交的修改与新增行"
    }

    private func buildRowLocator(
        row: [String?],
        result: QueryResultSet,
        columns: [ColumnMetadata],
        engine: DatabaseEngine
    ) -> (whereSQL: String, needsLimitOne: Bool)? {
        let isPG = engine == .postgresql
        let isSQLite = engine == .sqlite
        let doubleQuotes = engine.usesDoubleQuoteIdentifiers
        let pkColumns = columns.filter(\.isPrimaryKey)
        if !pkColumns.isEmpty {
            let whereClauses: [String] = pkColumns.compactMap { pk in
                guard let pkIdx = result.columns.firstIndex(of: pk.name), pkIdx < row.count else { return nil }
                let colName = quoteIdent(pk.name, isPG: doubleQuotes)
                if let val = row[pkIdx] {
                    return "\(colName) = \(sqlLiteral(val, isPG: doubleQuotes))"
                }
                return "\(colName) IS NULL"
            }
            if whereClauses.count == pkColumns.count {
                return (whereClauses.joined(separator: " AND "), false)
            }
        }

        // PostgreSQL 无主键表：使用内部查询的 ctid 精准定位单行
        if isPG, let ctidIdx = result.columns.firstIndex(of: "__dbx_ctid"), ctidIdx < row.count, let ctidVal = row[ctidIdx], !ctidVal.isEmpty {
            return ("ctid = \(sqlLiteral(ctidVal, isPG: true))::tid", false)
        }

        // MySQL / MariaDB / SQLite 无主键表：按全列原值匹配（MySQL 追加 LIMIT 1）
        if !isPG {
            var clauses: [String] = []
            for (cIdx, col) in result.columns.enumerated() where col != "__dbx_ctid" {
                guard cIdx < row.count else { continue }
                let colIdent = quoteIdent(col, isPG: doubleQuotes)
                if let val = row[cIdx] {
                    clauses.append("\(colIdent) = \(sqlLiteral(val, isPG: doubleQuotes))")
                } else {
                    clauses.append("\(colIdent) IS NULL")
                }
            }
            if !clauses.isEmpty {
                return (clauses.joined(separator: " AND "), !isSQLite)
            }
        }

        return nil
    }

    func commitPendingEdits() async {
        guard let idx = activeTabIndex,
              let result = sqlTabs[idx].result,
              let db = sqlTabs[idx].effectiveEditableDatabase,
              let table = sqlTabs[idx].effectiveEditableTableName
        else { return }

        let targetTabID = sqlTabs[idx].id
        let isQueryTab = sqlTabs[idx].tableName == nil
        let refreshSQL = isQueryTab ? sqlTabs[idx].lastResultSQL : nil
        let edits = sqlTabs[idx].pendingEdits
        let inserts = sqlTabs[idx].pendingInserts
        guard !edits.isEmpty || !inserts.isEmpty else { return }

        let connID = sqlTabs[idx].connectionID
        guard !blockIfSQLReadOnly(connID, action: "提交数据修改") else { return }
        let schema = sqlTabs[idx].effectiveEditableSchema
        let tableColumns = sqlTabs[idx].columns
        let connEngine = engine(for: connID)
        let doubleQuotes = connEngine.usesDoubleQuoteIdentifiers
        let target = qualifiedTableTarget(connectionID: connID, database: db, schema: schema, tableName: table)
        let editsByRow = Dictionary(grouping: edits.keys, by: { $0.row })
        var statements: [String] = []
        var updateCount = 0
        var insertCount = 0

        let colMetaByName = Dictionary(
            tableColumns.map { ($0.name.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        func sqlLiteralForCell(_ value: String?, columnName: String) -> String {
            guard let val = value else { return "NULL" }
            if val.isEmpty,
               let meta = colMetaByName[columnName.lowercased()],
               meta.isNullable,
               isNonTextSQLDataType(meta.dataType) {
                return "NULL"
            }
            return sqlLiteral(val, isPG: doubleQuotes)
        }

        for (rowIdx, coords) in editsByRow.sorted(by: { $0.key < $1.key }) {
            guard rowIdx < result.rows.count else { continue }
            let row = result.rows[rowIdx]

            let setClauses: [String] = coords.compactMap { coord in
                guard coord.col < result.columns.count else { return nil }
                let rawCol = result.columns[coord.col]
                guard rawCol != "__dbx_ctid" else { return nil }
                let colName = quoteIdent(rawCol, isPG: doubleQuotes)
                let newVal = edits[coord] ?? nil
                return "\(colName) = \(sqlLiteralForCell(newVal, columnName: rawCol))"
            }
            guard !setClauses.isEmpty else { continue }

            guard let locator = buildRowLocator(row: row, result: result, columns: tableColumns, engine: connEngine) else {
                errorMessage = "当前结果集缺少主键或行定位标识（ctid），无法生成安全的 UPDATE 语句。"
                return
            }

            let limitSuffix = locator.needsLimitOne ? " LIMIT 1" : ""
            statements.append("UPDATE \(target) SET \(setClauses.joined(separator: ", ")) WHERE \(locator.whereSQL)\(limitSuffix);")
            updateCount += 1
        }

        for draftRow in inserts {
            var colIdents: [String] = []
            var valLiterals: [String] = []
            for (colIdx, rawCol) in result.columns.enumerated() where rawCol != "__dbx_ctid" {
                guard colIdx < draftRow.count, let val = draftRow[colIdx] else { continue }
                colIdents.append(quoteIdent(rawCol, isPG: doubleQuotes))
                valLiterals.append(sqlLiteralForCell(val, columnName: rawCol))
            }
            if colIdents.isEmpty {
                statements.append(
                    doubleQuotes
                        ? "INSERT INTO \(target) DEFAULT VALUES;"
                        : "INSERT INTO \(target) () VALUES ();"
                )
            } else {
                statements.append(
                    "INSERT INTO \(target) (\(colIdents.joined(separator: ", "))) VALUES (\(valLiterals.joined(separator: ", ")));"
                )
            }
            insertCount += 1
        }

        guard !statements.isEmpty else { return }

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            let (affected, inManualTx) = try await executeGridDML(
                statements: statements,
                tabID: targetTabID,
                connectionId: connID,
                database: db,
                schema: schema
            )
            if let currentIdx = tabIndex(for: targetTabID) {
                sqlTabs[currentIdx].pendingEdits = [:]
                sqlTabs[currentIdx].pendingInserts = []
            }
            var summaryParts: [String] = []
            if updateCount > 0 { summaryParts.append("\(updateCount) 条更新") }
            if insertCount > 0 { summaryParts.append("\(insertCount) 条新增") }
            if affected == 0 && updateCount > 0 && insertCount == 0 {
                statusMessage = "事务已执行，但实际影响 0 行（目标行可能已被修改，或无主键表浮点/JSON 列未精确匹配）"
            } else if inManualTx {
                statusMessage = "已在当前手动事务中执行 " + summaryParts.joined(separator: "、") + "（影响 \(affected) 行，待提交）"
            } else {
                statusMessage = "已事务提交 " + summaryParts.joined(separator: "、") + "（影响 \(affected) 行）"
            }
            await runCurrentSQL(overrideSQL: refreshSQL, bypassSafetyCheck: true, bypassParameterPrompt: true, targetTabID: targetTabID)
            if insertCount > 0 && !isQueryTab {
                await fetchCurrentTableRowCount(tabID: targetTabID)
            }
        } catch {
            errorMessage = formatError(error)
            statusMessage = "提交修改失败（已回滚）"
        }
    }

    private func executeGridDML(
        statements: [String],
        tabID: UUID,
        connectionId: String,
        database: String?,
        schema: String?
    ) async throws -> (affected: UInt64, inManualTx: Bool) {
        let inManualTx: Bool = {
            guard let idx = tabIndex(for: tabID) else { return false }
            return sqlTabs[idx].manualTransactionMode && sqlTabs[idx].hasOpenTransaction
        }()
        if inManualTx {
            let sessionID = tabID.uuidString
            var totalAffected: UInt64 = 0
            for stmt in statements {
                let res = try await backend.executeSQLInSession(
                    sessionId: sessionID,
                    sql: stmt,
                    queryId: nil,
                    maxRows: nil
                )
                totalAffected += res.affectedRows
            }
            return (totalAffected, true)
        }
        if statements.count == 1, let single = statements.first {
            let res = try await backend.executeSQL(
                connectionId: connectionId,
                sql: single,
                database: database,
                schema: schema
            )
            return (res.affectedRows, false)
        }
        let affected = try await backend.executeSQLTransaction(
            connectionId: connectionId,
            statements: statements,
            database: database,
            schema: schema
        )
        return (affected, false)
    }

    func deleteRow(at rowIdx: Int) async {
        guard let idx = activeTabIndex,
              let result = sqlTabs[idx].result,
              let db = sqlTabs[idx].effectiveEditableDatabase,
              let table = sqlTabs[idx].effectiveEditableTableName,
              rowIdx >= 0, rowIdx < result.rows.count
        else { return }

        let targetTabID = sqlTabs[idx].id
        let isQueryTab = sqlTabs[idx].tableName == nil
        let refreshSQL = isQueryTab ? sqlTabs[idx].lastResultSQL : nil
        let connID = sqlTabs[idx].connectionID
        guard !blockIfSQLReadOnly(connID, action: "删除数据行") else { return }
        let schema = sqlTabs[idx].effectiveEditableSchema
        let tableColumns = sqlTabs[idx].columns
        let connEngine = engine(for: connID)
        let row = result.rows[rowIdx]

        guard let locator = buildRowLocator(row: row, result: result, columns: tableColumns, engine: connEngine) else {
            errorMessage = "当前结果集缺少主键或行定位标识（ctid），无法安全删除该行。"
            return
        }

        let target = qualifiedTableTarget(connectionID: connID, database: db, schema: schema, tableName: table)
        let finalSQL = locator.needsLimitOne
            ? "DELETE FROM \(target) WHERE \(locator.whereSQL) LIMIT 1;"
            : "DELETE FROM \(target) WHERE \(locator.whereSQL);"

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            let (affected, inManualTx) = try await executeGridDML(
                statements: [finalSQL],
                tabID: targetTabID,
                connectionId: connID,
                database: db,
                schema: schema
            )
            if affected == 0 {
                statusMessage = "未匹配到第 #\(rowIdx + 1) 行（影响 0 行，可能已被删除或无主键列值不精确匹配）"
            } else {
                statusMessage = inManualTx ? "已在当前手动事务中删除第 #\(rowIdx + 1) 行（待提交）" : "已删除第 #\(rowIdx + 1) 行"
            }
            await runCurrentSQL(overrideSQL: refreshSQL, bypassSafetyCheck: true, bypassParameterPrompt: true, targetTabID: targetTabID)
            if !isQueryTab {
                await fetchCurrentTableRowCount(tabID: targetTabID)
            }
        } catch {
            errorMessage = formatError(error)
            statusMessage = "删除行失败"
        }
    }

    func deleteRows(at rowIndices: [Int]) async {
        let uniqueRows = Array(Set(rowIndices)).sorted()
        guard !uniqueRows.isEmpty else { return }
        if uniqueRows.count == 1, let only = uniqueRows.first {
            await deleteRow(at: only)
            return
        }

        guard let idx = activeTabIndex,
              let result = sqlTabs[idx].result,
              let db = sqlTabs[idx].effectiveEditableDatabase,
              let table = sqlTabs[idx].effectiveEditableTableName
        else { return }

        let targetTabID = sqlTabs[idx].id
        let isQueryTab = sqlTabs[idx].tableName == nil
        let refreshSQL = isQueryTab ? sqlTabs[idx].lastResultSQL : nil
        let connID = sqlTabs[idx].connectionID
        guard !blockIfSQLReadOnly(connID, action: "批量删除数据行") else { return }
        let schema = sqlTabs[idx].effectiveEditableSchema
        let tableColumns = sqlTabs[idx].columns
        let connEngine = engine(for: connID)
        let target = qualifiedTableTarget(connectionID: connID, database: db, schema: schema, tableName: table)
        var statements: [String] = []

        for rowIdx in uniqueRows {
            guard rowIdx >= 0, rowIdx < result.rows.count else { continue }
            let row = result.rows[rowIdx]
            guard let locator = buildRowLocator(row: row, result: result, columns: tableColumns, engine: connEngine) else {
                errorMessage = "当前结果集缺少主键或行定位标识（ctid），无法批量删除。"
                return
            }
            statements.append(
                locator.needsLimitOne
                    ? "DELETE FROM \(target) WHERE \(locator.whereSQL) LIMIT 1;"
                    : "DELETE FROM \(target) WHERE \(locator.whereSQL);"
            )
        }

        guard !statements.isEmpty else { return }

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            let (_, inManualTx) = try await executeGridDML(
                statements: statements,
                tabID: targetTabID,
                connectionId: connID,
                database: db,
                schema: schema
            )
            statusMessage = inManualTx ? "已在当前手动事务中删除 \(statements.count) 行（待提交）" : "已事务删除 \(statements.count) 行"
            await runCurrentSQL(overrideSQL: refreshSQL, bypassSafetyCheck: true, bypassParameterPrompt: true, targetTabID: targetTabID)
            if !isQueryTab {
                await fetchCurrentTableRowCount(tabID: targetTabID)
            }
        } catch {
            errorMessage = formatError(error)
            statusMessage = "批量删除行失败（已回滚）"
        }
    }

    private func isNonTextSQLDataType(_ rawType: String) -> Bool {
        let lower = rawType.lowercased()
        let nonTextTokens = [
            "int", "serial", "numeric", "decimal", "float", "double", "real", "money",
            "bool", "bit", "uuid", "date", "time", "year", "interval",
            "json", "bytea", "blob", "binary", "inet", "cidr", "macaddr", "point", "geometry", "geography", "vector"
        ]
        if lower.contains("char") || lower.contains("text") || lower.contains("enum") || lower.contains("set") || lower.contains("clob") {
            return false
        }
        return nonTextTokens.contains { lower.contains($0) }
    }

    func insertRow(values: [String: String], nullColumns: Set<String> = []) async {
        guard let idx = activeTabIndex,
              let db = sqlTabs[idx].database,
              let table = sqlTabs[idx].tableName
        else { return }

        let targetTabID = sqlTabs[idx].id
        let connID = sqlTabs[idx].connectionID
        guard !blockIfSQLReadOnly(connID, action: "插入数据行") else { return }
        let schema = sqlTabs[idx].schema
        let isPG = isPostgreSQL(connectionID: connID)
        let nonEmpty = values.filter { !$0.value.isEmpty }
        let target = qualifiedTableTarget(connectionID: connID, database: db, schema: schema, tableName: table)

        let orderedCols = sqlTabs[idx].columns.map(\.name).filter { nonEmpty[$0] != nil || nullColumns.contains($0) }
        let sql: String
        if orderedCols.isEmpty {
            sql = isPG ? "INSERT INTO \(target) DEFAULT VALUES;" : "INSERT INTO \(target) () VALUES ();"
        } else {
            let colList = orderedCols.map { quoteIdent($0, isPG: isPG) }.joined(separator: ", ")
            let valList = orderedCols.map { colName -> String in
                if nullColumns.contains(colName) {
                    return "NULL"
                }
                let raw = nonEmpty[colName] ?? ""
                return sqlLiteral(raw, isPG: isPG)
            }.joined(separator: ", ")
            sql = "INSERT INTO \(target) (\(colList)) VALUES (\(valList));"
        }

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            let (_, inManualTx) = try await executeGridDML(
                statements: [sql],
                tabID: targetTabID,
                connectionId: connID,
                database: db,
                schema: schema
            )
            statusMessage = inManualTx ? "已在当前手动事务中插入 1 行新数据（待提交）" : "已插入 1 行新数据"
            await runCurrentSQL(bypassSafetyCheck: true, bypassParameterPrompt: true, targetTabID: targetTabID)
            await fetchCurrentTableRowCount(tabID: targetTabID)
        } catch {
            errorMessage = formatError(error)
            statusMessage = "插入行失败"
        }
    }

    // MARK: - 导出 CSV / JSON / SQL INSERT

    func exportCurrentResult(format: ExportFormat) {
        guard let rawResult = queryResult else { return }
        let result: QueryResultSet
        if let ctidIdx = rawResult.columns.firstIndex(of: "__dbx_ctid") {
            let keepIndices = rawResult.columns.indices.filter { $0 != ctidIdx }
            result = QueryResultSet(
                columns: keepIndices.map { rawResult.columns[$0] },
                columnTypes: keepIndices.map { $0 < rawResult.columnTypes.count ? rawResult.columnTypes[$0] : "" },
                rows: rawResult.rows.map { row in keepIndices.map { $0 < row.count ? row[$0] : nil } },
                affectedRows: rawResult.affectedRows,
                executionTimeMs: rawResult.executionTimeMs,
                truncated: rawResult.truncated
            )
        } else {
            result = rawResult
        }
        let panel = NSSavePanel()
        let baseName = selectedTable ?? activeTab?.title ?? "query_result"
        panel.nameFieldStringValue = "\(baseName).\(format.fileExtension)"
        switch format {
        case .csv: panel.allowedContentTypes = [.commaSeparatedText]
        case .json: panel.allowedContentTypes = [.json]
        case .sqlInsert: panel.allowedContentTypes = [.plainText]
        case .xlsx: panel.allowedContentTypes = [UTType(filenameExtension: "xlsx") ?? .data]
        }

        guard panel.runModal() == .OK, let url = panel.url else { return }

        let sheetName = selectedTable ?? "QueryResult"
        let connID = activeTab?.connectionID ?? selectedProfileID ?? ""
        let isPG = isPostgreSQL(connectionID: connID)
        let tableIdent = quoteIdent(selectedTable ?? "exported_table", isPG: isPG)

        Task { @MainActor in
            let busyToken = beginBusy()
            errorMessage = nil
            statusMessage = "正在导出 \(url.lastPathComponent)..."
            defer { endBusy(busyToken) }

            do {
                try await Task.detached(priority: .userInitiated) {
                    if format == .xlsx {
                        try XLSXCodec.writeWorkbook(
                            columns: result.columns,
                            rows: result.rows,
                            sheetName: sheetName,
                            to: url
                        )
                    } else {
                        let content = try Self.staticRenderResult(result, format: format, tableIdent: tableIdent, isPG: isPG)
                        try content.write(to: url, atomically: true, encoding: .utf8)
                    }
                }.value
                let truncNote = result.truncated ? "（注意：当前结果集已被截断）" : ""
                statusMessage = "已导出至 \(url.lastPathComponent)\(truncNote)"
            } catch {
                errorMessage = "导出失败：\(error.localizedDescription)"
            }
        }
    }

    func exportTableData(
        connectionID: String,
        database: String,
        schema: String? = nil,
        tableName: String,
        format: ExportFormat
    ) async {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(tableName).\(format.fileExtension)"
        switch format {
        case .csv: panel.allowedContentTypes = [.commaSeparatedText]
        case .json: panel.allowedContentTypes = [.json]
        case .sqlInsert: panel.allowedContentTypes = [.plainText]
        case .xlsx: panel.allowedContentTypes = [UTType(filenameExtension: "xlsx") ?? .data]
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        let isPG = isPostgreSQL(connectionID: connectionID)
        let target = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: tableName)
        let tableIdent = quoteIdent(tableName, isPG: isPG)

        // 若表有主键，按主键排序以确保分页流式导出顺序稳定不重不漏
        let orderClause: String = await {
            let cols = (try? await backend.getColumns(connectionId: connectionID, database: database, schema: schema, table: tableName)) ?? []
            let pks = cols.filter(\.isPrimaryKey).map { quoteIdent($0.name, isPG: isPG) }
            return pks.isEmpty ? "" : " ORDER BY \(pks.joined(separator: ", "))"
        }()

        do {
            let pageSize = 2_000
            var offset = 0
            var totalRows = 0

            if format == .xlsx {
                var headerColumns: [String] = []
                var allRows: [[String?]] = []
                let excelMaxRows = 1_048_575
                var hitExcelCap = false

                while true {
                    let sql = "SELECT * FROM \(target)\(orderClause) LIMIT \(pageSize) OFFSET \(offset);"
                    let page = try await backend.executeSQL(
                        connectionId: connectionID,
                        sql: sql,
                        database: database,
                        schema: schema,
                        queryId: nil,
                        maxRows: UInt32(pageSize)
                    )
                    if headerColumns.isEmpty {
                        headerColumns = page.columns
                    }
                    if page.rows.isEmpty {
                        break
                    }
                    if allRows.count + page.rows.count > excelMaxRows {
                        let remaining = max(0, excelMaxRows - allRows.count)
                        if remaining > 0 {
                            allRows.append(contentsOf: page.rows.prefix(remaining))
                        }
                        hitExcelCap = true
                        break
                    }
                    allRows.append(contentsOf: page.rows)
                    totalRows = allRows.count
                    statusMessage = "正在导出 \(tableName) (.xlsx)：已读取 \(totalRows) 行…"
                    if page.rows.count < pageSize {
                        break
                    }
                    offset += pageSize
                }

                let finalCols = headerColumns
                let finalRows = allRows
                statusMessage = "正在生成 Excel 文件 \(url.lastPathComponent)..."
                try await Task.detached(priority: .userInitiated) {
                    try XLSXCodec.writeWorkbook(
                        columns: finalCols,
                        rows: finalRows,
                        sheetName: tableName,
                        to: url
                    )
                }.value

                if hitExcelCap {
                    statusMessage = "已导出 \(finalRows.count) 行至 \(url.lastPathComponent)（已达 Excel 单表 1,048,575 行上限）"
                } else {
                    statusMessage = "已导出 \(finalRows.count) 行至 \(url.lastPathComponent)"
                }
                return
            }

            // CSV / JSON / SQL INSERT：流式分页直接写盘，彻底突破内存与 5 万行上限
            FileManager.default.createFile(atPath: url.path, contents: nil)
            let fileHandle = try FileHandle(forWritingTo: url)
            defer { try? fileHandle.close() }

            var wroteHeader = false
            var jsonRowWritten = false
            var columns: [String] = []
            var colListSQL = ""

            if format == .json {
                try fileHandle.write(contentsOf: Data("[\n".utf8))
            }

            while true {
                let sql = "SELECT * FROM \(target)\(orderClause) LIMIT \(pageSize) OFFSET \(offset);"
                let page = try await backend.executeSQL(
                    connectionId: connectionID,
                    sql: sql,
                    database: database,
                    schema: schema,
                    queryId: nil,
                    maxRows: UInt32(pageSize)
                )

                if !wroteHeader {
                    columns = page.columns
                    if format == .csv && !columns.isEmpty {
                        let headerLine = columns.map(Self.staticEscapeCSV).joined(separator: ",") + "\n"
                        try fileHandle.write(contentsOf: Data(headerLine.utf8))
                    } else if format == .sqlInsert && !columns.isEmpty {
                        colListSQL = columns.map { Self.staticQuoteIdent($0, isPG: isPG) }.joined(separator: ", ")
                    }
                    wroteHeader = true
                }

                if page.rows.isEmpty {
                    break
                }

                let capturedCols = columns
                let capturedColList = colListSQL
                let capturedRows = page.rows
                let hadPreviousJSON = jsonRowWritten

                let chunkData: Data = try await Task.detached(priority: .userInitiated) {
                    switch format {
                    case .csv:
                        var buf = String()
                        buf.reserveCapacity(capturedRows.count * 64)
                        for row in capturedRows {
                            buf.append(row.map { Self.staticEscapeCSV($0 ?? "") }.joined(separator: ","))
                            buf.append("\n")
                        }
                        return Data(buf.utf8)

                    case .json:
                        var buf = String()
                        buf.reserveCapacity(capturedRows.count * 96)
                        for (idx, row) in capturedRows.enumerated() {
                            if hadPreviousJSON || idx > 0 {
                                buf.append(",\n")
                            }
                            var dict: [String: Any] = [:]
                            for (i, col) in capturedCols.enumerated() {
                                if i < row.count, let val = row[i] {
                                    dict[col] = val
                                } else {
                                    dict[col] = NSNull()
                                }
                            }
                            let itemData = try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])
                            if let itemStr = String(data: itemData, encoding: .utf8) {
                                buf.append("  ")
                                buf.append(itemStr)
                            }
                        }
                        return Data(buf.utf8)

                    case .sqlInsert:
                        var buf = String()
                        buf.reserveCapacity(capturedRows.count * 96)
                        let batchSize = 100
                        var i = 0
                        while i < capturedRows.count {
                            let end = min(i + batchSize, capturedRows.count)
                            buf.append("INSERT INTO \(tableIdent) (\(capturedColList)) VALUES\n")
                            for rIdx in i..<end {
                                let row = capturedRows[rIdx]
                                let vals = (0..<capturedCols.count).map { cIdx in
                                    Self.staticSQLLiteral(cIdx < row.count ? row[cIdx] : nil, isPG: isPG)
                                }.joined(separator: ", ")
                                buf.append("  (\(vals))")
                                buf.append(rIdx + 1 < end ? ",\n" : ";\n")
                            }
                            i = end
                        }
                        return Data(buf.utf8)

                    case .xlsx:
                        return Data()
                    }
                }.value

                if !chunkData.isEmpty {
                    try fileHandle.write(contentsOf: chunkData)
                }
                if format == .json {
                    jsonRowWritten = true
                }
                totalRows += page.rows.count
                statusMessage = "正在流式导出 \(tableName)：已写入 \(totalRows) 行…"

                if page.rows.count < pageSize {
                    break
                }
                offset += pageSize
            }

            if format == .json {
                try fileHandle.write(contentsOf: Data("\n]\n".utf8))
            }

            statusMessage = "已流式导出 \(totalRows) 行至 \(url.lastPathComponent)"
        } catch {
            errorMessage = formatError(error)
            statusMessage = "导出表数据失败"
        }
    }

    nonisolated static func staticRenderResult(_ result: QueryResultSet, format: ExportFormat, tableIdent: String, isPG: Bool) throws -> String {
        switch format {
        case .csv:
            let header = result.columns.map(staticEscapeCSV).joined(separator: ",")
            let body = result.rows.map { row in
                row.map { staticEscapeCSV($0 ?? "") }.joined(separator: ",")
            }.joined(separator: "\n")
            return header + "\n" + body
        case .json:
            let objects: [[String: Any]] = result.rows.map { row in
                var dict: [String: Any] = [:]
                for (i, col) in result.columns.enumerated() {
                    if i < row.count, let val = row[i] {
                        dict[col] = val
                    } else {
                        dict[col] = NSNull()
                    }
                }
                return dict
            }
            let data = try JSONSerialization.data(withJSONObject: objects, options: [.prettyPrinted, .sortedKeys])
            return String(data: data, encoding: .utf8) ?? "[]"
        case .sqlInsert:
            let colList = result.columns.map { staticQuoteIdent($0, isPG: isPG) }.joined(separator: ", ")
            let lines = result.rows.map { row -> String in
                let vals = (0..<result.columns.count).map { i -> String in
                    staticSQLLiteral(i < row.count ? row[i] : nil, isPG: isPG)
                }
                return "INSERT INTO \(tableIdent) (\(colList)) VALUES (\(vals.joined(separator: ", ")));"
            }
            return lines.joined(separator: "\n") + "\n"
        case .xlsx:
            return ""
        }
    }
}
