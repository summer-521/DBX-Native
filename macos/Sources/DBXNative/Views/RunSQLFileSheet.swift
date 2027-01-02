import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct RunSQLFileTarget: Identifiable, Hashable {
    let id = UUID()
    let connectionID: String
    let database: String
    let schema: String?
}

struct SQLFileErrorLogItem: Identifiable {
    let id = UUID()
    let statementIndex: Int
    let sqlPreview: String
    let message: String
}

struct RunSQLFileSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState
    let target: RunSQLFileTarget

    @State private var selectedURL: URL? = nil
    @State private var fileSizeBytes: Int64 = 0
    @State private var continueOnError: Bool = false
    @State private var wrapInTransaction: Bool = false

    @State private var isRunning: Bool = false
    @State private var showRunningCloseConfirm: Bool = false
    @State private var isFinished: Bool = false
    @State private var wasCancelled: Bool = false
    @State private var bytesRead: Int64 = 0
    @State private var totalBytes: Int64 = 0
    @State private var executedCount: Int = 0
    @State private var succeededCount: Int = 0
    @State private var failedCount: Int = 0
    @State private var elapsedSeconds: Double = 0
    @State private var statusBanner: String = "请选择要执行的 .sql 脚本文件"
    @State private var errorLogs: [SQLFileErrorLogItem] = []

    @State private var runnerTask: Task<Void, Never>? = nil
    @State private var currentQueryID: String? = nil
    @State private var activeTxSessionID: String? = nil

    private var connectionName: String {
        appState.profile(for: target.connectionID)?.name ?? "数据库连接"
    }

    private var targetContextLabel: String {
        if let schema = target.schema, !schema.isEmpty {
            return "\(connectionName) / \(target.database) / \(schema)"
        }
        return "\(connectionName) / \(target.database)"
    }

    private var progressFraction: Double {
        guard totalBytes > 0 else { return isFinished ? 1.0 : 0.0 }
        return min(1.0, max(0.0, Double(bytesRead) / Double(totalBytes)))
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 10) {
                Image(systemName: "play.rectangle.on.rectangle.fill")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("流式运行 SQL 文件")
                        .font(.headline)
                    Text(targetContextLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(.bar)

            Divider()

            VStack(alignment: .leading, spacing: 14) {
                // File picker row
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(selectedURL?.lastPathComponent ?? "尚未选择 SQL 文件")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(selectedURL == nil ? .secondary : .primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let url = selectedURL {
                            Text("\(url.path) · \(formattedBytes(fileSizeBytes))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    Spacer()
                    Button("选择文件…") {
                        pickSQLFile()
                    }
                    .buttonStyle(.bordered)
                    .disabled(isRunning)
                }
                .padding(12)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary, lineWidth: 1))

                // Execution options
                HStack(spacing: 20) {
                    Toggle("遇错继续执行并记录日志", isOn: $continueOnError)
                        .toggleStyle(.checkbox)
                        .disabled(isRunning || wrapInTransaction)
                    Toggle("单事务包裹（出错或取消自动回滚）", isOn: $wrapInTransaction)
                        .toggleStyle(.checkbox)
                        .disabled(isRunning)
                        .onChange(of: wrapInTransaction) { _, newValue in
                            if newValue {
                                continueOnError = false
                            }
                        }
                }
                .font(.callout)

                // Progress section
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(statusBanner)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(
                                failedCount > 0 && !isRunning ? Color.orange : (wasCancelled ? Color.secondary : Color.primary)
                            )
                        Spacer()
                        Text("\(Int(progressFraction * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    ProgressView(value: progressFraction)
                        .progressViewStyle(.linear)

                    HStack(spacing: 16) {
                        Label("已执行 \(executedCount) 条", systemImage: "terminal")
                        Label("成功 \(succeededCount)", systemImage: "checkmark.circle")
                            .foregroundStyle(.green)
                        Label("失败 \(failedCount)", systemImage: "xmark.circle")
                            .foregroundStyle(failedCount > 0 ? .red : .secondary)
                        Spacer()
                        Text(String(format: "耗时 %.1fs", elapsedSeconds))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                }

                // Error log list
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("错误日志")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !errorLogs.isEmpty {
                            Text("共 \(errorLogs.count) 条")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.red)
                        }
                    }

                    if errorLogs.isEmpty {
                        Text(isRunning ? "执行中暂无错误…" : "暂无错误记录")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                            .background(Color(nsColor: .textBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 8) {
                                ForEach(errorLogs) { item in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("#\(item.statementIndex) · \(item.sqlPreview)")
                                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                            .lineLimit(2)
                                        Text(item.message)
                                            .font(.caption)
                                            .foregroundStyle(.red)
                                            .textSelection(.enabled)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(8)
                                    .background(Color.red.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                                }
                            }
                            .padding(8)
                        }
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))
                    }
                }
                .frame(minHeight: 150, maxHeight: .infinity)
            }
            .padding(18)

            Divider()

            HStack {
                if isRunning {
                    Button(role: .destructive) {
                        cancelExecution()
                    } label: {
                        Label("中止执行", systemImage: "stop.circle.fill")
                    }
                    .buttonStyle(.bordered)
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
                    startExecution()
                } label: {
                    Label(isRunning ? "正在执行…" : "开始执行", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedURL == nil || isRunning)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(.bar)
        }
        .frame(width: 640, height: 480)
        .interactiveDismissDisabled(isRunning)
        .alert("SQL 文件正在执行中", isPresented: $showRunningCloseConfirm) {
            Button("继续执行", role: .cancel) {}
            Button("中止并关闭", role: .destructive) {
                cancelExecution()
                dismiss()
            }
        } message: {
            Text("当前仍有 SQL 脚本正在执行。关闭窗口将中止后续语句的执行，确定要中止吗？")
        }
        .onAppear {
            if selectedURL == nil {
                pickSQLFile()
            }
        }
        .onDisappear {
            if isRunning {
                cancelExecution()
            }
        }
    }

    private func pickSQLFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.plainText, UTType(filenameExtension: "sql") ?? .plainText]
        if panel.runModal() == .OK, let url = panel.url {
            selectedURL = url
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            fileSizeBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            totalBytes = fileSizeBytes
            bytesRead = 0
            executedCount = 0
            succeededCount = 0
            failedCount = 0
            elapsedSeconds = 0
            errorLogs = []
            isFinished = false
            wasCancelled = false
            statusBanner = "就绪 — 点击「开始执行」按流式逐条运行"
        }
    }

    private func cancelExecution() {
        wasCancelled = true
        runnerTask?.cancel()
        if let qid = currentQueryID {
            let backend = appState.backend
            Task { await backend.cancelQuery(queryId: qid) }
        }
        if let sid = activeTxSessionID {
            let backend = appState.backend
            Task { await backend.closeTransactionSession(sessionId: sid) }
            activeTxSessionID = nil
        }
    }

    private func startExecution() {
        guard let url = selectedURL, !isRunning else { return }
        if appState.isReadOnlyConnection(target.connectionID) {
            statusBanner = "当前连接已开启只读保护模式，禁止运行 SQL 文件。"
            return
        }

        isRunning = true
        isFinished = false
        wasCancelled = false
        bytesRead = 0
        totalBytes = fileSizeBytes
        executedCount = 0
        succeededCount = 0
        failedCount = 0
        elapsedSeconds = 0
        errorLogs = []
        statusBanner = "正在流式读取并执行 \(url.lastPathComponent)…"

        let isPG = appState.isPostgreSQL(connectionID: target.connectionID)
        let shouldContinue = continueOnError
        let useTx = wrapInTransaction
        let startTime = Date()

        runnerTask = Task { @MainActor in
            var txSessionID: String? = nil
            defer {
                elapsedSeconds = Date().timeIntervalSince(startTime)
                isRunning = false
                isFinished = true
                currentQueryID = nil
                activeTxSessionID = nil
                runnerTask = nil
            }

            do {
                let reader = try StreamingSQLStatementReader(url: url, isPostgreSQL: isPG)
                defer { reader.close() }
                totalBytes = reader.totalBytes

                if useTx {
                    let sid = "sqlfile-\(UUID().uuidString)"
                    try await appState.backend.beginTransactionSession(
                        connectionId: target.connectionID,
                        sessionId: sid,
                        database: target.database,
                        schema: target.schema
                    )
                    txSessionID = sid
                    activeTxSessionID = sid
                }

                var stmtIndex = 0
                var localExecuted = 0
                var localSucceeded = 0
                var localFailed = 0
                var lastUISync = Date()
                let maxErrorLogs = 500

                @MainActor
                func syncProgressToUI(force: Bool) {
                    let now = Date()
                    guard force || now.timeIntervalSince(lastUISync) >= 0.05 else { return }
                    lastUISync = now
                    executedCount = localExecuted
                    succeededCount = localSucceeded
                    failedCount = localFailed
                    bytesRead = reader.bytesRead
                    elapsedSeconds = now.timeIntervalSince(startTime)
                }

                while let stmt = try reader.nextStatement() {
                    if Task.isCancelled || wasCancelled {
                        throw CancellationError()
                    }
                    stmtIndex += 1
                    let qid = UUID().uuidString
                    currentQueryID = qid

                    do {
                        if let sid = txSessionID {
                            _ = try await appState.backend.executeSQLInSession(
                                sessionId: sid,
                                sql: stmt,
                                queryId: qid,
                                maxRows: 100
                            )
                        } else {
                            _ = try await appState.backend.executeSQL(
                                connectionId: target.connectionID,
                                sql: stmt,
                                database: target.database,
                                schema: target.schema,
                                queryId: qid,
                                maxRows: 100
                            )
                        }
                        localExecuted += 1
                        localSucceeded += 1
                    } catch {
                        if Task.isCancelled || wasCancelled {
                            throw CancellationError()
                        }
                        localExecuted += 1
                        localFailed += 1
                        if errorLogs.count < maxErrorLogs {
                            let preview = stmt
                                .replacingOccurrences(of: "\n", with: " ")
                                .prefix(120)
                            errorLogs.append(
                                SQLFileErrorLogItem(
                                    statementIndex: stmtIndex,
                                    sqlPreview: String(preview),
                                    message: error.localizedDescription
                                )
                            )
                        }
                        if !shouldContinue {
                            if let sid = txSessionID {
                                await appState.backend.closeTransactionSession(sessionId: sid)
                                txSessionID = nil
                                activeTxSessionID = nil
                            }
                            statusBanner = "在第 \(stmtIndex) 条语句处失败并停止"
                            syncProgressToUI(force: true)
                            return
                        }
                    }

                    syncProgressToUI(force: false)
                }

                syncProgressToUI(force: true)

                if let sid = txSessionID {
                    try await appState.backend.commitTransactionSession(
                        sessionId: sid,
                        reopen: false,
                        schema: target.schema
                    )
                    txSessionID = nil
                    activeTxSessionID = nil
                }

                bytesRead = totalBytes
                if failedCount == 0 {
                    statusBanner = "执行完成：共 \(succeededCount) 条语句全部成功"
                } else {
                    statusBanner = "执行完成：成功 \(succeededCount) 条，失败 \(failedCount) 条"
                }
                appState.statusMessage = "SQL 文件执行完成（成功 \(succeededCount)，失败 \(failedCount)）"
                await appState.loadDatabaseObjects(
                    connectionID: target.connectionID,
                    database: target.database,
                    schema: target.schema,
                    forceRefresh: true
                )
            } catch is CancellationError {
                if let sid = txSessionID {
                    await appState.backend.closeTransactionSession(sessionId: sid)
                    txSessionID = nil
                    activeTxSessionID = nil
                }
                wasCancelled = true
                statusBanner = useTx
                    ? "已中止执行，事务已自动回滚（已执行 \(executedCount) 条）"
                    : "已中止执行（已执行 \(executedCount) 条）"
                appState.statusMessage = statusBanner
            } catch {
                if let sid = txSessionID {
                    await appState.backend.closeTransactionSession(sessionId: sid)
                    txSessionID = nil
                    activeTxSessionID = nil
                }
                statusBanner = "执行异常：\(error.localizedDescription)"
                errorLogs.append(
                    SQLFileErrorLogItem(
                        statementIndex: executedCount + 1,
                        sqlPreview: url.lastPathComponent,
                        message: error.localizedDescription
                    )
                )
            }
        }
    }

    private func formattedBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
