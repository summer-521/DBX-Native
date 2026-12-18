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
            sqlText: contextLabel.isEmpty ? "SELECT 1;\n" : "-- 当前上下文：\(contextLabel)\nSELECT 1;\n",
            statusMessage: "新建查询"
        )
        sqlTabs.append(tab)
        activeTabID = tab.id
        showingObjectBrowser = false
        statusMessage = "已新建查询"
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
                columnsByTable[tableCacheKey(connectionID: tab.connectionID, database: db, schema: tab.schema, table: table)] = loaded
            } catch {
                errorMessage = formatError(error)
            }
        }
    }

    func closeTab(_ tabID: UUID) {
        guard let idx = sqlTabs.firstIndex(where: { $0.id == tabID }) else { return }
        sqlTabs.remove(at: idx)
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
                    showingObjectBrowser = true
                }
            }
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
        let defaultPageSize = 1000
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

        do {
            let loadedCols = try await backend.getColumns(
                connectionId: connectionID,
                database: database,
                schema: effectiveSchema,
                table: tableName
            )
            if let idx = activeTabIndex {
                sqlTabs[idx].columns = loadedCols
            }
            columnsByTable[tableCacheKey(connectionID: connectionID, database: database, schema: effectiveSchema, table: tableName)] = loadedCols
        } catch {
            errorMessage = formatError(error)
        }

        await runCurrentSQL(bypassSafetyCheck: true)
        await fetchCurrentTableRowCount()
        await loadCurrentTabIndexesAndDDL()
    }

    // MARK: - 表分页、排序、筛选与刷新

    func rebuildTableSQLAndRun() async {
        guard let idx = activeTabIndex,
              let db = sqlTabs[idx].database,
              let table = sqlTabs[idx].tableName
        else { return }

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

        sqlTabs[idx].sqlText = "SELECT *\nFROM \(target)\(wherePart)\(orderPart)\nLIMIT \(limit)\(offsetPart);"
        await runCurrentSQL(bypassSafetyCheck: true)
        await fetchCurrentTableRowCount()
    }

    func fetchCurrentTableRowCount() async {
        guard let idx = activeTabIndex,
              let db = sqlTabs[idx].database,
              let table = sqlTabs[idx].tableName
        else { return }
        let connID = sqlTabs[idx].connectionID
        let schema = sqlTabs[idx].schema
        let target = qualifiedTableTarget(connectionID: connID, database: db, schema: schema, tableName: table)
        let whereTrimmed = sqlTabs[idx].filterWhere.trimmingCharacters(in: .whitespacesAndNewlines)
        let wherePart = whereTrimmed.isEmpty ? "" : " WHERE \(whereTrimmed)"
        let countSQL = "SELECT COUNT(*) AS total FROM \(target)\(wherePart);"
        if let res = try? await backend.executeSQL(connectionId: connID, sql: countSQL, database: db, schema: schema),
           let raw = res.rows.first?.first ?? nil,
           let count = Int64(raw) {
            if let currentIdx = sqlTabs.firstIndex(where: { $0.id == sqlTabs[idx].id }) {
                sqlTabs[currentIdx].totalRowCount = count
            }
        }
    }

    func toggleSort(column: String) async {
        guard let idx = activeTabIndex, sqlTabs[idx].tableName != nil else { return }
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
        await rebuildTableSQLAndRun()
    }

    func nextPage() async {
        guard let idx = activeTabIndex else { return }
        sqlTabs[idx].pageIndex += 1
        await rebuildTableSQLAndRun()
    }

    func prevPage() async {
        guard let idx = activeTabIndex, sqlTabs[idx].pageIndex > 0 else { return }
        sqlTabs[idx].pageIndex -= 1
        await rebuildTableSQLAndRun()
    }

    func setPageSize(_ size: Int) async {
        guard let idx = activeTabIndex else { return }
        sqlTabs[idx].pageSize = size
        sqlTabs[idx].pageIndex = 0
        await rebuildTableSQLAndRun()
    }

    func applyTableFilter(_ whereExpr: String) async {
        guard let idx = activeTabIndex else { return }
        sqlTabs[idx].filterWhere = whereExpr
        sqlTabs[idx].pageIndex = 0
        await rebuildTableSQLAndRun()
    }

    func switchTableViewMode(_ mode: TableTabMode) async {
        guard let idx = activeTabIndex else { return }
        sqlTabs[idx].viewMode = mode
        if mode == .structure || mode == .ddl {
            await loadCurrentTabIndexesAndDDL()
        }
    }

    func loadCurrentTabIndexesAndDDL() async {
        guard let idx = activeTabIndex,
              let db = sqlTabs[idx].database,
              let table = sqlTabs[idx].tableName
        else { return }
        let connID = sqlTabs[idx].connectionID
        let schema = sqlTabs[idx].schema

        do {
            async let cols = backend.getColumns(connectionId: connID, database: db, schema: schema, table: table)
            async let idxs = backend.listTableIndexes(connectionId: connID, database: db, schema: schema, table: table)
            async let ddl = backend.getTableDDL(connectionId: connID, database: db, schema: schema, table: table)
            let loadedCols = try await cols
            let loadedIdxs = try await idxs
            let loadedDDL = try await ddl
            if let currentIdx = sqlTabs.firstIndex(where: { $0.id == sqlTabs[idx].id }) {
                sqlTabs[currentIdx].columns = loadedCols
                sqlTabs[currentIdx].indexes = loadedIdxs
                sqlTabs[currentIdx].tableDDL = loadedDDL
            }
            columnsByTable[tableCacheKey(connectionID: connID, database: db, schema: schema, table: table)] = loadedCols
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
        guard let idx = sqlTabs.firstIndex(where: { $0.id == tabID }),
              let targetProfile = profile(for: toConnectionID),
              targetProfile.engine.isSQL
        else { return }

        sqlTabs[idx].connectionID = toConnectionID
        sqlTabs[idx].database = nil
        sqlTabs[idx].schema = nil

        if activeTabID == tabID {
            selectedProfileID = toConnectionID
            selectedDatabase = nil
            selectedSchema = nil
        }

        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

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

            let dbs = databasesByConnection[toConnectionID] ?? []
            let defDB = targetProfile.database.trimmingCharacters(in: .whitespacesAndNewlines)
            if !defDB.isEmpty, dbs.contains(where: { $0.name == defDB }) {
                await switchTabDatabase(tabID: tabID, toDatabase: defDB)
            } else {
                statusMessage = "已切换连接至「\(targetProfile.name)」，请选择数据库"
            }
        } catch {
            let formatted = formatError(error)
            errorMessage = formatted
            statusMessage = "切换连接失败"
        }
    }

    func switchTabDatabase(tabID: UUID, toDatabase: String) async {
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
    }

    func selectResultSet(index: Int) {
        guard let idx = activeTabIndex,
              index >= 0,
              index < sqlTabs[idx].resultSets.count
        else { return }
        sqlTabs[idx].activeResultIndex = index
        sqlTabs[idx].result = sqlTabs[idx].resultSets[index].result
        sqlTabs[idx].selectedRowIndex = sqlTabs[idx].result?.rows.isEmpty == false ? 0 : nil
        sqlTabs[idx].pendingEdits = [:]
    }

    func requestOpenFindBar(showReplace: Bool) {
        findBarShowReplace = showReplace
        findBarTriggerToken &+= 1
    }

    // MARK: - SQL 格式化、文件读写、EXPLAIN、执行与高危拦截

    func formatCurrentSQL() {
        guard !sqlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        sqlText = SQLFormatter.format(sqlText)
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
        let stmts = backend.splitSQLStatements(engine: engine(for: tab.connectionID), sql: trimmed)
        let firstStmt = stmts.first ?? trimmed
        let explainSQL = firstStmt.uppercased().hasPrefix("EXPLAIN") ? firstStmt : "EXPLAIN \(firstStmt)"
        await runCurrentSQL(overrideSQL: explainSQL, bypassSafetyCheck: true)
    }

    func runCurrentSQL(
        overrideSQL: String? = nil,
        bypassSafetyCheck: Bool = false,
        connectionIDOverride: String? = nil,
        databaseOverride: String? = nil,
        schemaOverride: String? = nil
    ) async {
        let targetIdx = activeTabIndex
        let connID = connectionIDOverride ?? (targetIdx.map { sqlTabs[$0].connectionID }) ?? selectedProfileID
        guard let connID else { return }
        let db = databaseOverride ?? (targetIdx.map { sqlTabs[$0].database ?? selectedDatabase } ?? selectedDatabase)
        let schema = schemaOverride ?? (targetIdx.map { sqlTabs[$0].schema ?? selectedSchema } ?? selectedSchema)

        let sourceSQL = overrideSQL ?? (targetIdx.map { sqlTabs[$0].sqlText } ?? "")
        let trimmed = sourceSQL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let eng = engine(for: connID)
        if !bypassSafetyCheck, let reason = backend.checkSQLRisk(engine: eng, sql: trimmed) {
            pendingDangerousSQL = trimmed
            pendingDangerousConnectionID = connID
            pendingDangerousDatabase = db
            pendingDangerousSchema = schema
            dangerousSQLReason = reason
            return
        }

        isBusy = true
        errorMessage = nil
        if let idx = targetIdx {
            sqlTabs[idx].errorMessage = nil
        }
        defer { isBusy = false }

        let statements = backend.splitSQLStatements(engine: eng, sql: trimmed)
        let execList = statements.isEmpty ? [trimmed] : statements

        do {
            var collectedResults: [NamedQueryResult] = []
            var lastResult: QueryResultSet?
            var totalAffected: UInt64 = 0
            var totalTimeMs: UInt64 = 0

            for (stmtIdx, stmt) in execList.enumerated() {
                let res = try await backend.executeSQL(
                    connectionId: connID,
                    sql: stmt,
                    database: db,
                    schema: schema
                )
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

                if let idx = targetIdx, idx < sqlTabs.count {
                    // 多条语句时，优先展示第一条带结果集的查询（或最后一条）
                    let preferredIndex = collectedResults.firstIndex(where: { !$0.result.columns.isEmpty }) ?? max(0, collectedResults.count - 1)
                    let displayResult = execList.count > 1
                        ? (collectedResults.indices.contains(preferredIndex) ? collectedResults[preferredIndex].result : combinedResult)
                        : combinedResult
                    sqlTabs[idx].resultSets = execList.count > 1 ? collectedResults : []
                    sqlTabs[idx].activeResultIndex = execList.count > 1 ? preferredIndex : 0
                    sqlTabs[idx].result = displayResult
                    sqlTabs[idx].pendingEdits = [:]
                    sqlTabs[idx].selectedRowIndex = displayResult.rows.isEmpty ? nil : 0
                    let msg: String
                    if execList.count > 1 {
                        msg = "已执行 \(execList.count) 条语句 · 总耗时 \(totalTimeMs) ms"
                    } else {
                        msg = displayResult.columns.isEmpty
                            ? "执行成功 · 影响 \(displayResult.affectedRows) 行 · \(displayResult.executionTimeMs) ms"
                            : "共 \(displayResult.rows.count) 行 · 耗时 \(displayResult.executionTimeMs) ms"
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
            if (upper.contains("DROP ") || upper.contains("CREATE ") || upper.contains("ALTER ") || upper.contains("TRUNCATE ")),
               let db {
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
            let formatted = formatError(error)
            if let idx = targetIdx, idx < sqlTabs.count {
                if sqlTabs[idx].tableName == nil {
                    sqlTabs[idx].result = nil
                    sqlTabs[idx].resultSets = []
                    sqlTabs[idx].activeResultIndex = 0
                    sqlTabs[idx].pendingEdits = [:]
                    sqlTabs[idx].selectedRowIndex = nil
                }
                sqlTabs[idx].errorMessage = formatted
                sqlTabs[idx].statusMessage = "查询出错"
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

    func confirmAndRunDangerousSQL() async {
        let sql = pendingDangerousSQL
        let connID = pendingDangerousConnectionID
        let db = pendingDangerousDatabase
        let schema = pendingDangerousSchema
        clearPendingDangerousSQL()
        await runCurrentSQL(
            overrideSQL: sql,
            bypassSafetyCheck: true,
            connectionIDOverride: connID,
            databaseOverride: db,
            schemaOverride: schema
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
        dangerousSQLReason = nil
    }

    // MARK: - 数据网格内联编辑、插入与删除

    func recordCellEdit(row: Int, col: Int, newValue: String?) {
        guard let idx = activeTabIndex,
              let result = sqlTabs[idx].result,
              row < result.rows.count,
              col < result.rows[row].count
        else { return }

        let coord = CellCoordinate(row: row, col: col)
        let original = result.rows[row][col]
        if newValue == original {
            sqlTabs[idx].pendingEdits.removeValue(forKey: coord)
        } else {
            sqlTabs[idx].pendingEdits[coord] = newValue
        }
    }

    func discardPendingEdits() {
        guard let idx = activeTabIndex else { return }
        sqlTabs[idx].pendingEdits = [:]
        statusMessage = "已放弃未提交的单元格修改"
    }

    func commitPendingEdits() async {
        guard let idx = activeTabIndex,
              let result = sqlTabs[idx].result,
              let db = sqlTabs[idx].database,
              let table = sqlTabs[idx].tableName
        else { return }

        let edits = sqlTabs[idx].pendingEdits
        guard !edits.isEmpty else { return }

        let connID = sqlTabs[idx].connectionID
        let schema = sqlTabs[idx].schema
        let pkColumns = sqlTabs[idx].columns.filter { $0.isPrimaryKey }
        guard !pkColumns.isEmpty else {
            errorMessage = "当前表没有主键，暂不支持安全内联提交，请通过 SQL 编辑器手动更新。"
            return
        }

        let isPG = isPostgreSQL(connectionID: connID)
        let editsByRow = Dictionary(grouping: edits.keys, by: { $0.row })
        var statements: [String] = []

        for (rowIdx, coords) in editsByRow.sorted(by: { $0.key < $1.key }) {
            guard rowIdx < result.rows.count else { continue }
            let row = result.rows[rowIdx]

            let setClauses: [String] = coords.compactMap { coord in
                guard coord.col < result.columns.count else { return nil }
                let colName = quoteIdent(result.columns[coord.col], isPG: isPG)
                let newVal = edits[coord] ?? nil
                return "\(colName) = \(sqlLiteral(newVal))"
            }
            guard !setClauses.isEmpty else { continue }

            let whereClauses: [String] = pkColumns.compactMap { pk in
                guard let pkIdx = result.columns.firstIndex(of: pk.name), pkIdx < row.count else { return nil }
                let colName = quoteIdent(pk.name, isPG: isPG)
                if let val = row[pkIdx] {
                    return "\(colName) = \(sqlLiteral(val))"
                } else {
                    return "\(colName) IS NULL"
                }
            }
            guard whereClauses.count == pkColumns.count else {
                errorMessage = "查询结果中缺少主键列，无法生成安全的 UPDATE 语句。"
                return
            }

            let target = qualifiedTableTarget(connectionID: connID, database: db, schema: schema, tableName: table)
            statements.append("UPDATE \(target) SET \(setClauses.joined(separator: ", ")) WHERE \(whereClauses.joined(separator: " AND "));")
        }

        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        do {
            _ = try await backend.executeSQLTransaction(
                connectionId: connID,
                statements: statements,
                database: db,
                schema: schema
            )
            sqlTabs[idx].pendingEdits = [:]
            statusMessage = "已事务提交 \(statements.count) 条更新"
            await runCurrentSQL(bypassSafetyCheck: true)
        } catch {
            errorMessage = formatError(error)
            statusMessage = "提交修改失败（已回滚）"
        }
    }

    func deleteRow(at rowIdx: Int) async {
        guard let idx = activeTabIndex,
              let result = sqlTabs[idx].result,
              let db = sqlTabs[idx].database,
              let table = sqlTabs[idx].tableName,
              rowIdx >= 0, rowIdx < result.rows.count
        else { return }

        let connID = sqlTabs[idx].connectionID
        let schema = sqlTabs[idx].schema
        let pkColumns = sqlTabs[idx].columns.filter { $0.isPrimaryKey }
        guard !pkColumns.isEmpty else {
            errorMessage = "当前表没有主键，无法安全删除单行。"
            return
        }

        let isPG = isPostgreSQL(connectionID: connID)
        let row = result.rows[rowIdx]
        let whereClauses: [String] = pkColumns.compactMap { pk in
            guard let pkIdx = result.columns.firstIndex(of: pk.name), pkIdx < row.count else { return nil }
            let colName = quoteIdent(pk.name, isPG: isPG)
            if let val = row[pkIdx] {
                return "\(colName) = \(sqlLiteral(val))"
            }
            return "\(colName) IS NULL"
        }
        guard whereClauses.count == pkColumns.count else {
            errorMessage = "查询结果中缺少主键列，无法删除该行。"
            return
        }

        let target = qualifiedTableTarget(connectionID: connID, database: db, schema: schema, tableName: table)
        let finalSQL = isPG
            ? "DELETE FROM \(target) WHERE \(whereClauses.joined(separator: " AND "));"
            : "DELETE FROM \(target) WHERE \(whereClauses.joined(separator: " AND ")) LIMIT 1;"

        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        do {
            _ = try await backend.executeSQL(connectionId: connID, sql: finalSQL, database: db, schema: schema)
            statusMessage = "已删除第 #\(rowIdx + 1) 行"
            await runCurrentSQL(bypassSafetyCheck: true)
            await fetchCurrentTableRowCount()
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
              let db = sqlTabs[idx].database,
              let table = sqlTabs[idx].tableName
        else { return }

        let connID = sqlTabs[idx].connectionID
        let schema = sqlTabs[idx].schema
        let pkColumns = sqlTabs[idx].columns.filter { $0.isPrimaryKey }
        guard !pkColumns.isEmpty else {
            errorMessage = "当前表没有主键，无法安全批量删除行。"
            return
        }

        let isPG = isPostgreSQL(connectionID: connID)
        let target = qualifiedTableTarget(connectionID: connID, database: db, schema: schema, tableName: table)
        var statements: [String] = []

        for rowIdx in uniqueRows {
            guard rowIdx >= 0, rowIdx < result.rows.count else { continue }
            let row = result.rows[rowIdx]
            let whereClauses: [String] = pkColumns.compactMap { pk in
                guard let pkIdx = result.columns.firstIndex(of: pk.name), pkIdx < row.count else { return nil }
                let colName = quoteIdent(pk.name, isPG: isPG)
                if let val = row[pkIdx] {
                    return "\(colName) = \(sqlLiteral(val))"
                }
                return "\(colName) IS NULL"
            }
            guard whereClauses.count == pkColumns.count else {
                errorMessage = "查询结果中缺少主键列，无法批量删除。"
                return
            }
            statements.append(
                isPG
                    ? "DELETE FROM \(target) WHERE \(whereClauses.joined(separator: " AND "));"
                    : "DELETE FROM \(target) WHERE \(whereClauses.joined(separator: " AND ")) LIMIT 1;"
            )
        }

        guard !statements.isEmpty else { return }

        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        do {
            _ = try await backend.executeSQLTransaction(
                connectionId: connID,
                statements: statements,
                database: db,
                schema: schema
            )
            statusMessage = "已事务删除 \(statements.count) 行"
            await runCurrentSQL(bypassSafetyCheck: true)
            await fetchCurrentTableRowCount()
        } catch {
            errorMessage = formatError(error)
            statusMessage = "批量删除行失败（已回滚）"
        }
    }

    func insertRow(values: [String: String]) async {
        guard let idx = activeTabIndex,
              let db = sqlTabs[idx].database,
              let table = sqlTabs[idx].tableName
        else { return }

        let connID = sqlTabs[idx].connectionID
        let schema = sqlTabs[idx].schema
        let isPG = isPostgreSQL(connectionID: connID)
        let nonEmpty = values.filter { !$0.value.isEmpty }
        let target = qualifiedTableTarget(connectionID: connID, database: db, schema: schema, tableName: table)

        let sql: String
        if nonEmpty.isEmpty {
            sql = isPG ? "INSERT INTO \(target) DEFAULT VALUES;" : "INSERT INTO \(target) () VALUES ();"
        } else {
            let orderedCols = sqlTabs[idx].columns.map(\.name).filter { nonEmpty[$0] != nil }
            let colList = orderedCols.map { quoteIdent($0, isPG: isPG) }.joined(separator: ", ")
            let valList = orderedCols.map { colName -> String in
                let raw = nonEmpty[colName] ?? ""
                return raw.uppercased() == "NULL" ? "NULL" : sqlLiteral(raw)
            }.joined(separator: ", ")
            sql = "INSERT INTO \(target) (\(colList)) VALUES (\(valList));"
        }

        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        do {
            _ = try await backend.executeSQL(connectionId: connID, sql: sql, database: db, schema: schema)
            statusMessage = "已插入 1 行新数据"
            await runCurrentSQL(bypassSafetyCheck: true)
            await fetchCurrentTableRowCount()
        } catch {
            errorMessage = formatError(error)
            statusMessage = "插入行失败"
        }
    }

    // MARK: - 导出 CSV / JSON / SQL INSERT

    func exportCurrentResult(format: ExportFormat) {
        guard let result = queryResult else { return }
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

        do {
            if format == .xlsx {
                try XLSXCodec.writeWorkbook(
                    columns: result.columns,
                    rows: result.rows,
                    sheetName: selectedTable ?? "QueryResult",
                    to: url
                )
            } else {
                let connID = activeTab?.connectionID ?? selectedProfileID ?? ""
                let isPG = isPostgreSQL(connectionID: connID)
                let tableIdent = quoteIdent(selectedTable ?? "exported_table", isPG: isPG)
                let content = try renderResult(result, format: format, tableIdent: tableIdent, isPG: isPG)
                try content.write(to: url, atomically: true, encoding: .utf8)
            }
            statusMessage = "已导出至 \(url.lastPathComponent)"
        } catch {
            errorMessage = "导出失败：\(error.localizedDescription)"
        }
    }

    func exportTableData(
        connectionID: String,
        database: String,
        schema: String? = nil,
        tableName: String,
        format: ExportFormat
    ) async {
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        let isPG = isPostgreSQL(connectionID: connectionID)
        let target = qualifiedTableTarget(connectionID: connectionID, database: database, schema: schema, tableName: tableName)

        do {
            let res = try await backend.executeSQL(
                connectionId: connectionID,
                sql: "SELECT * FROM \(target) LIMIT 50000;",
                database: database,
                schema: schema
            )
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "\(tableName).\(format.fileExtension)"
            switch format {
            case .csv: panel.allowedContentTypes = [.commaSeparatedText]
            case .json: panel.allowedContentTypes = [.json]
            case .sqlInsert: panel.allowedContentTypes = [.plainText]
            case .xlsx: panel.allowedContentTypes = [UTType(filenameExtension: "xlsx") ?? .data]
            }
            guard panel.runModal() == .OK, let url = panel.url else { return }

            if format == .xlsx {
                try XLSXCodec.writeWorkbook(
                    columns: res.columns,
                    rows: res.rows,
                    sheetName: tableName,
                    to: url
                )
            } else {
                let content = try renderResult(res, format: format, tableIdent: quoteIdent(tableName, isPG: isPG), isPG: isPG)
                try content.write(to: url, atomically: true, encoding: .utf8)
            }
            statusMessage = "已导出 \(res.rows.count) 行至 \(url.lastPathComponent)"
        } catch {
            errorMessage = formatError(error)
            statusMessage = "导出表数据失败"
        }
    }

    private func renderResult(_ result: QueryResultSet, format: ExportFormat, tableIdent: String, isPG: Bool) throws -> String {
        switch format {
        case .csv:
            let header = result.columns.map(escapeCSV).joined(separator: ",")
            let body = result.rows.map { row in
                row.map { escapeCSV($0 ?? "") }.joined(separator: ",")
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
            let colList = result.columns.map { quoteIdent($0, isPG: isPG) }.joined(separator: ", ")
            let lines = result.rows.map { row -> String in
                let vals = (0..<result.columns.count).map { i -> String in
                    sqlLiteral(i < row.count ? row[i] : nil)
                }
                return "INSERT INTO \(tableIdent) (\(colList)) VALUES (\(vals.joined(separator: ", ")));"
            }
            return lines.joined(separator: "\n") + "\n"
        case .xlsx:
            return ""
        }
    }
}
