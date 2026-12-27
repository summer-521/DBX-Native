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
    @State private var batchSize: Int = 500
    @State private var continueOnError: Bool = false

    @State private var isLoadingTargetMeta: Bool = false
    @State private var isRunning: Bool = false
    @State private var transferTask: Task<Void, Never>? = nil
    @State private var transferredRows: Int64 = 0
    @State private var failedBatches: Int = 0
    @State private var statusMessage: String = ""
    @State private var errorMessage: String? = nil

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

    private var canStartTransfer: Bool {
        !isRunning
            && !selectedSourceTable.isEmpty
            && targetProfile != nil
            && targetProfile?.isReadOnly != true
            && targetIsConnected
            && !targetDatabase.isEmpty
            && !targetTableName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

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

                    Picker("每批写入行数", selection: $batchSize) {
                        Text("100 行 / 批").tag(100)
                        Text("500 行 / 批").tag(500)
                        Text("1000 行 / 批").tag(1000)
                    }
                    .disabled(isRunning)

                    Toggle("单批失败时跳过并继续执行", isOn: $continueOnError)
                        .disabled(isRunning)
                }

                if isRunning || !statusMessage.isEmpty || errorMessage != nil {
                    Section("传输进度") {
                        HStack(spacing: 10) {
                            if isRunning {
                                ProgressView().controlSize(.small)
                            }
                            Text("已传输 \(transferredRows) 行\(failedBatches > 0 ? "（失败批次 \(failedBatches)）" : "")")
                                .font(.callout.monospacedDigit())
                        }
                        if !statusMessage.isEmpty {
                            Text(statusMessage)
                                .font(.caption)
                                .foregroundStyle(errorMessage == nil ? .green : .secondary)
                        }
                        if let errorMessage {
                            Text(errorMessage)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
            }
            .formStyle(.grouped)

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
                }
                Spacer()
                Button("关闭") {
                    transferTask?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    startTransfer()
                } label: {
                    Label("开始传输", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canStartTransfer)
            }
            .padding(14)
        }
        .frame(width: 600, height: 590)
        .task(id: target.id) {
            await initializeForm()
        }
        .onDisappear {
            transferTask?.cancel()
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
        let batch = max(50, batchSize)
        let skipErrors = continueOnError
        let backend = appState.backend

        isRunning = true
        transferredRows = 0
        failedBatches = 0
        errorMessage = nil
        statusMessage = "正在准备目标表结构…"

        transferTask = Task {
            let started = Date()
            do {
                let srcQualified = SQLBuilder.qualifiedTableTarget(
                    isPG: srcPG,
                    database: srcDB,
                    schema: srcSch,
                    tableName: srcTbl
                )
                let dstQualified = SQLBuilder.qualifiedTableTarget(
                    isPG: dstPG,
                    database: dstDB,
                    schema: dstSch,
                    tableName: dstTbl
                )

                // 1. 可选建表或清空
                if mode == .createIfMissingAndInsert {
                    let cols = try await backend.getColumns(
                        connectionId: srcConn,
                        database: srcDB,
                        schema: srcSch,
                        table: srcTbl
                    )
                    if !cols.isEmpty {
                        let createSQL = Self.buildCreateTableIfNotExistsSQL(
                            targetQualified: dstQualified,
                            columns: cols,
                            sourceIsPG: srcPG,
                            targetIsPG: dstPG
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
                    _ = try await backend.executeSQL(
                        connectionId: dstConn,
                        sql: "TRUNCATE TABLE \(dstQualified)",
                        database: dstDB,
                        schema: dstSch,
                        queryId: nil,
                        maxRows: nil
                    )
                }

                // 2. 分页读取源表并批量写入目标表
                statusMessage = "正在传输数据…"
                let pageSize = 2000
                var offset = 0

                while true {
                    try Task.checkCancellation()
                    let pageSQL = "SELECT * FROM \(srcQualified) LIMIT \(pageSize) OFFSET \(offset)"
                    let page = try await backend.executeSQL(
                        connectionId: srcConn,
                        sql: pageSQL,
                        database: srcDB,
                        schema: srcSch,
                        queryId: nil,
                        maxRows: UInt32(pageSize)
                    )
                    guard !page.rows.isEmpty, !page.columns.isEmpty else { break }

                    let colIndices = page.columns.indices.filter { page.columns[$0] != "__dbx_ctid" }
                    let colListSQL = colIndices
                        .map { SQLBuilder.quoteIdent(page.columns[$0], isPG: dstPG) }
                        .joined(separator: ", ")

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
                                return SQLBuilder.sqlLiteral(val, isPG: dstPG)
                            }.joined(separator: ", ")
                            tuples.append("(\(vals))")
                        }
                        let insertSQL = "INSERT INTO \(dstQualified) (\(colListSQL)) VALUES \(tuples.joined(separator: ", "))"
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

                    if page.rows.count < pageSize {
                        break
                    }
                    offset += pageSize
                }

                let elapsed = String(format: "%.2f", Date().timeIntervalSince(started))
                isRunning = false
                statusMessage = "传输完成！共写入 \(transferredRows) 行到 \(dstDB).\(dstTbl)（耗时 \(elapsed)s）。"
                appState.statusMessage = "跨库传输完成：\(srcTbl) → \(dstTbl)（\(transferredRows) 行）"
                await appState.loadDatabaseObjects(
                    connectionID: dstConn,
                    database: dstDB,
                    schema: dstSch,
                    forceRefresh: true
                )
            } catch is CancellationError {
                isRunning = false
                statusMessage = "传输已中止（已写入 \(transferredRows) 行）。"
            } catch {
                isRunning = false
                errorMessage = "传输失败：\(error.localizedDescription)"
            }
        }
    }

    private static func buildCreateTableIfNotExistsSQL(
        targetQualified: String,
        columns: [ColumnMetadata],
        sourceIsPG: Bool,
        targetIsPG: Bool
    ) -> String {
        var defs: [String] = []
        var pkCols: [String] = []
        for col in columns {
            let quoted = SQLBuilder.quoteIdent(col.name, isPG: targetIsPG)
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
            if low.contains("tinyint(1)") || low == "bool" || low == "boolean" { return "BOOLEAN" }
            if low.contains("bigint") { return "BIGINT" }
            if low.contains("smallint") || low.contains("tinyint") { return "SMALLINT" }
            if low.contains("int") { return "INTEGER" }
            if low.contains("double") { return "DOUBLE PRECISION" }
            if low.contains("float") { return "REAL" }
            if low.contains("decimal") || low.contains("numeric") { return "NUMERIC" }
            if low.contains("datetime") || low.contains("timestamp") { return "TIMESTAMP" }
            if low == "date" { return "DATE" }
            if low.contains("json") { return "JSONB" }
            if low.contains("blob") || low.contains("binary") { return "BYTEA" }
            if low.contains("varchar") { return raw }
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
