import Foundation
import SwiftUI

struct DataTransferTarget: Identifiable, Hashable, Sendable {
    var id: String { "\(sourceConnectionID)::\(sourceDatabase)::\(sourceSchema ?? "")::\(sourceTableName ?? "")" }
    let sourceConnectionID: String
    let sourceDatabase: String
    let sourceSchema: String?
    let sourceTableName: String?
}

enum DataTransferMode: String, CaseIterable, Identifiable {
    case createIfMissingAndInsert = "自动建表并导入"
    case appendExisting = "追加到已有表"
    case truncateAndInsert = "清空目标表后覆盖"

    var id: String { rawValue }
}

enum DataTransferConflictStrategy: String, CaseIterable, Identifiable {
    case insert = "普通写入 (INSERT)"
    case ignore = "冲突跳过 (IGNORE)"
    case upsert = "冲突覆盖 (UPSERT)"

    var id: String { rawValue }
}

struct DataTransferSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState
    let target: DataTransferTarget

    @State private var sourceTables: [String] = []
    @State private var selectedSourceTable: String = ""

    @State private var targetConnectionID: String = ""
    @State private var targetDatabases: [String] = []
    @State private var targetDatabase: String = ""
    @State private var targetSchemas: [String] = ["public"]
    @State private var targetSchema: String = "public"
    @State private var targetTableName: String = ""

    @State private var transferMode: DataTransferMode = .createIfMissingAndInsert
    @State private var conflictStrategy: DataTransferConflictStrategy = .insert
    @State private var batchSize: Int = 500
    @State private var continueOnError: Bool = false

    @State private var isLoadingTargetMeta: Bool = false
    @State private var isRunning: Bool = false
    @State private var runInBackgroundOnDismiss: Bool = false
    @State private var transferTask: Task<Void, Never>? = nil
    @State private var transferredRows: Int64 = 0
    @State private var failedBatches: Int = 0
    @State private var statusMessage: String = ""
    @State private var errorMessage: String? = nil
    @State private var showTruncateConfirm: Bool = false

    private var sourceProfile: ConnectionProfile? {
        appState.profile(for: target.sourceConnectionID)
    }

    private var sqlTargetProfiles: [ConnectionProfile] {
        appState.profiles.filter { $0.engine.isSQL }
    }

    private var targetProfile: ConnectionProfile? {
        appState.profile(for: targetConnectionID)
    }

    private var sourceIsPG: Bool {
        sourceProfile?.engine == .postgresql
    }

    private var targetIsPG: Bool {
        targetProfile?.engine == .postgresql
    }

    private var targetIsConnected: Bool {
        !targetConnectionID.isEmpty && appState.connectedIDs.contains(targetConnectionID)
    }

    private var isSameSourceAndTarget: Bool {
        let trimmedTargetTable = targetTableName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selectedSourceTable.isEmpty, !trimmedTargetTable.isEmpty else { return false }
        let sameConn = targetConnectionID == target.sourceConnectionID
        let sameDB = targetDatabase.caseInsensitiveCompare(target.sourceDatabase) == .orderedSame
        let sameSchema: Bool = {
            if sourceIsPG || targetIsPG {
                let srcSch = (target.sourceSchema?.isEmpty == false ? target.sourceSchema! : "public")
                let dstSch = targetSchema.isEmpty ? "public" : targetSchema
                return srcSch.caseInsensitiveCompare(dstSch) == .orderedSame
            }
            return true
        }()
        let sameTable = trimmedTargetTable.caseInsensitiveCompare(selectedSourceTable) == .orderedSame
        return sameConn && sameDB && sameSchema && sameTable
    }

    private var canStartTransfer: Bool {
        !isRunning
            && !selectedSourceTable.isEmpty
            && targetProfile != nil
            && targetProfile?.isReadOnly != true
            && targetIsConnected
            && !targetDatabase.isEmpty
            && !targetTableName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isSameSourceAndTarget
    }

    @State private var showRunningCloseConfirm: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Label("跨连接表数据传输", systemImage: "arrow.left.arrow.right.square")
                    .font(.title3.weight(.semibold))
                Spacer()
            }
            .padding(16)
            .background(.bar)

            Divider()

            Form {
                Section("源数据表") {
                    LabeledContent("源连接 / 库") {
                        Text("\(sourceProfile?.name ?? target.sourceConnectionID) · \(target.sourceDatabase)\(target.sourceSchema.map { ".\($0)" } ?? "")")
                            .foregroundStyle(.secondary)
                    }
                    Picker("源表", selection: $selectedSourceTable) {
                        ForEach(sourceTables, id: \.self) { tbl in
                            Text(tbl).tag(tbl)
                        }
                    }
                    .disabled(isRunning)
                    .onChange(of: selectedSourceTable) { _, newTable in
                        if targetTableName.isEmpty || sourceTables.contains(targetTableName) {
                            targetTableName = newTable
                        }
                    }
                }

                Section("目标连接与表") {
                    HStack(spacing: 8) {
                        Picker("目标连接", selection: $targetConnectionID) {
                            ForEach(sqlTargetProfiles) { profile in
                                Text("\(profile.name) (\(profile.engine.displayName))\(profile.isReadOnly ? " [只读]" : "")")
                                    .tag(profile.id)
                            }
                        }
                        .disabled(isRunning)
                        .onChange(of: targetConnectionID) { _, _ in
                            Task { await refreshTargetMetadata() }
                        }

                        if let tp = targetProfile, !targetIsConnected {
                            Button("立即连接") {
                                Task {
                                    isLoadingTargetMeta = true
                                    await appState.selectAndConnect(profile: tp)
                                    await refreshTargetMetadata()
                                    isLoadingTargetMeta = false
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(isLoadingTargetMeta || isRunning)
                        }
                    }

                    if targetProfile?.isReadOnly == true {
                        Label("目标连接已启用只读保护，无法写入数据。", systemImage: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    if targetIsConnected {
                        Picker("目标数据库", selection: $targetDatabase) {
                            ForEach(targetDatabases, id: \.self) { db in
                                Text(db).tag(db)
                            }
                        }
                        .disabled(isRunning || isLoadingTargetMeta)
                        .onChange(of: targetDatabase) { _, _ in
                            if targetIsPG {
                                Task { await refreshTargetSchemas() }
                            }
                        }

                        if targetIsPG {
                            Picker("目标 Schema", selection: $targetSchema) {
                                ForEach(targetSchemas, id: \.self) { sch in
                                    Text(sch).tag(sch)
                                }
                            }
                            .disabled(isRunning || isLoadingTargetMeta)
                        }

                        TextField("目标表名", text: $targetTableName, prompt: Text("输入目标表名"))
                            .disabled(isRunning)
                    } else if targetProfile != nil {
                        Text("目标连接尚未建立连接，请点击右侧「立即连接」加载数据库列表。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("传输选项") {
                    Picker("写入模式", selection: $transferMode) {
                        ForEach(DataTransferMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(isRunning)

                    Picker("主键冲突策略", selection: $conflictStrategy) {
                        ForEach(DataTransferConflictStrategy.allCases) { strategy in
                            Text(strategy.rawValue).tag(strategy)
                        }
                    }
                    .disabled(isRunning)

                    Picker("每批写入行数", selection: $batchSize) {
                        Text("100 行 / 批").tag(100)
                        Text("500 行 / 批").tag(500)
                        Text("1000 行 / 批").tag(1000)
                    }
                    .disabled(isRunning)

                    Toggle("单批失败时跳过并继续执行", isOn: $continueOnError)
                        .disabled(isRunning)
                }
            }
            .formStyle(.grouped)

            // 固定在底部操作栏上方的传输进度与结果提示条（无需向下滚动即可立即可见）
            if isRunning || !statusMessage.isEmpty || errorMessage != nil {
                Divider()
                HStack(alignment: .top, spacing: 10) {
                    if isRunning {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.top, 1)
                    } else if errorMessage != nil {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.red)
                            .font(.system(size: 15))
                            .padding(.top, 1)
                    } else {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.system(size: 15))
                            .padding(.top, 1)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text(isRunning ? "正在传输…" : (errorMessage != nil ? "传输失败" : "传输完成"))
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(isRunning ? Color.primary : (errorMessage != nil ? Color.red : Color.green))
                            Text("已传输 \(transferredRows) 行\(failedBatches > 0 ? " · 失败批次 \(failedBatches)" : "")")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        if let errorMessage {
                            Text(errorMessage)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        } else if !statusMessage.isEmpty {
                            Text(statusMessage)
                                .font(.caption)
                                .foregroundStyle(isRunning ? Color.secondary : Color.green)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(
                    errorMessage != nil
                        ? Color.red.opacity(0.08)
                        : (isRunning ? Color.accentColor.opacity(0.07) : Color.green.opacity(0.09))
                )
            }

            Divider()

            HStack {
                if isRunning {
                    Button(role: .destructive) {
                        transferTask?.cancel()
                        transferTask = nil
                    } label: {
                        Label("中止传输", systemImage: "stop.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)

                    Button {
                        runInBackgroundOnDismiss = true
                        dismiss()
                    } label: {
                        Label("后台运行", systemImage: "arrow.down.right.and.arrow.up.left")
                    }
                    .buttonStyle(.bordered)
                    .help("关闭窗口并在右上角「后台任务中心」继续追踪进度")
                }
                Spacer()
                Button("关闭") {
                    if isRunning {
                        showRunningCloseConfirm = true
                    } else {
                        dismiss()
                    }
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    if transferMode == .truncateAndInsert {
                        showTruncateConfirm = true
                    } else {
                        startTransfer()
                    }
                } label: {
                    Label("开始传输", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canStartTransfer)
            }
            .padding(14)
            if isSameSourceAndTarget {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text("源表与目标表不能为同一连接、同一库下的同一张表，请修改目标表名或目标库。")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }
        }
        .frame(width: 600, height: 610)
        .interactiveDismissDisabled(isRunning)
        .alert("数据传输正在进行中", isPresented: $showRunningCloseConfirm) {
            Button("继续等待", role: .cancel) {}
            Button("转入后台继续") {
                runInBackgroundOnDismiss = true
                dismiss()
            }
            Button("中止并关闭", role: .destructive) {
                transferTask?.cancel()
                dismiss()
            }
        } message: {
            Text("当前正在向目标表传输数据。你可以转入后台继续执行，或中止本次传输。")
        }
        .alert("确认清空目标表并覆盖？", isPresented: $showTruncateConfirm) {
            Button("取消", role: .cancel) {}
            Button("确认清空并开始传输", role: .destructive) {
                startTransfer()
            }
        } message: {
            Text("将先清空目标表「\(targetTableName)」（\(targetProfile?.name ?? "") / \(targetDatabase)）中的全部现有数据，再从「\(selectedSourceTable)」导入。此操作不可撤销。")
        }
        .task(id: target.id) {
            await initializeForm()
        }
        .onDisappear {
            if !runInBackgroundOnDismiss {
                transferTask?.cancel()
            }
        }
    }

    private func initializeForm() async {
        do {
            let list = try await appState.backend.listTables(
                connectionId: target.sourceConnectionID,
                database: target.sourceDatabase,
                schema: target.sourceSchema
            )
            sourceTables = list.filter { !$0.tableType.uppercased().contains("VIEW") }.map(\.name)
            if let preset = target.sourceTableName, !preset.isEmpty {
                selectedSourceTable = preset
            } else {
                selectedSourceTable = sourceTables.first ?? ""
            }
            targetTableName = selectedSourceTable
        } catch {
            errorMessage = "加载源表列表失败：\(error.localizedDescription)"
        }

        if let preferredOther = sqlTargetProfiles.first(where: { $0.id != target.sourceConnectionID && !$0.isReadOnly }) {
            targetConnectionID = preferredOther.id
        } else if let fallback = sqlTargetProfiles.first(where: { !$0.isReadOnly }) ?? sqlTargetProfiles.first {
            targetConnectionID = fallback.id
        }
        await refreshTargetMetadata()
    }

    private func refreshTargetMetadata() async {
        guard !targetConnectionID.isEmpty, targetIsConnected else {
            targetDatabases = []
            targetDatabase = ""
            return
        }
        isLoadingTargetMeta = true
        defer { isLoadingTargetMeta = false }

        do {
            let dbs = try await appState.backend.listDatabases(connectionId: targetConnectionID)
            targetDatabases = dbs.map(\.name)
            if !targetDatabases.contains(targetDatabase) {
                targetDatabase = targetProfile?.database.isEmpty == false && targetDatabases.contains(targetProfile!.database)
                    ? targetProfile!.database
                    : (targetDatabases.first ?? "")
            }
            if targetIsPG {
                await refreshTargetSchemas()
            }
        } catch {
            errorMessage = "读取目标数据库列表失败：\(error.localizedDescription)"
        }
    }

    private func refreshTargetSchemas() async {
        guard targetIsPG, !targetDatabase.isEmpty else { return }
        do {
            let schemas = try await appState.backend.listSchemas(
                connectionId: targetConnectionID,
                database: targetDatabase
            )
            targetSchemas = schemas.isEmpty ? ["public"] : schemas
            if !targetSchemas.contains(targetSchema) {
                targetSchema = targetSchemas.contains("public") ? "public" : (targetSchemas.first ?? "public")
            }
        } catch {
            targetSchemas = ["public"]
            targetSchema = "public"
        }
    }

    private func startTransfer() {
        let srcConn = target.sourceConnectionID
        let srcDB = target.sourceDatabase
        let srcSch = target.sourceSchema
        let srcTbl = selectedSourceTable
        let srcPG = sourceIsPG

        let dstConn = targetConnectionID
        let dstDB = targetDatabase
        let dstSch: String? = targetIsPG ? targetSchema : nil
        let dstTbl = targetTableName.trimmingCharacters(in: .whitespacesAndNewlines)
        let dstPG = targetIsPG

        let mode = transferMode
        let strategy = conflictStrategy
        let batch = max(50, batchSize)
        let skipErrors = continueOnError
        let srcEngine = sourceProfile?.engine ?? .mysql
        let dstEngine = targetProfile?.engine ?? .mysql
        let srcDoubleQuotes = srcEngine.usesDoubleQuoteIdentifiers
        let dstDoubleQuotes = dstEngine.usesDoubleQuoteIdentifiers
        let backend = appState.backend

        runInBackgroundOnDismiss = false
        isRunning = true
        transferredRows = 0
        failedBatches = 0
        errorMessage = nil
        statusMessage = "正在准备目标表结构…"

        let bgTaskID = appState.registerTrackedTask(
            title: "数据传输 \(srcTbl) → \(dstTbl)",
            kind: "数据传输",
            detail: "正在准备目标表结构…"
        )

        let task = Task {
            let started = Date()
            do {
                let srcQualified = SQLBuilder.qualifiedTableTarget(
                    engine: srcEngine,
                    database: srcDB,
                    schema: srcSch,
                    tableName: srcTbl
                )
                let dstQualified = SQLBuilder.qualifiedTableTarget(
                    engine: dstEngine,
                    database: dstDB,
                    schema: dstSch,
                    tableName: dstTbl
                )

                // 1. 拉取源表列元数据（用于建表、主键确定性分页排序与 UPSERT 冲突键）
                let srcCols = (try? await backend.getColumns(
                    connectionId: srcConn,
                    database: srcDB,
                    schema: srcSch,
                    table: srcTbl
                )) ?? []
                let pkColSet = Set(srcCols.filter(\.isPrimaryKey).map { $0.name.lowercased() })
                let pkOrderClause: String = {
                    let pks = srcCols.filter(\.isPrimaryKey).map { SQLBuilder.quoteIdent($0.name, isPG: srcDoubleQuotes) }
                    return pks.isEmpty ? "" : " ORDER BY \(pks.joined(separator: ", "))"
                }()

                // 可选建表或清空
                if mode == .createIfMissingAndInsert {
                    if !srcCols.isEmpty {
                        let createSQL = Self.buildCreateTableIfNotExistsSQL(
                            targetQualified: dstQualified,
                            columns: srcCols,
                            sourceIsPG: srcPG,
                            targetIsPG: dstPG,
                            targetDoubleQuotes: dstDoubleQuotes
                        )
                        _ = try await backend.executeSQL(
                            connectionId: dstConn,
                            sql: createSQL,
                            database: dstDB,
                            schema: dstSch,
                            queryId: nil,
                            maxRows: nil
                        )
                    }
                } else if mode == .truncateAndInsert {
                    statusMessage = "正在清空目标表 \(dstTbl)…"
                    appState.updateBackgroundTask(bgTaskID, progress: nil, detail: "正在清空目标表 \(dstTbl)…")
                    let clearSQL = dstEngine == .sqlite
                        ? "DELETE FROM \(dstQualified)"
                        : "TRUNCATE TABLE \(dstQualified)"
                    _ = try await backend.executeSQL(
                        connectionId: dstConn,
                        sql: clearSQL,
                        database: dstDB,
                        schema: dstSch,
                        queryId: nil,
                        maxRows: nil
                    )
                }

                // 2. 分页读取源表并批量写入目标表
                statusMessage = "正在传输数据…"
                appState.updateBackgroundTask(bgTaskID, progress: nil, detail: "正在传输数据…")
                let pageSize = 2000
                var offset = 0

                while true {
                    try Task.checkCancellation()
                    let pageSQL = "SELECT * FROM \(srcQualified)\(pkOrderClause) LIMIT \(pageSize) OFFSET \(offset)"
                    let page = try await backend.executeSQL(
                        connectionId: srcConn,
                        sql: pageSQL,
                        database: srcDB,
                        schema: srcSch,
                        queryId: nil,
                        maxRows: UInt32(pageSize)
                    )
                    guard !page.rows.isEmpty, !page.columns.isEmpty else { break }

                    let colIndices = page.columns.indices.filter { page.columns[$0] != "__dbx_ctid" && page.columns[$0] != "__dbx_rowid" }
                    let exportColNames = colIndices.map { page.columns[$0] }
                    let colListSQL = exportColNames
                        .map { SQLBuilder.quoteIdent($0, isPG: dstDoubleQuotes) }
                        .joined(separator: ", ")

                    let insertPrefix: String
                    let insertSuffix: String
                    switch strategy {
                    case .insert:
                        insertPrefix = "INSERT INTO"
                        insertSuffix = ""
                    case .ignore:
                        if dstEngine == .postgresql {
                            insertPrefix = "INSERT INTO"
                            insertSuffix = " ON CONFLICT DO NOTHING"
                        } else if dstEngine == .sqlite {
                            insertPrefix = "INSERT OR IGNORE INTO"
                            insertSuffix = ""
                        } else {
                            insertPrefix = "INSERT IGNORE INTO"
                            insertSuffix = ""
                        }
                    case .upsert:
                        let pkCols = exportColNames.filter { pkColSet.contains($0.lowercased()) }
                        let updateCols = exportColNames.filter { !pkColSet.contains($0.lowercased()) }
                        if dstEngine == .postgresql || dstEngine == .sqlite {
                            insertPrefix = "INSERT INTO"
                            if !pkCols.isEmpty {
                                let conflictTarget = pkCols.map { SQLBuilder.quoteIdent($0, isPG: dstDoubleQuotes) }.joined(separator: ", ")
                                if updateCols.isEmpty {
                                    insertSuffix = " ON CONFLICT (\(conflictTarget)) DO NOTHING"
                                } else {
                                    let sets = updateCols.map { col in
                                        let q = SQLBuilder.quoteIdent(col, isPG: dstDoubleQuotes)
                                        return "\(q) = EXCLUDED.\(q)"
                                    }.joined(separator: ", ")
                                    insertSuffix = " ON CONFLICT (\(conflictTarget)) DO UPDATE SET \(sets)"
                                }
                            } else {
                                insertSuffix = " ON CONFLICT DO NOTHING"
                            }
                        } else {
                            if !updateCols.isEmpty {
                                insertPrefix = "INSERT INTO"
                                let sets = updateCols.map { col in
                                    let q = SQLBuilder.quoteIdent(col, isPG: false)
                                    return "\(q) = VALUES(\(q))"
                                }.joined(separator: ", ")
                                insertSuffix = " ON DUPLICATE KEY UPDATE \(sets)"
                            } else {
                                insertPrefix = "INSERT IGNORE INTO"
                                insertSuffix = ""
                            }
                        }
                    }

                    var batchStart = 0
                    while batchStart < page.rows.count {
                        try Task.checkCancellation()
                        let batchEnd = min(batchStart + batch, page.rows.count)
                        var tuples: [String] = []
                        tuples.reserveCapacity(batchEnd - batchStart)
                        for r in batchStart..<batchEnd {
                            let row = page.rows[r]
                            let vals = colIndices.map { cIdx -> String in
                                let val = cIdx < row.count ? row[cIdx] : nil
                                return SQLBuilder.sqlLiteral(val, isPG: dstDoubleQuotes)
                            }.joined(separator: ", ")
                            tuples.append("(\(vals))")
                        }
                        let insertSQL = "\(insertPrefix) \(dstQualified) (\(colListSQL)) VALUES \(tuples.joined(separator: ", "))\(insertSuffix)"
                        do {
                            _ = try await backend.executeSQL(
                                connectionId: dstConn,
                                sql: insertSQL,
                                database: dstDB,
                                schema: dstSch,
                                queryId: nil,
                                maxRows: nil
                            )
                            transferredRows += Int64(batchEnd - batchStart)
                        } catch {
                            if skipErrors {
                                failedBatches += 1
                            } else {
                                throw error
                            }
                        }
                        batchStart = batchEnd
                    }

                    appState.updateBackgroundTask(
                        bgTaskID,
                        progress: nil,
                        detail: "已传输 \(transferredRows) 行\(failedBatches > 0 ? " · 失败批次 \(failedBatches)" : "")"
                    )

                    if page.rows.count < pageSize {
                        break
                    }
                    offset += pageSize
                }

                let elapsed = String(format: "%.2f", Date().timeIntervalSince(started))
                let doneMsg = "传输完成！共写入 \(transferredRows) 行到 \(dstDB).\(dstTbl)（耗时 \(elapsed)s）。"
                isRunning = false
                statusMessage = doneMsg
                appState.statusMessage = "跨库传输完成：\(srcTbl) → \(dstTbl)（\(transferredRows) 行）"
                appState.finishBackgroundTask(bgTaskID, status: .completed, detail: doneMsg)
                await appState.loadDatabaseObjects(
                    connectionID: dstConn,
                    database: dstDB,
                    schema: dstSch,
                    forceRefresh: true
                )
            } catch is CancellationError {
                isRunning = false
                let cancelMsg = "传输已中止（已写入 \(transferredRows) 行）。"
                statusMessage = cancelMsg
                appState.finishBackgroundTask(bgTaskID, status: .cancelled, detail: cancelMsg)
            } catch {
                isRunning = false
                let err = "传输失败：\(appState.formatError(error))"
                errorMessage = err
                appState.finishBackgroundTask(bgTaskID, status: .failed, detail: err)
            }
        }
        transferTask = task
        appState.attachHandle(task, toBackgroundTask: bgTaskID)
    }

    private static func buildCreateTableIfNotExistsSQL(
        targetQualified: String,
        columns: [ColumnMetadata],
        sourceIsPG: Bool,
        targetIsPG: Bool,
        targetDoubleQuotes: Bool = false
    ) -> String {
        var defs: [String] = []
        var pkCols: [String] = []
        let useDouble = targetIsPG || targetDoubleQuotes
        for col in columns {
            let quoted = SQLBuilder.quoteIdent(col.name, isPG: useDouble)
            let mappedType = mapColumnType(col.dataType, sourceIsPG: sourceIsPG, targetIsPG: targetIsPG)
            let nullClause = col.isNullable ? "" : " NOT NULL"
            defs.append("    \(quoted) \(mappedType)\(nullClause)")
            if col.isPrimaryKey {
                pkCols.append(quoted)
            }
        }
        if !pkCols.isEmpty {
            defs.append("    PRIMARY KEY (\(pkCols.joined(separator: ", ")))")
        }
        return "CREATE TABLE IF NOT EXISTS \(targetQualified) (\n\(defs.joined(separator: ",\n"))\n)"
    }

    private static func mapColumnType(_ raw: String, sourceIsPG: Bool, targetIsPG: Bool) -> String {
        if sourceIsPG == targetIsPG {
            return raw.isEmpty ? (targetIsPG ? "TEXT" : "TEXT") : raw
        }
        let low = raw.lowercased()
        if targetIsPG {
            // MySQL 的 tinyint(1) 经常用于状态码/枚举（如 1/2/3），映射到 PG SMALLINT 避免写入非 0/1 值时报 invalid input syntax for type boolean
            if low == "bool" || low == "boolean" || low == "bit(1)" { return "BOOLEAN" }
            if low.contains("bigint") { return "BIGINT" }
            if low.contains("smallint") || low.contains("tinyint") { return "SMALLINT" }
            if low.contains("int") {
                return low.contains("unsigned") ? "BIGINT" : "INTEGER"
            }
            if low.contains("double") { return "DOUBLE PRECISION" }
            if low.contains("float") { return "REAL" }
            if low.contains("decimal") || low.contains("numeric") { return "NUMERIC" }
            if low.contains("datetime") || low.contains("timestamp") { return "TIMESTAMP" }
            if low == "date" { return "DATE" }
            if low.contains("json") { return "JSONB" }
            if low.contains("blob") || low.contains("binary") { return "BYTEA" }
            if low.contains("varchar") {
                if let range = raw.range(of: #"varchar\s*\(\s*\d+\s*\)"#, options: [.regularExpression, .caseInsensitive]) {
                    return String(raw[range]).uppercased()
                }
                return "VARCHAR"
            }
            return "TEXT"
        } else {
            if low.contains("bool") { return "TINYINT(1)" }
            if low.contains("bigint") || low == "int8" { return "BIGINT" }
            if low.contains("smallint") || low == "int2" { return "SMALLINT" }
            if low.contains("int") { return "INT" }
            if low.contains("double") || low == "float8" { return "DOUBLE" }
            if low.contains("real") || low == "float4" { return "FLOAT" }
            if low.contains("numeric") || low.contains("decimal") { return "DECIMAL(38, 10)" }
            if low.contains("timestamp") { return "DATETIME" }
            if low == "date" { return "DATE" }
            if low.contains("json") { return "JSON" }
            if low.contains("bytea") { return "LONGBLOB" }
            if low.contains("character varying") {
                return raw.replacingOccurrences(of: "character varying", with: "VARCHAR", options: .caseInsensitive)
            }
            if low.contains("uuid") { return "VARCHAR(36)" }
            return "TEXT"
        }
    }
}
