import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct DatabaseBackupTarget: Identifiable, Hashable, Sendable {
    var id: String { "\(connectionID)::\(database)::\(schema ?? "")" }
    let connectionID: String
    let database: String
    let schema: String?
}

enum BackupContentMode: String, CaseIterable, Identifiable {
    case schemaAndData = "结构和数据"
    case schemaOnly = "仅结构 (DDL)"
    case dataOnly = "仅数据 (INSERT)"

    var id: String { rawValue }
    var includeSchema: Bool { self != .dataOnly }
    var includeData: Bool { self != .schemaOnly }
}

private struct BackupTableOption: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let estimatedRows: Int64?
    var includeSchema: Bool = true
    var includeData: Bool = true
}

struct DatabaseBackupSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState
    let target: DatabaseBackupTarget

    @State private var tables: [BackupTableOption] = []
    @State private var isLoadingTables: Bool = true
    @State private var searchText: String = ""

    @State private var contentMode: BackupContentMode = .schemaAndData
    @State private var includeDropTable: Bool = true
    @State private var disableForeignKeys: Bool = true
    @State private var wrapInSingleTransaction: Bool = true
    @State private var batchInsertSize: Int = 500
    @State private var excludeLargeTables: Bool = false
    @State private var largeTableThreshold: Int64 = 100_000

    @State private var isRunning: Bool = false
    @State private var showRunningCloseConfirm: Bool = false
    @State private var runInBackgroundOnDismiss: Bool = false
    @State private var backupTask: Task<Void, Never>? = nil
    @State private var completedTables: Int = 0
    @State private var totalSelectedTables: Int = 0
    @State private var exportedRowCount: Int64 = 0
    @State private var writtenBytes: Int64 = 0
    @State private var currentTableName: String = ""
    @State private var statusText: String = ""
    @State private var errorText: String? = nil
    @State private var outputFileURL: URL? = nil

    private var isPG: Bool {
        appState.isPostgreSQL(connectionID: target.connectionID)
    }

    private var filteredTableIndices: [Int] {
        let kw = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return tables.indices.filter { idx in
            kw.isEmpty || tables[idx].name.lowercased().contains(kw)
        }
    }

    private var activeTableCount: Int {
        tables.filter { tbl in
            (contentMode.includeSchema && tbl.includeSchema) || (contentMode.includeData && tbl.includeData)
        }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Label("整库 / 多表逻辑备份", systemImage: "externaldrive.badge.checkmark")
                    .font(.title3.weight(.semibold))
                Text("\(target.database)\(target.schema.map { ".\($0)" } ?? "")")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("已选 \(activeTableCount) / \(tables.count) 张表")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(16)
            .background(.bar)

            Divider()

            HSplitView {
                // 左侧：表选择列表
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        HStack(spacing: 5) {
                            Image(systemName: "magnifyingglass")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField("筛选表名…", text: $searchText)
                                .textFieldStyle(.plain)
                                .font(.callout)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.7))

                        Button("全选") { setAllTables(selected: true) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        Button("全不选") { setAllTables(selected: false) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    .padding(10)
                    .background(.bar.opacity(0.6))
                    .disabled(isRunning)

                    Divider()

                    if isLoadingTables {
                        VStack(spacing: 8) {
                            ProgressView()
                            Text("正在加载数据表与估算行数…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if tables.isEmpty {
                        ContentUnavailableView(
                            "暂无可备份的数据表",
                            systemImage: "tablecells",
                            description: Text("当前数据库/Schema 下未找到普通数据表。")
                        )
                    } else {
                        List {
                            ForEach(filteredTableIndices, id: \.self) { idx in
                                let item = tables[idx]
                                HStack(spacing: 8) {
                                    Toggle("", isOn: Binding(
                                        get: {
                                            (contentMode.includeSchema && tables[idx].includeSchema)
                                                || (contentMode.includeData && tables[idx].includeData)
                                        },
                                        set: { newVal in
                                            tables[idx].includeSchema = newVal
                                            tables[idx].includeData = newVal
                                        }
                                    ))
                                    .labelsHidden()
                                    .disabled(isRunning)

                                    Image(systemName: "tablecells")
                                        .font(.caption)
                                        .foregroundStyle(.green)

                                    Text(item.name)
                                        .font(.callout)
                                        .lineLimit(1)

                                    Spacer()

                                    if let est = item.estimatedRows {
                                        let isLarge = excludeLargeTables && est >= largeTableThreshold
                                        Text("≈\(formatRowCount(est)) 行")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(isLarge ? .orange : .secondary)
                                    }

                                    if contentMode == .schemaAndData && item.includeSchema {
                                        Toggle("含数据", isOn: $tables[idx].includeData)
                                            .toggleStyle(.checkbox)
                                            .font(.caption2)
                                            .disabled(isRunning)
                                    }
                                }
                                .padding(.vertical, 1)
                            }
                        }
                    }
                }
                .frame(minWidth: 360, idealWidth: 420)

                // 右侧：备份选项与进度
                VStack(spacing: 0) {
                    Form {
                        Section("备份内容") {
                            Picker("备份模式", selection: $contentMode) {
                                ForEach(BackupContentMode.allCases) { mode in
                                    Text(mode.rawValue).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                            .disabled(isRunning)

                            if contentMode.includeSchema {
                                Toggle("附加 DROP TABLE IF EXISTS", isOn: $includeDropTable)
                                    .disabled(isRunning)
                            }

                            Toggle(
                                isPG
                                    ? "导入期间禁用触发器与外键 (session_replication_role=replica)"
                                    : (appState.engine(for: target.connectionID) == .sqlite
                                        ? "导入期间关闭外键检查 (PRAGMA foreign_keys=OFF)"
                                        : "导入期间关闭外键检查 (FOREIGN_KEY_CHECKS=0)"),
                                isOn: $disableForeignKeys
                            )
                            .disabled(isRunning)

                            Toggle("单事务包裹 (BEGIN / COMMIT)", isOn: $wrapInSingleTransaction)
                                .disabled(isRunning)
                        }

                        if contentMode.includeData {
                            Section("数据导出策略") {
                                Picker("批量 INSERT 行数", selection: $batchInsertSize) {
                                    Text("100 行 / 条").tag(100)
                                    Text("500 行 / 条").tag(500)
                                    Text("1000 行 / 条").tag(1000)
                                    Text("2000 行 / 条").tag(2000)
                                }
                                .disabled(isRunning)

                                Toggle("自动跳过大表数据（仅保留结构）", isOn: $excludeLargeTables)
                                    .disabled(isRunning)
                                    .onChange(of: excludeLargeTables) { _, enabled in
                                        if enabled { applyLargeTableExclusion() }
                                    }

                                if excludeLargeTables {
                                    Picker("大表阈值", selection: $largeTableThreshold) {
                                        Text("≥ 1 万行").tag(Int64(10_000))
                                        Text("≥ 10 万行").tag(Int64(100_000))
                                        Text("≥ 50 万行").tag(Int64(500_000))
                                        Text("≥ 100 万行").tag(Int64(1_000_000))
                                    }
                                    .disabled(isRunning)
                                    .onChange(of: largeTableThreshold) { _, _ in
                                        applyLargeTableExclusion()
                                    }
                                }
                            }
                        }

                        if isRunning || !statusText.isEmpty || errorText != nil {
                            Section("执行进度") {
                                if totalSelectedTables > 0 {
                                    ProgressView(value: Double(completedTables), total: Double(max(1, totalSelectedTables)))
                                }
                                if !currentTableName.isEmpty && isRunning {
                                    LabeledContent("当前处理") {
                                        Text(currentTableName)
                                            .font(.caption.monospaced())
                                    }
                                }
                                LabeledContent("进度统计") {
                                    Text("\(completedTables)/\(totalSelectedTables) 表 · \(exportedRowCount) 行 · \(ByteCountFormatter.string(fromByteCount: writtenBytes, countStyle: .file))")
                                        .font(.caption.monospacedDigit())
                                }
                                if !statusText.isEmpty {
                                    Text(statusText)
                                        .font(.caption)
                                        .foregroundStyle(errorText == nil ? .green : .secondary)
                                }
                                if let errorText {
                                    Text(errorText)
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                }
                                if let outputFileURL, !isRunning {
                                    Button("在 Finder 中显示备份文件") {
                                        NSWorkspace.shared.activateFileViewerSelecting([outputFileURL])
                                    }
                                    .buttonStyle(.link)
                                    .font(.caption)
                                }
                            }
                        }
                    }
                    .formStyle(.grouped)
                }
                .frame(minWidth: 340, idealWidth: 390)
            }

            Divider()

            HStack {
                if isRunning {
                    Button(role: .destructive) {
                        cancelBackup()
                    } label: {
                        Label("中止备份", systemImage: "stop.circle.fill")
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
                    startBackupFlow()
                } label: {
                    Label("选择文件并开始备份…", systemImage: "arrow.down.doc")
                }
                .buttonStyle(.borderedProminent)
                .disabled(isRunning || isLoadingTables || activeTableCount == 0)
            }
            .padding(14)
        }
        .frame(minWidth: 780, minHeight: 560)
        .interactiveDismissDisabled(isRunning)
        .alert("数据库备份正在进行中", isPresented: $showRunningCloseConfirm) {
            Button("继续等待", role: .cancel) {}
            Button("转入后台继续") {
                runInBackgroundOnDismiss = true
                dismiss()
            }
            Button("中止并关闭", role: .destructive) {
                cancelBackup()
                dismiss()
            }
        } message: {
            Text("当前正在导出数据库备份。你可以转入后台继续执行，或中止本次备份（未完成文件将以 .partial 后缀保留）。")
        }
        .task(id: target.id) {
            await loadTablesAndEstimates()
        }
        .onDisappear {
            if !runInBackgroundOnDismiss {
                backupTask?.cancel()
            }
        }
    }

    private func setAllTables(selected: Bool) {
        for idx in tables.indices {
            tables[idx].includeSchema = selected
            tables[idx].includeData = selected
        }
        if selected && excludeLargeTables {
            applyLargeTableExclusion()
        }
    }

    private func applyLargeTableExclusion() {
        for idx in tables.indices {
            if let est = tables[idx].estimatedRows, est >= largeTableThreshold {
                tables[idx].includeData = false
            }
        }
    }

    private func loadTablesAndEstimates() async {
        isLoadingTables = true
        defer { isLoadingTables = false }

        do {
            let list = try await appState.backend.listTables(
                connectionId: target.connectionID,
                database: target.database,
                schema: target.schema
            )
            let baseTables = list.filter { !$0.tableType.uppercased().contains("VIEW") }
            var estimates: [String: Int64] = [:]

            // 尝试一条轻量元数据 SQL 获取估算行数
            let connEngine = appState.engine(for: target.connectionID)
            let estSQL: String? = {
                if connEngine == .postgresql {
                    let sch = (target.schema?.isEmpty == false ? target.schema! : "public")
                    let escaped = SQLBuilder.escapeStringBody(sch, isPG: true)
                    return """
                    SELECT c.relname, GREATEST(c.reltuples::bigint, 0)
                    FROM pg_class c
                    JOIN pg_namespace n ON n.oid = c.relnamespace
                    WHERE n.nspname = '\(escaped)' AND c.relkind IN ('r', 'p')
                    """
                } else if connEngine == .sqlite {
                    return nil
                } else {
                    let escaped = SQLBuilder.escapeStringBody(target.database, isPG: false)
                    return """
                    SELECT TABLE_NAME, COALESCE(TABLE_ROWS, 0)
                    FROM information_schema.TABLES
                    WHERE TABLE_SCHEMA = '\(escaped)' AND TABLE_TYPE = 'BASE TABLE'
                    """
                }
            }()

            if let estSQL, let res = try? await appState.backend.executeSQL(
                connectionId: target.connectionID,
                sql: estSQL,
                database: target.database,
                schema: target.schema,
                queryId: nil,
                maxRows: 5000
            ) {
                for row in res.rows where row.count >= 2 {
                    if let name = row[0], let countStr = row[1], let val = Int64(countStr) {
                        estimates[name.lowercased()] = val
                    }
                }
            }

            tables = baseTables.map { tbl in
                BackupTableOption(
                    name: tbl.name,
                    estimatedRows: estimates[tbl.name.lowercased()]
                )
            }
        } catch {
            errorText = "加载表列表失败：\(appState.formatError(error))"
        }
    }

    private func startBackupFlow() {
        let panel = NSSavePanel()
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyyMMdd-HHmmss"
        let ts = dateFormatter.string(from: Date())
        panel.nameFieldStringValue = "\(target.database)-backup-\(ts).sql"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let selected = tables.filter { tbl in
            (contentMode.includeSchema && tbl.includeSchema) || (contentMode.includeData && tbl.includeData)
        }
        guard !selected.isEmpty else { return }

        outputFileURL = url
        runInBackgroundOnDismiss = false
        isRunning = true
        completedTables = 0
        totalSelectedTables = selected.count
        exportedRowCount = 0
        writtenBytes = 0
        currentTableName = ""
        statusText = "正在初始化备份文件…"
        errorText = nil

        let mode = contentMode
        let dropFlag = includeDropTable
        let fkFlag = disableForeignKeys
        let txFlag = wrapInSingleTransaction
        let batchSize = max(50, batchInsertSize)
        let connEngine = appState.engine(for: target.connectionID)
        let pg = connEngine == .postgresql
        let isSQLite = connEngine == .sqlite
        let doubleQuotes = connEngine.usesDoubleQuoteIdentifiers
        let backend = appState.backend
        let connID = target.connectionID
        let db = target.database
        let sch = target.schema

        let bgTaskID = appState.registerTrackedTask(
            title: "整库备份 \(db) (\(selected.count) 表)",
            kind: "整库备份",
            detail: "正在初始化备份文件…"
        )

        let partialURL = url.appendingPathExtension("partial")

        let task = Task {
            do {
                try? FileManager.default.removeItem(at: partialURL)
                FileManager.default.createFile(atPath: partialURL.path, contents: nil)
                let handle = try FileHandle(forWritingTo: partialURL)
                var handleClosed = false
                defer {
                    if !handleClosed {
                        try? handle.close()
                    }
                }

                @MainActor
                func writeChunk(_ text: String) throws {
                    guard let data = text.data(using: .utf8) else { return }
                    try handle.write(contentsOf: data)
                    writtenBytes += Int64(data.count)
                }

                let header = """
                -- DBX Native Logical Backup
                -- Database: \(db)\(sch.map { ".\($0)" } ?? "")
                -- Generated At: \(ISO8601DateFormatter().string(from: Date()))
                -- Tables: \(selected.count)

                """
                try writeChunk(header)
                if fkFlag {
                    if isSQLite {
                        try writeChunk("PRAGMA foreign_keys = OFF;\n\n")
                    } else if pg {
                        try writeChunk("SET session_replication_role = 'replica';\n\n")
                    } else {
                        try writeChunk("SET FOREIGN_KEY_CHECKS = 0;\n\n")
                    }
                }
                if txFlag {
                    try writeChunk(pg || isSQLite ? "BEGIN;\n\n" : "START TRANSACTION;\n\n")
                }

                for table in selected {
                    try Task.checkCancellation()
                    currentTableName = table.name
                    appState.updateBackgroundTask(
                        bgTaskID,
                        progress: Double(completedTables) / Double(max(1, selected.count)),
                        detail: "正在导出 \(table.name) (\(completedTables)/\(selected.count) 表 · \(exportedRowCount) 行)"
                    )
                    let qualified = SQLBuilder.qualifiedTableTarget(
                        engine: connEngine,
                        database: db,
                        schema: sch,
                        tableName: table.name
                    )

                    try writeChunk("-- ----------------------------\n-- Table: \(table.name)\n-- ----------------------------\n")

                    if mode.includeSchema && table.includeSchema {
                        if dropFlag {
                            try writeChunk("DROP TABLE IF EXISTS \(qualified)\(pg ? " CASCADE" : "");\n")
                        }
                        let ddl = try await backend.getTableDDL(
                            connectionId: connID,
                            database: db,
                            schema: sch,
                            table: table.name
                        )
                        let trimmedDDL = ddl.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmedDDL.isEmpty {
                            let suffix = trimmedDDL.hasSuffix(";") ? "\n\n" : ";\n\n"
                            try writeChunk(trimmedDDL + suffix)
                        }
                    }

                    if mode.includeData && table.includeData {
                        var pkOrderClause = ""
                        if let cols = try? await backend.getColumns(
                            connectionId: connID,
                            database: db,
                            schema: sch,
                            table: table.name
                        ) {
                            let pks = cols.filter(\.isPrimaryKey).map { SQLBuilder.quoteIdent($0.name, isPG: doubleQuotes) }
                            if !pks.isEmpty {
                                pkOrderClause = " ORDER BY \(pks.joined(separator: ", "))"
                            }
                        }
                        let pageSize = 2000
                        var offset = 0
                        while true {
                            try Task.checkCancellation()
                            let pageSQL = "SELECT * FROM \(qualified)\(pkOrderClause) LIMIT \(pageSize) OFFSET \(offset)"
                            let page = try await backend.executeSQL(
                                connectionId: connID,
                                sql: pageSQL,
                                database: db,
                                schema: sch,
                                queryId: nil,
                                maxRows: UInt32(pageSize)
                            )
                            guard !page.rows.isEmpty, !page.columns.isEmpty else { break }

                            let colIndices = page.columns.indices.filter { page.columns[$0] != "__dbx_ctid" && page.columns[$0] != "__dbx_rowid" }
                            let colListSQL = colIndices
                                .map { SQLBuilder.quoteIdent(page.columns[$0], isPG: doubleQuotes) }
                                .joined(separator: ", ")

                            var batchStart = 0
                            while batchStart < page.rows.count {
                                try Task.checkCancellation()
                                let batchEnd = min(batchStart + batchSize, page.rows.count)
                                var tuples: [String] = []
                                tuples.reserveCapacity(batchEnd - batchStart)
                                for r in batchStart..<batchEnd {
                                    let row = page.rows[r]
                                    let vals = colIndices.map { cIdx -> String in
                                        let val = cIdx < row.count ? row[cIdx] : nil
                                        return SQLBuilder.sqlLiteral(val, isPG: doubleQuotes)
                                    }.joined(separator: ", ")
                                    tuples.append("(\(vals))")
                                }
                                let insertSQL = "INSERT INTO \(qualified) (\(colListSQL)) VALUES\n\(tuples.joined(separator: ",\n"));\n"
                                try writeChunk(insertSQL)
                                exportedRowCount += Int64(batchEnd - batchStart)
                                batchStart = batchEnd
                            }

                            if page.rows.count < pageSize {
                                break
                            }
                            offset += pageSize
                        }
                        try writeChunk("\n")
                    }

                    completedTables += 1
                }

                if txFlag {
                    try writeChunk("COMMIT;\n")
                }
                if fkFlag {
                    if isSQLite {
                        try writeChunk("PRAGMA foreign_keys = ON;\n")
                    } else if pg {
                        try writeChunk("SET session_replication_role = 'origin';\n")
                    } else {
                        try writeChunk("SET FOREIGN_KEY_CHECKS = 1;\n")
                    }
                }

                try handle.close()
                handleClosed = true
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
                try FileManager.default.moveItem(at: partialURL, to: url)

                let doneMsg = "备份完成！共导出 \(completedTables) 张表、\(exportedRowCount) 行数据。"
                isRunning = false
                currentTableName = ""
                statusText = doneMsg
                appState.statusMessage = "整库备份完成：\(url.lastPathComponent)"
                appState.finishBackgroundTask(bgTaskID, status: .completed, detail: "\(url.lastPathComponent) · \(doneMsg)")
            } catch is CancellationError {
                isRunning = false
                let cancelMsg = "备份已由用户中止（已完成 \(completedTables)/\(totalSelectedTables) 张表，未完成文件已保留为 \(partialURL.lastPathComponent)）。"
                statusText = cancelMsg
                appState.finishBackgroundTask(bgTaskID, status: .cancelled, detail: cancelMsg)
            } catch {
                isRunning = false
                let err = "备份失败：\(appState.formatError(error))（未完成文件：\(partialURL.lastPathComponent)）"
                errorText = err
                appState.finishBackgroundTask(bgTaskID, status: .failed, detail: err)
            }
        }
        backupTask = task
        appState.attachHandle(task, toBackgroundTask: bgTaskID)
    }

    private func cancelBackup() {
        backupTask?.cancel()
        backupTask = nil
    }

    private func formatRowCount(_ count: Int64) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            return String(format: "%.1fK", Double(count) / 1_000.0)
        }
        return "\(count)"
    }
}
