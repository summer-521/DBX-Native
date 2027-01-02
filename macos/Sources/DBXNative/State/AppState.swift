import AppKit
import DBXFFI
import Foundation
import Observation

struct RedisCommandLogEntry: Identifiable, Hashable, Sendable {
    let id: UUID
    let connectionID: String
    let connectionName: String
    let dbIndex: UInt32
    let command: String
    let outputPreview: String
    let succeeded: Bool
    let durationMs: Int
    let executedAt: Date
}

struct RedisDBSnapshot {
    var keys: [RedisKeyItem]
    var nextCursor: UInt64
    var pattern: String
    var selectedKey: RedisKeyItem?
    var valueDetail: RedisValueDetail?
    var valueText: String
    var ttlInput: String
    var slowlogText: String
}

struct PendingGridDiscardPrompt {
    let actionName: String
    let message: String
    let onDiscard: @MainActor () async -> Void
}

struct PendingTransactionPrompt {
    let title: String
    let message: String
    let actionName: String
    let onCommitAndProceed: @MainActor () async -> Void
    let onRollbackAndProceed: @MainActor () async -> Void
}

struct PendingRowDeletePrompt {
    let title: String
    let message: String
    let onConfirm: @MainActor () async -> Void
}

enum AppSettingsTab: String, Hashable {
    case general
    case snippets
    case sshKnownHosts
    case backup
    case about
}

struct ToastItem: Identifiable {
    let id = UUID()
    let message: String
    let systemImage: String
    let isWarning: Bool
    let undoTitle: String?
    let onUndo: (@MainActor () -> Void)?
}

struct RunningTabQuery {
    let runID: UUID
    let queryID: String
    let busyToken: UUID
    var task: Task<Void, Never>?
}

@Observable
@MainActor
final class AppState {
    let backend: DBXBackend
    private static let savedProfilesKey = "com.dbx.native.savedProfiles.v1"
    private static let savedGroupsKey = "com.dbx.native.savedGroups.v1"
    private static let queryHistoryKey = "com.dbx.native.queryHistory.v1"
    private static let savedQueriesKey = "com.dbx.native.savedQueries.v1"
    private static let savedSessionTabsKey = "com.dbx.native.savedSessionTabs.v1"
    private static let queryHistoryFile = "query_history.json"
    static let savedQueriesFile = "saved_queries.json"
    private static let savedSessionTabsFile = "session_tabs.json"
    private static let pinnedTablesFile = "pinned_tables.json"
    private static let preferencesKey = "com.dbx.native.preferences.v1"
    private static let sqlSnippetsKey = "com.dbx.native.sqlSnippets.v1"

    var connectionGroups: [ConnectionGroup] = []
    var expandedGroupIDs: Set<String> = []
    var creatingConnectionGroupID: String?
    var profiles: [ConnectionProfile] = []
    var selectedProfileID: String?
    var selectedProfile: ConnectionProfile? {
        selectedProfileID.flatMap { profile(for: $0) }
    }
    var connectedIDs: Set<String> = []

    // 侧边栏树形结构数据缓存与过滤
    @ObservationIgnored private var metadataCacheVersion: UInt64 = 0
    @ObservationIgnored private var cachedCompletionKey: String = ""
    @ObservationIgnored private var cachedCompletionItems: [SQLCompletionItem] = []
    @ObservationIgnored private var cachedContextColsKey: String = ""
    @ObservationIgnored private var cachedContextCols: [String: [ColumnMetadata]] = [:]
    @ObservationIgnored var columnsCacheOrder: [String] = []
    @ObservationIgnored var redisSnapshotOrder: [String] = []

    var sidebarFilter: String = ""
    var databasesByConnection: [String: [DatabaseNode]] = [:] {
        didSet { metadataCacheVersion &+= 1 }
    }
    var schemasByDatabase: [String: [String]] = [:]
    var tablesByDatabase: [String: [TableNode]] = [:]
    var objectsByDatabase: [String: [DatabaseObjectItem]] = [:] {
        didSet { metadataCacheVersion &+= 1 }
    }
    var columnsByTable: [String: [ColumnMetadata]] = [:] {
        didSet { metadataCacheVersion &+= 1 }
    }
    var expandedConnectionIDs: Set<String> = []
    var openedDatabaseKeys: Set<String> = []
    var expandedDatabaseKeys: Set<String> = []
    var expandedSchemaKeys: Set<String> = []
    var expandedCategoryKeys: Set<String> = []
    var pinnedTables: [PinnedTableEntry] = []
    var collapsedPinnedScopeKeys: Set<String> = []

    // 对象浏览器视图状态（单击库/Schema 或分类时展示）
    var showingObjectBrowser: Bool = false
    var objectBrowserFilter: ObjectBrowserFilter = .all
    var objectSearchText: String = ""
    var selectedObjectID: String?

    var selectedDatabase: String?
    var selectedSchema: String?
    var selectedTable: String?

    // 多标签页 SQL 工作区 & 表设计器标签页
    var sqlTabs: [SQLWorkspaceTab] = []
    var recentlyClosedTabs: [SQLWorkspaceTab] = []
    var activeTabID: UUID?
    var activeEditorSelectedSQL: String = ""
    var findBarTriggerToken: Int = 0
    var findBarShowReplace: Bool = false
    var resultFindTriggerToken: Int = 0
    var exportOptionsTriggerToken: Int = 0
    var sidebarSearchFocusTriggerToken: Int = 0
    var designerTabs: [TableDesignerDraft] = []
    var activeDesignerID: UUID?
    var importTarget: ImportTarget?
    var runSQLFileTarget: RunSQLFileTarget?
    var databaseDocTarget: DatabaseDocTarget?
    var erDiagramTarget: ERDiagramTarget?
    var databaseBackupTarget: DatabaseBackupTarget?
    var dataTransferTarget: DataTransferTarget?
    var pendingSQLParameterRequest: SQLParameterPromptRequest?
    var lastSQLParameterValues: [String: String] = [:]

    // 高危 SQL 确认拦截
    var pendingDangerousSQL: String?
    var pendingDangerousDatabase: String?
    var pendingDangerousSchema: String?
    var pendingDangerousConnectionID: String?
    var pendingDangerousTabID: UUID?
    var dangerousSQLReason: String?

    // Redis 工作区状态
    var redisKeys: [RedisKeyItem] = []
    var redisNextCursor: UInt64 = 0
    var redisPattern: String = "*"
    var selectedRedisKey: RedisKeyItem?
    var redisValueDetail: RedisValueDetail?
    var redisValueText: String = ""
    var redisTTLInput: String = "-1"
    var redisCLIInput: String = ""
    var redisCLIEntries: [String] = []
    var redisCLIOutput: String = ""
    var redisKeyListRevision: UInt64 = 0
    var redisCLIHistory: [String] = []
    var redisCommandLogs: [RedisCommandLogEntry] = []
    var showNewRedisKeySheet: Bool = false
    var openedRedisDatabases: [String: [String]] = [:]
    var redisDBSnapshots: [String: RedisDBSnapshot] = [:]
    var redisSlowlogText: String = ""
    var redisServerInfoRaw: String = ""

    // 偏好设置与 SQL 代码片段
    var preferences: AppPreferences = AppPreferences()
    var sqlSnippets: [SQLSnippet] = SQLSnippet.defaults

    // 全局 UI 状态
    private var busyTokens: Set<UUID> = []
    @ObservationIgnored private var sessionTabsSaveTask: Task<Void, Never>?
    var isBusy: Bool { !busyTokens.isEmpty }
    var runningQueriesByTab: [UUID: RunningTabQuery] = [:]
    static let fallbackQueryTabKey = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
    var isQueryRunning: Bool {
        if let activeID = activeTabID {
            return runningQueriesByTab[activeID] != nil
        }
        return !runningQueriesByTab.isEmpty
    }
    var pendingSSHHostKeyPrompt: SSHHostKeyPrompt?
    var pendingSSHHostKeyRetry: (@MainActor () async -> Void)?
    var pendingGridDiscardPrompt: PendingGridDiscardPrompt?
    var pendingTransactionPrompt: PendingTransactionPrompt?
    var pendingRowDeletePrompt: PendingRowDeletePrompt?
    var statusMessage: String = "就绪 — 请展开连接或点击左上角“+”新建" {
        didSet {
            let trimmed = statusMessage.trimmingCharacters(in: .whitespacesAndNewlines)
            let isWarning = Self.warningToastPrefixes.contains { trimmed.hasPrefix($0) }
            guard statusMessage != oldValue || isWarning else { return }
            maybeAutoToast(for: statusMessage)
        }
    }
    var errorMessage: String?

    private static let warningToastPrefixes = ["已拦截", "连接失败", "保存失败", "写入失败", "加载失败"]

    var activeToast: ToastItem?
    @ObservationIgnored private var toastDismissTask: Task<Void, Never>?
    var selectedSettingsTab: AppSettingsTab = .general
    var showShortcutCheatSheet: Bool = false

    func showToast(
        _ message: String,
        systemImage: String = "checkmark.circle.fill",
        isWarning: Bool = false,
        duration: Double = 2.4,
        undoTitle: String? = nil,
        onUndo: (@MainActor () -> Void)? = nil
    ) {
        toastDismissTask?.cancel()
        let item = ToastItem(
            message: message,
            systemImage: systemImage,
            isWarning: isWarning,
            undoTitle: undoTitle,
            onUndo: onUndo
        )
        activeToast = item
        let itemID = item.id
        toastDismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(max(0.8, duration) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if activeToast?.id == itemID {
                activeToast = nil
            }
        }
    }

    func dismissToast() {
        toastDismissTask?.cancel()
        activeToast = nil
    }

    private func maybeAutoToast(for message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if Self.warningToastPrefixes.contains(where: { trimmed.hasPrefix($0) }) {
            let detail = errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !detail.isEmpty && trimmed.count <= 12 {
                let firstLine = detail.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? detail
                let preview = firstLine.count > 88 ? String(firstLine.prefix(88)) + "…" : firstLine
                showToast(
                    "\(trimmed)：\(preview)",
                    systemImage: "exclamationmark.triangle.fill",
                    isWarning: true,
                    duration: 4.5,
                    undoTitle: "复制详情",
                    onUndo: {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(detail, forType: .string)
                    }
                )
            } else {
                showToast(trimmed, systemImage: "exclamationmark.triangle.fill", isWarning: true, duration: 3.5)
            }
            return
        }
        let infoPrefixes = [
            "已复制", "已克隆", "已导入", "已导出", "已保存查询", "已更新保存",
            "已收藏", "已取消收藏", "已新建分组", "分组已重命名", "已删除分组",
            "已将", "已添加代码片段", "已更新代码片段", "已保存连接", "已恢复",
        ]
        if infoPrefixes.contains(where: { trimmed.hasPrefix($0) }) {
            let icon = trimmed.hasPrefix("已复制") ? "doc.on.doc.fill" : "checkmark.circle.fill"
            showToast(trimmed, systemImage: icon, isWarning: false, duration: 2.2)
        }
    }

    var showInspector: Bool = false
    var showQuickSwitcher: Bool = false
    var showBackgroundTasksPopover: Bool = false
    var backgroundTasks: [BackgroundTaskItem] = []
    @ObservationIgnored var backgroundTaskHandles: [UUID: Task<Void, Never>] = [:]
    var activeBackgroundTaskCount: Int {
        backgroundTasks.filter { $0.status == .running }.count
    }

    @discardableResult
    func registerTrackedTask(
        id: UUID = UUID(),
        title: String,
        kind: String,
        detail: String = "准备中…",
        task: Task<Void, Never>? = nil
    ) -> UUID {
        let item = BackgroundTaskItem(
            id: id,
            title: title,
            kind: kind,
            status: .running,
            progress: nil,
            detail: detail,
            logs: ["[\(Self.taskLogTime())] 开始任务：\(title)"],
            startedAt: Date(),
            finishedAt: nil
        )
        backgroundTasks.insert(item, at: 0)
        if backgroundTasks.count > 50 {
            backgroundTasks.removeLast(backgroundTasks.count - 50)
        }
        if let task {
            backgroundTaskHandles[id] = task
        }
        return id
    }

    func attachHandle(_ task: Task<Void, Never>, toBackgroundTask id: UUID) {
        backgroundTaskHandles[id] = task
    }

    func updateBackgroundTask(_ id: UUID, progress: Double? = nil, detail: String? = nil, appendLog: String? = nil) {
        guard let idx = backgroundTasks.firstIndex(where: { $0.id == id }) else { return }
        if let progress {
            backgroundTasks[idx].progress = min(1.0, max(0.0, progress))
        }
        if let detail {
            backgroundTasks[idx].detail = detail
        }
        if let appendLog, !appendLog.isEmpty {
            backgroundTasks[idx].logs.append("[\(Self.taskLogTime())] \(appendLog)")
            if backgroundTasks[idx].logs.count > 300 {
                backgroundTasks[idx].logs.removeFirst(backgroundTasks[idx].logs.count - 300)
            }
        }
    }

    func finishBackgroundTask(_ id: UUID, status: BackgroundTaskStatus, detail: String) {
        backgroundTaskHandles.removeValue(forKey: id)
        guard let idx = backgroundTasks.firstIndex(where: { $0.id == id }) else { return }
        backgroundTasks[idx].status = status
        backgroundTasks[idx].detail = detail
        if status == .completed {
            backgroundTasks[idx].progress = 1.0
        }
        backgroundTasks[idx].finishedAt = Date()
        backgroundTasks[idx].logs.append("[\(Self.taskLogTime())] \(status.rawValue)：\(detail)")
    }

    func cancelBackgroundTask(_ id: UUID) {
        if let handle = backgroundTaskHandles.removeValue(forKey: id) {
            handle.cancel()
        }
        if let idx = backgroundTasks.firstIndex(where: { $0.id == id }), backgroundTasks[idx].status == .running {
            backgroundTasks[idx].status = .cancelled
            backgroundTasks[idx].detail = "已由用户取消"
            backgroundTasks[idx].finishedAt = Date()
            backgroundTasks[idx].logs.append("[\(Self.taskLogTime())] 已取消")
        }
    }

    func clearFinishedBackgroundTasks() {
        backgroundTasks.removeAll { $0.status != .running }
    }

    private static let taskLogTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    private static func taskLogTime() -> String {
        taskLogTimeFormatter.string(from: Date())
    }

    var processMonitorConnection: ConnectionProfile?
    var showConnectionSheet: Bool = false
    var showInsertRowSheet: Bool = false
    var showSaveQuerySheet: Bool = false
    var editingProfile: ConnectionProfile?
    var createDatabaseTarget: ConnectionProfile?
    var editDatabaseTarget: EditDatabaseTarget?
    var visibleDatabasesTarget: ConnectionProfile?
    var mockDataTarget: MockDataTarget?
    var detachedTabIDs: Set<UUID> = []
    var queryHistory: [QueryHistoryItem] = []
    var savedQueries: [SavedQueryItem] = []

    // M2-03: DML Dry-Run Preview Sheet state
    var showDMLPreviewSheet: Bool = false
    var dmlPreviewOriginalSQL: String = ""
    var dmlPreviewGeneratedSQL: String = ""
    var dmlPreviewOperation: String = ""
    var dmlPreviewTargetTable: String? = nil
    var dmlPreviewResult: QueryResultSet? = nil
    var dmlPreviewError: String? = nil
    var isLoadingDMLPreview: Bool = false

    // M2-03: Jump to Error Location signal (observed by SQLWorkspacePanelView / DetachedSQLTabWindowView)
    var errorJumpToken: Int = 0
    var errorJumpTabID: UUID? = nil
    var errorJumpLocation: SQLErrorLocation? = nil

    // M2-08: Remembered SQL parameter values keyed by normalized query hash
    struct RememberedParamValue: Sendable {
        var value: String
        var rawMode: Bool
        var isNull: Bool
    }
    var rememberedQueryParameters: [String: [String: RememberedParamValue]] = [:]

    func requestJumpToError(tabID: UUID, location: SQLErrorLocation) {
        errorJumpTabID = tabID
        errorJumpLocation = location
        errorJumpToken &+= 1
    }

    init(backend: DBXBackend = RustFFIBackend()) {
        self.backend = backend
        let loadedGroups = Self.loadSavedGroups()
        self.connectionGroups = loadedGroups
        self.expandedGroupIDs = Set(loadedGroups.map(\.id))
        self.profiles = Self.loadSavedProfiles()
        self.queryHistory = Self.loadQueryHistory()
        self.savedQueries = Self.loadSavedQueries()
        self.pinnedTables = Self.loadPinnedTables()
        self.preferences = Self.loadPreferences()
        self.sqlSnippets = Self.loadSQLSnippets()
        self.applyAppearance()
        self.restoreSessionTabs()
    }

    var activeProfile: ConnectionProfile? {
        profiles.first { $0.id == selectedProfileID }
    }

    func tabIndex(for tabID: UUID?) -> Int? {
        guard let id = tabID else { return nil }
        return sqlTabs.firstIndex { $0.id == id }
    }

    var activeTabIndex: Int? {
        tabIndex(for: activeTabID)
    }

    @discardableResult
    func beginBusy() -> UUID {
        let token = UUID()
        busyTokens.insert(token)
        return token
    }

    func endBusy(_ token: UUID) {
        busyTokens.remove(token)
    }

    func isQueryCanceledError(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if case DbxError.Query(let message) = error {
            return message.localizedCaseInsensitiveContains("Query canceled")
        }
        return false
    }

    var activeTab: SQLWorkspaceTab? {
        guard let idx = activeTabIndex else { return nil }
        return sqlTabs[idx]
    }

    var columns: [ColumnMetadata] {
        activeTab?.columns ?? []
    }

    var sqlText: String {
        get { activeTab?.sqlText ?? "" }
        set {
            if let tab = activeTab {
                guard tab.sqlText != newValue else { return }
                tab.sqlText = newValue
                if tab.tableName == nil {
                    schedulePersistSessionTabs()
                }
            }
        }
    }

    func appendRedisCLIEntry(_ entry: String) {
        redisCLIEntries.append(entry)
        let maxEntries = 200
        if redisCLIEntries.count > maxEntries {
            redisCLIEntries.removeFirst(redisCLIEntries.count - maxEntries)
        }
        redisCLIOutput = redisCLIEntries.joined(separator: "\n\n")
    }

    func clearRedisCLIOutput() {
        redisCLIEntries = []
        redisCLIOutput = ""
    }

    func bumpRedisKeyListRevision() {
        redisKeyListRevision &+= 1
    }

    var queryResult: QueryResultSet? {
        get { activeTab?.result }
        set {
            if let idx = activeTabIndex {
                sqlTabs[idx].result = newValue
            }
        }
    }

    var selectedRowIndex: Int? {
        get { activeTab?.selectedRowIndex }
        set {
            if let idx = activeTabIndex {
                sqlTabs[idx].selectedRowIndex = newValue
            }
        }
    }

    var pendingEdits: [CellCoordinate: String?] {
        activeTab?.pendingEdits ?? [:]
    }

    var pendingInserts: [[String?]] {
        activeTab?.pendingInserts ?? []
    }

    var hasPendingGridChanges: Bool {
        activeTab?.hasAnyPendingGridChanges == true
    }

    var canEditCurrentGrid: Bool {
        guard let tab = activeTab else { return false }
        return canEditGrid(for: tab)
    }

    func canEditGrid(for tab: SQLWorkspaceTab) -> Bool {
        guard let tableName = tab.effectiveEditableTableName,
              let result = tab.result,
              let db = tab.effectiveEditableDatabase,
              !result.columns.isEmpty
        else { return false }
        if isReadOnlyConnection(tab.connectionID) { return false }
        let scopeKey = objectCacheKey(connectionID: tab.connectionID, database: db, schema: tab.effectiveEditableSchema)
        if objectsByDatabase[scopeKey]?.first(where: { $0.name == tableName })?.kind == .view {
            return false
        }
        let pkCols = tab.columns.filter(\.isPrimaryKey)
        if !pkCols.isEmpty {
            // For SQL query tabs, ensure all primary key columns are present in the result set
            if tab.tableName == nil {
                return pkCols.allSatisfy { pk in result.columns.contains(pk.name) }
            }
            return true
        }
        if isPostgreSQL(connectionID: tab.connectionID) {
            return result.columns.contains("__dbx_ctid")
        }
        if isSQLite(connectionID: tab.connectionID) {
            return result.columns.contains("__dbx_rowid") || (tab.tableName != nil && !result.columns.isEmpty)
        }
        return tab.tableName != nil && !result.columns.isEmpty
    }

    var isCurrentGridKeyless: Bool {
        guard let tab = activeTab, tab.effectiveEditableTableName != nil, canEditCurrentGrid else { return false }
        return !tab.columns.contains(where: \.isPrimaryKey)
    }

    func togglePinColumn(_ columnName: String) {
        guard let idx = activeTabIndex else { return }
        if let existing = sqlTabs[idx].pinnedColumns.firstIndex(of: columnName) {
            sqlTabs[idx].pinnedColumns.remove(at: existing)
        } else {
            sqlTabs[idx].hiddenColumns.remove(columnName)
            sqlTabs[idx].pinnedColumns.append(columnName)
        }
    }

    func toggleColumnVisibility(_ columnName: String) {
        guard let idx = activeTabIndex else { return }
        if sqlTabs[idx].hiddenColumns.contains(columnName) {
            sqlTabs[idx].hiddenColumns.remove(columnName)
        } else {
            sqlTabs[idx].hiddenColumns.insert(columnName)
            sqlTabs[idx].pinnedColumns.removeAll { $0 == columnName }
        }
    }

    func showAllHiddenColumns() {
        guard let idx = activeTabIndex else { return }
        sqlTabs[idx].hiddenColumns.removeAll()
    }

    func resetColumnLayout() {
        guard let idx = activeTabIndex else { return }
        sqlTabs[idx].hiddenColumns.removeAll()
        sqlTabs[idx].pinnedColumns.removeAll()
    }

    func openVisualFilterForColumn(_ columnName: String, tabID: UUID? = nil) {
        let resolvedID = tabID ?? activeTabID
        guard let idx = tabIndex(for: resolvedID), sqlTabs[idx].tableName != nil else { return }
        sqlTabs[idx].viewMode = .data
        sqlTabs[idx].showVisualFilterBar = true
        let alreadyHasEmptyRule = sqlTabs[idx].filterRules.contains {
            $0.column.caseInsensitiveCompare(columnName) == .orderedSame
                && $0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if !alreadyHasEmptyRule {
            sqlTabs[idx].filterRules.append(
                TableFilterRule(column: columnName, op: .equals, value: "")
            )
        }
    }

    /// Resolves column comments (lowercased column name -> comment) for both table tabs
    /// and arbitrary SQL query tabs (by matching tables referenced in FROM/JOIN against cached metadata).
    func resolvedColumnComments(for tab: SQLWorkspaceTab) -> [String: String] {
        var map: [String: String] = [:]
        for col in tab.columns {
            if let comment = col.comment?.trimmingCharacters(in: .whitespacesAndNewlines), !comment.isEmpty {
                let key = col.name.lowercased()
                if map[key] == nil {
                    map[key] = comment
                }
            }
        }

        // For custom SQL queries (e.g. JOINs or aliases where tab.columns may be empty),
        // look up cached column metadata for tables referenced in FROM / JOIN clauses.
        guard let db = tab.database ?? selectedDatabase, !db.isEmpty else { return map }
        let referencedTables = Self.extractSQLReferencedTables(from: tab.sqlText)
        guard !referencedTables.isEmpty else { return map }

        for ref in referencedTables {
            let schemaCandidate = ref.schema ?? tab.schema ?? selectedSchema
            let cacheKey = tableCacheKey(
                connectionID: tab.connectionID,
                database: db,
                schema: schemaCandidate,
                table: ref.table
            )
            let cols = columnsByTable[cacheKey] ?? {
                let suffix = "::\(ref.table)"
                let prefix = "\(tab.connectionID)::\(db)::"
                return columnsByTable.first {
                    $0.key.hasPrefix(prefix) && $0.key.lowercased().hasSuffix(suffix.lowercased())
                }?.value ?? []
            }()
            for col in cols {
                if let comment = col.comment?.trimmingCharacters(in: .whitespacesAndNewlines), !comment.isEmpty {
                    let key = col.name.lowercased()
                    if map[key] == nil {
                        map[key] = comment
                    }
                }
            }
        }
        return map
    }

    private static let sqlFromJoinTableRegex = try? NSRegularExpression(
        pattern: #"(?i)\b(?:FROM|JOIN)\s+(?:(`[^`]+`|"[^"]+"|[A-Za-z0-9_]+)\.)?(`[^`]+`|"[^"]+"|[A-Za-z0-9_]+)"#
    )

    private static func extractSQLReferencedTables(from sql: String) -> [(schema: String?, table: String)] {
        guard let regex = sqlFromJoinTableRegex, !sql.isEmpty else { return [] }
        let ns = sql as NSString
        let matches = regex.matches(in: sql, range: NSRange(location: 0, length: ns.length))
        var results: [(schema: String?, table: String)] = []
        var seen = Set<String>()
        func unquote(_ raw: String) -> String {
            if (raw.hasPrefix("`") && raw.hasSuffix("`")) || (raw.hasPrefix("\"") && raw.hasSuffix("\"")) {
                return String(raw.dropFirst().dropLast())
            }
            return raw
        }
        for match in matches {
            let schema: String? = (match.range(at: 1).location != NSNotFound)
                ? unquote(ns.substring(with: match.range(at: 1)))
                : nil
            guard match.range(at: 2).location != NSNotFound else { continue }
            let table = unquote(ns.substring(with: match.range(at: 2)))
            let dedupKey = "\(schema?.lowercased() ?? "").\(table.lowercased())"
            if !table.isEmpty && seen.insert(dedupKey).inserted {
                results.append((schema: schema, table: table))
            }
        }
        return results
    }

    func isReadOnlyConnection(_ connectionID: String) -> Bool {
        profile(for: connectionID)?.isReadOnly == true
    }

    @discardableResult
    func blockIfSQLReadOnly(_ connectionID: String, action: String = "写入或修改") -> Bool {
        guard isReadOnlyConnection(connectionID) else { return false }
        errorMessage = "当前连接已开启「只读模式」，已禁止\(action)操作。"
        statusMessage = "已拦截只读连接写操作"
        return true
    }

    func cloneConnection(_ source: ConnectionProfile) {
        let newID = UUID().uuidString
        var copy = source
        copy.id = newID
        copy.name = "\(source.name) 副本"
        let pwd = KeychainService.loadPassword(account: source.id)
        if !pwd.isEmpty {
            KeychainService.savePassword(pwd, account: newID)
        }
        let sshPwd = KeychainService.loadPassword(account: "\(source.id)::ssh")
        if !sshPwd.isEmpty {
            KeychainService.savePassword(sshPwd, account: "\(newID)::ssh")
        }
        let sshPhrase = KeychainService.loadPassword(account: "\(source.id)::ssh_passphrase")
        if !sshPhrase.isEmpty {
            KeychainService.savePassword(sshPhrase, account: "\(newID)::ssh_passphrase")
        }
        let sentinelPwd = KeychainService.loadPassword(account: "\(source.id)::redis_sentinel")
        if !sentinelPwd.isEmpty {
            KeychainService.savePassword(sentinelPwd, account: "\(newID)::redis_sentinel")
        }
        let httpToken = KeychainService.loadPassword(account: "\(source.id)::http_tunnel_token")
        if !httpToken.isEmpty {
            KeychainService.savePassword(httpToken, account: "\(newID)::http_tunnel_token")
        }

        if let idx = profiles.firstIndex(where: { $0.id == source.id }) {
            profiles.insert(copy, at: idx + 1)
        } else {
            profiles.append(copy)
        }
        persistProfiles()
        statusMessage = "已克隆连接「\(copy.name)」"
    }

    // MARK: - 偏好设置、SQL 代码片段与连接配置备份

    private static func loadPreferences() -> AppPreferences {
        guard let data = UserDefaults.standard.data(forKey: preferencesKey),
              let decoded = try? JSONDecoder().decode(AppPreferences.self, from: data)
        else { return AppPreferences() }
        return decoded
    }

    func persistPreferences() {
        applyAppearance()
        if let data = try? JSONEncoder().encode(preferences) {
            UserDefaults.standard.set(data, forKey: Self.preferencesKey)
        }
    }

    func applyAppearance() {
        let targetAppearance: NSAppearance?
        switch preferences.appearance {
        case .system:
            targetAppearance = nil
        case .light:
            targetAppearance = NSAppearance(named: .aqua)
        case .dark:
            targetAppearance = NSAppearance(named: .darkAqua)
        }
        NSApp?.appearance = targetAppearance
        for window in NSApp?.windows ?? [] {
            window.appearance = targetAppearance
            window.invalidateShadow()
            window.displayIfNeeded()
        }
    }

    private static func loadSQLSnippets() -> [SQLSnippet] {
        guard let data = UserDefaults.standard.data(forKey: sqlSnippetsKey),
              var decoded = try? JSONDecoder().decode([SQLSnippet].self, from: data)
        else { return SQLSnippet.defaults }
        let newByTrigger = Dictionary(uniqueKeysWithValues: SQLSnippet.defaults.map { ($0.trigger, $0.body) })
        var migrated = false
        for i in decoded.indices {
            let trig = decoded[i].trigger
            if let legacy = SQLSnippet.legacyDefaultBodies[trig],
               decoded[i].body == legacy,
               let upgraded = newByTrigger[trig] {
                decoded[i].body = upgraded
                migrated = true
            }
        }
        if migrated, let encoded = try? JSONEncoder().encode(decoded) {
            UserDefaults.standard.set(encoded, forKey: sqlSnippetsKey)
        }
        return decoded
    }

    func persistSQLSnippets() {
        if let data = try? JSONEncoder().encode(sqlSnippets) {
            UserDefaults.standard.set(data, forKey: Self.sqlSnippetsKey)
        }
    }

    func addSQLSnippet(trigger: String, title: String, body: String) {
        let t = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        let n = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !b.isEmpty else { return }
        sqlSnippets.append(SQLSnippet(trigger: t, title: n.isEmpty ? t : n, body: b))
        persistSQLSnippets()
        statusMessage = "已添加代码片段「\(t)」"
    }

    func updateSQLSnippet(id: UUID, trigger: String, title: String, body: String) {
        let t = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        let n = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !b.isEmpty,
              let idx = sqlSnippets.firstIndex(where: { $0.id == id }) else { return }
        sqlSnippets[idx].trigger = t
        sqlSnippets[idx].title = n.isEmpty ? t : n
        sqlSnippets[idx].body = b
        persistSQLSnippets()
        statusMessage = "已更新代码片段「\(t)」"
    }

    func deleteSQLSnippet(_ id: UUID) {
        sqlSnippets.removeAll { $0.id == id }
        persistSQLSnippets()
    }

    func exportConnectionsBackup() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "dbx-native-connections.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let payload = ConnectionBackupPayload(
            exportedAt: Date(),
            groups: connectionGroups,
            profiles: profiles
        )
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(payload)
            try data.write(to: url, options: .atomic)
            statusMessage = "已导出 \(profiles.count) 个连接配置至 \(url.lastPathComponent)（不含钥匙串密码）"
        } catch {
            errorMessage = "导出连接配置失败：\(error.localizedDescription)"
        }
    }

    func importConnectionsBackup() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let payload = try decoder.decode(ConnectionBackupPayload.self, from: data)

            let existingGroupIDs = Set(connectionGroups.map(\.id))
            var addedGroups = 0
            for g in payload.groups where !existingGroupIDs.contains(g.id) {
                connectionGroups.append(g)
                expandedGroupIDs.insert(g.id)
                addedGroups += 1
            }

            let existingProfileIDs = Set(profiles.map(\.id))
            var addedProfiles = 0
            for p in payload.profiles where !existingProfileIDs.contains(p.id) {
                profiles.append(p)
                addedProfiles += 1
            }

            persistConnectionGroups()
            persistProfiles()
            statusMessage = "已导入 \(addedProfiles) 个连接、\(addedGroups) 个分组（密码需在连接编辑中补充）"
        } catch {
            errorMessage = "导入连接配置失败：\(error.localizedDescription)"
        }
    }

    func exportEncryptedBackup(passphrase: String) throws -> String {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "dbx-native-backup.dbxbackup"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else {
            return ""
        }

        var credentials: [String: ConnectionSecretBundle] = [:]
        for p in profiles {
            let bundle = ConnectionSecretBundle(
                password: KeychainService.loadPassword(account: p.id),
                sshPassword: KeychainService.loadPassword(account: "\(p.id)::ssh"),
                sshPassphrase: KeychainService.loadPassword(account: "\(p.id)::ssh_passphrase"),
                redisSentinelPassword: KeychainService.loadPassword(account: "\(p.id)::redis_sentinel")
            )
            if !bundle.password.isEmpty || !bundle.sshPassword.isEmpty || !bundle.sshPassphrase.isEmpty || !bundle.redisSentinelPassword.isEmpty {
                credentials[p.id] = bundle
            }
        }

        let payload = EncryptedConnectionBackupPayload(
            exportedAt: Date(),
            groups: connectionGroups,
            profiles: profiles,
            credentials: credentials,
            savedQueries: savedQueries,
            sqlSnippets: sqlSnippets,
            pinnedTables: pinnedTables
        )
        let encryptedData = try EncryptedBackupCrypto.encrypt(payload: payload, passphrase: passphrase)
        try encryptedData.write(to: url, options: .atomic)
        let msg = "已加密导出 \(profiles.count) 个连接（含钥匙串凭据）、\(savedQueries.count) 条已保存查询至 \(url.lastPathComponent)"
        statusMessage = msg
        return msg
    }

    func importEncryptedBackup(from url: URL, passphrase: String) throws -> String {
        let data = try Data(contentsOf: url)
        let payload = try EncryptedBackupCrypto.decrypt(data: data, passphrase: passphrase)

        let existingGroupIDs = Set(connectionGroups.map(\.id))
        var addedGroups = 0
        for g in payload.groups where !existingGroupIDs.contains(g.id) {
            connectionGroups.append(g)
            expandedGroupIDs.insert(g.id)
            addedGroups += 1
        }

        let existingProfileIDs = Set(profiles.map(\.id))
        var addedProfiles = 0
        for p in payload.profiles {
            let isNewProfile = !existingProfileIDs.contains(p.id)
            if isNewProfile {
                profiles.append(p)
                addedProfiles += 1
            }
            if let secrets = payload.credentials[p.id] {
                if !secrets.password.isEmpty && (isNewProfile || KeychainService.loadPassword(account: p.id).isEmpty) {
                    _ = KeychainService.savePassword(secrets.password, account: p.id)
                }
                if !secrets.sshPassword.isEmpty && (isNewProfile || KeychainService.loadPassword(account: "\(p.id)::ssh").isEmpty) {
                    _ = KeychainService.savePassword(secrets.sshPassword, account: "\(p.id)::ssh")
                }
                if !secrets.sshPassphrase.isEmpty && (isNewProfile || KeychainService.loadPassword(account: "\(p.id)::ssh_passphrase").isEmpty) {
                    _ = KeychainService.savePassword(secrets.sshPassphrase, account: "\(p.id)::ssh_passphrase")
                }
                if !secrets.redisSentinelPassword.isEmpty && (isNewProfile || KeychainService.loadPassword(account: "\(p.id)::redis_sentinel").isEmpty) {
                    _ = KeychainService.savePassword(secrets.redisSentinelPassword, account: "\(p.id)::redis_sentinel")
                }
            }
        }

        let existingQueryIDs = Set(savedQueries.map(\.id))
        var addedQueries = 0
        for q in payload.savedQueries where !existingQueryIDs.contains(q.id) {
            savedQueries.append(q)
            addedQueries += 1
        }

        let existingTriggers = Set(sqlSnippets.map(\.trigger))
        for s in payload.sqlSnippets where !existingTriggers.contains(s.trigger) {
            sqlSnippets.append(s)
        }

        let existingPinnedIDs = Set(pinnedTables.map(\.id))
        for pin in payload.pinnedTables where !existingPinnedIDs.contains(pin.id) {
            pinnedTables.append(pin)
        }

        persistConnectionGroups()
        persistProfiles()
        persistSavedQueries()
        persistSQLSnippets()
        persistPinnedTables()

        let msg = "已解密导入 \(addedProfiles) 个连接（含凭据）、\(addedGroups) 个分组、\(addedQueries) 条已保存查询"
        statusMessage = msg
        return msg
    }

    @discardableResult
    func importThirdPartyCandidates(_ candidates: [ImportedConnectionCandidate]) -> Int {
        let selected = candidates.filter(\.isSelected)
        guard !selected.isEmpty else { return 0 }

        var groupIDByName: [String: String] = [:]
        for g in connectionGroups {
            groupIDByName[g.name] = g.id
        }

        var addedCount = 0
        for item in selected {
            var profile = item.profile
            if let gName = item.groupName, !gName.isEmpty {
                if let existingID = groupIDByName[gName] {
                    profile.groupID = existingID
                } else {
                    let newGroup = ConnectionGroup(name: gName)
                    connectionGroups.append(newGroup)
                    expandedGroupIDs.insert(newGroup.id)
                    groupIDByName[gName] = newGroup.id
                    profile.groupID = newGroup.id
                }
            }
            profiles.append(profile)
            addedCount += 1
        }

        persistConnectionGroups()
        persistProfiles()
        statusMessage = "已从第三方配置导入 \(addedCount) 个连接（请在连接编辑中补充密码）"
        return addedCount
    }

    // MARK: - 会话与未保存 SQL 草稿恢复

    func schedulePersistSessionTabs() {
        sessionTabsSaveTask?.cancel()
        sessionTabsSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled, let self else { return }
            self.persistSessionTabs()
        }
    }

    func flushPendingPersistence() {
        if sessionTabsSaveTask != nil {
            sessionTabsSaveTask?.cancel()
            sessionTabsSaveTask = nil
            persistSessionTabs(sync: true)
        }
        AppStorageFiles.flush()
    }

    func detachTab(id: UUID) {
        detachedTabIDs.insert(id)
        if activeTabID == id {
            activeTabID = sqlTabs.first(where: { !detachedTabIDs.contains($0.id) })?.id
            if activeTabID == nil {
                showingObjectBrowser = true
            }
        }
    }

    func reattachTab(id: UUID, activate: Bool = false) {
        detachedTabIDs.remove(id)
        if activate, sqlTabs.contains(where: { $0.id == id }) {
            showingObjectBrowser = false
            activeDesignerID = nil
            activeTabID = id
        }
    }

    func persistSessionTabs(sync: Bool = false) {
        sessionTabsSaveTask?.cancel()
        sessionTabsSaveTask = nil
        let drafts: [SavedSessionTab] = sqlTabs
            .filter { $0.tableName == nil }
            .prefix(20)
            .map { tab in
                SavedSessionTab(
                    title: tab.title,
                    connectionID: tab.connectionID,
                    database: tab.database,
                    schema: tab.schema,
                    sqlText: tab.sqlText,
                    isPinned: tab.isPinned ? true : nil
                )
            }
        if sync {
            AppStorageFiles.saveJSON(drafts, filename: Self.savedSessionTabsFile)
        } else {
            AppStorageFiles.saveJSONAsync(drafts, filename: Self.savedSessionTabsFile)
        }
    }

    private func restoreSessionTabs() {
        guard let saved = AppStorageFiles.loadJSON(
            [SavedSessionTab].self,
            filename: Self.savedSessionTabsFile,
            legacyUserDefaultsKey: Self.savedSessionTabsKey
        ), !saved.isEmpty
        else { return }

        let validProfileIDs = Set(profiles.map(\.id))
        let restored: [SQLWorkspaceTab] = saved.compactMap { item in
            guard validProfileIDs.contains(item.connectionID) else { return nil }
            return SQLWorkspaceTab(
                title: item.title,
                connectionID: item.connectionID,
                database: item.database,
                schema: item.schema,
                tableName: nil,
                sqlText: item.sqlText,
                statusMessage: "已自动恢复草稿",
                isPinned: item.isPinned ?? false
            )
        }
        if !restored.isEmpty {
            let pinned = restored.filter(\.isPinned)
            let unpinned = restored.filter { !$0.isPinned }
            sqlTabs = pinned + unpinned
            if let first = sqlTabs.first {
                selectedProfileID = first.connectionID
                selectedDatabase = first.database
                selectedSchema = first.schema
                activeTabID = first.id
            }
        }
    }

    // MARK: - 收藏表（Pin）管理

    func isTablePinned(connectionID: String, database: String, schema: String?, tableName: String) -> Bool {
        let targetID = PinnedTableEntry(
            connectionID: connectionID,
            database: database,
            schema: schema,
            tableName: tableName
        ).id
        return pinnedTables.contains { $0.id == targetID }
    }

    func togglePinTable(
        connectionID: String,
        database: String,
        schema: String?,
        tableName: String,
        kind: DatabaseObjectKind = .table
    ) {
        let entry = PinnedTableEntry(
            connectionID: connectionID,
            database: database,
            schema: schema,
            tableName: tableName,
            kind: kind
        )
        if let idx = pinnedTables.firstIndex(where: { $0.id == entry.id }) {
            pinnedTables.remove(at: idx)
            statusMessage = "已取消收藏「\(tableName)」"
        } else {
            pinnedTables.append(entry)
            let scopeKey = objectCacheKey(connectionID: connectionID, database: database, schema: schema)
            collapsedPinnedScopeKeys.remove(scopeKey)
            statusMessage = "已收藏「\(tableName)」"
        }
        persistPinnedTables()
    }

    func pinnedTables(for connectionID: String, database: String, schema: String?) -> [PinnedTableEntry] {
        let keyword = sidebarFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return pinnedTables.filter { entry in
            guard entry.connectionID == connectionID,
                  entry.database == database,
                  entry.schema == schema
            else { return false }
            if keyword.isEmpty { return true }
            return entry.tableName.lowercased().contains(keyword)
        }
    }

    func persistPinnedTables() {
        AppStorageFiles.saveJSONAsync(pinnedTables, filename: Self.pinnedTablesFile)
    }

    private static func loadPinnedTables() -> [PinnedTableEntry] {
        AppStorageFiles.loadJSON([PinnedTableEntry].self, filename: pinnedTablesFile) ?? []
    }

    // MARK: - 引擎与作用域辅助

    func profile(for connectionID: String) -> ConnectionProfile? {
        profiles.first { $0.id == connectionID }
    }

    func engine(for connectionID: String) -> DatabaseEngine {
        profile(for: connectionID)?.engine ?? .mysql
    }

    func isPostgreSQL(connectionID: String) -> Bool {
        engine(for: connectionID) == .postgresql
    }

    func isSQLite(connectionID: String) -> Bool {
        engine(for: connectionID) == .sqlite
    }

    private static let sqliteFileExtensions: Set<String> = ["db", "sqlite", "sqlite3", "db3", "s3db"]

    /// 统一处理通过 Finder 双击、右键「打开方式」或拖拽传入的本地文件（.sqlite/.db/.sql）
    func handleOpenedFileURLs(_ urls: [URL]) async {
        for url in urls where url.isFileURL {
            let ext = url.pathExtension.lowercased()
            if ext == "sql" {
                openSQLFile(at: url)
            } else if Self.sqliteFileExtensions.contains(ext) {
                await openSQLiteFile(url: url)
            }
        }
    }

    /// 打开或创建一个本地 SQLite 连接（用于拖拽或双击 .db / .sqlite / .sqlite3 文件）
    func openSQLiteFile(url: URL) async {
        let standardizedPath = url.standardizedFileURL.path
        if let existing = profiles.first(where: {
            $0.engine == .sqlite
                && URL(fileURLWithPath: $0.database).standardizedFileURL.path == standardizedPath
        }) {
            expandedConnectionIDs.insert(existing.id)
            await selectAndConnect(profile: existing)
            let dbName = databasesByConnection[existing.id]?.first?.name ?? "main"
            expandedDatabaseKeys.insert(databaseKey(connectionID: existing.id, database: dbName))
            await expandAndLoadDatabase(connectionID: existing.id, database: dbName)
            selectedProfileID = existing.id
            selectedDatabase = dbName
            activeDesignerID = nil
            showingObjectBrowser = true
            statusMessage = "已打开 SQLite 连接「\(existing.name)」"
            return
        }

        let baseName = url.deletingPathExtension().lastPathComponent
        let profile = ConnectionProfile(
            name: baseName.isEmpty ? "SQLite" : baseName,
            engine: .sqlite,
            host: "",
            port: 0,
            username: "",
            database: standardizedPath
        )
        await saveConnection(profile, password: "", sshPassword: "", sshPassphrase: "", redisSentinelPassword: "")
        expandedConnectionIDs.insert(profile.id)
        await selectAndConnect(profile: profile)
        let dbName = databasesByConnection[profile.id]?.first?.name ?? "main"
        expandedDatabaseKeys.insert(databaseKey(connectionID: profile.id, database: dbName))
        await expandAndLoadDatabase(connectionID: profile.id, database: dbName)
        selectedProfileID = profile.id
        selectedDatabase = dbName
        activeDesignerID = nil
        showingObjectBrowser = true
        statusMessage = "已创建并打开 SQLite 连接「\(profile.name)」"
    }

    func databaseKey(connectionID: String, database: String) -> String {
        "\(connectionID)::\(database)"
    }

    func schemaKey(connectionID: String, database: String, schema: String) -> String {
        "\(connectionID)::\(database)::\(schema)"
    }

    func objectCacheKey(connectionID: String, database: String, schema: String?) -> String {
        if isPostgreSQL(connectionID: connectionID) {
            let s = (schema?.trimmingCharacters(in: .whitespaces).isEmpty == false) ? schema! : "public"
            return schemaKey(connectionID: connectionID, database: database, schema: s)
        }
        return databaseKey(connectionID: connectionID, database: database)
    }

    nonisolated static func staticQuoteIdent(_ name: String, isPG: Bool) -> String {
        SQLBuilder.quoteIdent(name, isPG: isPG)
    }

    func quoteIdent(_ name: String, isPG: Bool) -> String {
        SQLBuilder.quoteIdent(name, isPG: isPG)
    }

    func qualifiedTableTarget(connectionID: String, database: String, schema: String?, tableName: String) -> String {
        SQLBuilder.qualifiedTableTarget(
            engine: engine(for: connectionID),
            database: database,
            schema: schema,
            tableName: tableName
        )
    }

    nonisolated static func staticSQLLiteral(_ value: String?, isPG: Bool) -> String {
        SQLBuilder.sqlLiteral(value, isPG: isPG)
    }

    func sqlLiteral(_ value: String?, isPG: Bool) -> String {
        SQLBuilder.sqlLiteral(value, isPG: isPG)
    }

    nonisolated static func staticEscapeCSV(_ value: String) -> String {
        SQLBuilder.escapeCSV(value)
    }

    func escapeCSV(_ value: String) -> String {
        SQLBuilder.escapeCSV(value)
    }

    // MARK: - 树形过滤与对象列表

    func updateVisibleDatabases(
        connectionID: String,
        visibleDatabases: [String]?,
        showSystemDatabases: Bool
    ) {
        guard let idx = profiles.firstIndex(where: { $0.id == connectionID }) else { return }
        profiles[idx].visibleDatabases = visibleDatabases
        profiles[idx].showSystemDatabases = showSystemDatabases
        persistProfiles()
        if let list = visibleDatabases {
            statusMessage = "已更新「\(profiles[idx].name)」侧边栏显示数据库（共 \(list.count) 个）"
        } else {
            statusMessage = "已恢复「\(profiles[idx].name)」显示全部数据库"
        }
    }

    func databases(for connectionID: String) -> [DatabaseNode] {
        let all = databasesByConnection[connectionID] ?? []
        var filtered = all
        if let profile = profile(for: connectionID), !profile.engine.isLocalFile {
            if !profile.showSystemDatabases {
                filtered = filtered.filter { !DatabaseEngine.isSystemDatabase($0.name, engine: profile.engine) }
            }
            if let allowed = profile.visibleDatabases {
                let allowedSet = Set(allowed)
                filtered = filtered.filter { allowedSet.contains($0.name) }
            }
        }
        let filter = sidebarFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !filter.isEmpty else { return filtered }
        return filtered.filter { db in
            if db.name.lowercased().contains(filter) { return true }
            if isPostgreSQL(connectionID: connectionID) {
                let schs = schemasByDatabase[databaseKey(connectionID: connectionID, database: db.name)] ?? []
                if schs.contains(where: { sch in
                    if sch.lowercased().contains(filter) { return true }
                    let objs = objectsByDatabase[schemaKey(connectionID: connectionID, database: db.name, schema: sch)] ?? []
                    return objs.contains { $0.name.lowercased().contains(filter) }
                }) {
                    return true
                }
            }
            let childTables = tablesByDatabase[databaseKey(connectionID: connectionID, database: db.name)] ?? []
            return childTables.contains { $0.name.lowercased().contains(filter) }
        }
    }

    func schemas(for connectionID: String, database: String) -> [String] {
        let all = schemasByDatabase[databaseKey(connectionID: connectionID, database: database)] ?? []
        let filter = sidebarFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !filter.isEmpty else { return all }
        if database.lowercased().contains(filter) { return all }
        return all.filter { sch in
            if sch.lowercased().contains(filter) { return true }
            let objs = objectsByDatabase[schemaKey(connectionID: connectionID, database: database, schema: sch)] ?? []
            return objs.contains { $0.name.lowercased().contains(filter) }
        }
    }

    func objects(for connectionID: String, database: String, schema: String? = nil, kind: DatabaseObjectKind? = nil) -> [DatabaseObjectItem] {
        let key = objectCacheKey(connectionID: connectionID, database: database, schema: schema)
        let all = objectsByDatabase[key] ?? []
        let filteredByKind = kind.map { k in all.filter { $0.kind == k } } ?? all
        let filter = sidebarFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !filter.isEmpty else { return filteredByKind }
        if database.lowercased().contains(filter) { return filteredByKind }
        if let schema, schema.lowercased().contains(filter) { return filteredByKind }
        return filteredByKind.filter { $0.name.lowercased().contains(filter) }
    }

    var currentBrowserObjects: [DatabaseObjectItem] {
        guard let connID = selectedProfileID, let db = selectedDatabase else { return [] }
        let key = objectCacheKey(connectionID: connID, database: db, schema: selectedSchema)
        let all = objectsByDatabase[key] ?? []
        switch objectBrowserFilter {
        case .all:
            return all
        case .kind(let kind):
            return all.filter { $0.kind == kind }
        }
    }

    /// 按 LRU 顺序写入表列元数据缓存（单次赋值，避免在 didSet 中循环触发 @Observable 通知）
    func cacheTableColumns(_ cols: [ColumnMetadata], forKey key: String) {
        var next = columnsByTable
        next[key] = cols
        columnsCacheOrder.removeAll { $0 == key }
        columnsCacheOrder.append(key)
        if next.count > 300 {
            let targetCount = 240
            while next.count > targetCount, !columnsCacheOrder.isEmpty {
                let oldest = columnsCacheOrder.removeFirst()
                if oldest != key {
                    next.removeValue(forKey: oldest)
                }
            }
            if next.count > targetCount {
                let excess = next.count - targetCount
                for k in next.keys.filter({ $0 != key }).prefix(excess) {
                    next.removeValue(forKey: k)
                }
            }
        }
        columnsByTable = next
    }

    /// 按 LRU 顺序写入 Redis DB 快照缓存（单次赋值，避免在 didSet 中循环触发 @Observable 通知）
    func cacheRedisDBSnapshot(_ snapshot: RedisDBSnapshot, forKey key: String) {
        var next = redisDBSnapshots
        next[key] = snapshot
        redisSnapshotOrder.removeAll { $0 == key }
        redisSnapshotOrder.append(key)
        if next.count > 12 {
            let targetCount = 10
            while next.count > targetCount, !redisSnapshotOrder.isEmpty {
                let oldest = redisSnapshotOrder.removeFirst()
                if oldest != key {
                    next.removeValue(forKey: oldest)
                }
            }
            if next.count > targetCount {
                let excess = next.count - targetCount
                for k in next.keys.filter({ $0 != key }).prefix(excess) {
                    next.removeValue(forKey: k)
                }
            }
        }
        redisDBSnapshots = next
    }

    func tableCacheKey(connectionID: String, database: String, schema: String?, table: String) -> String {
        "\(objectCacheKey(connectionID: connectionID, database: database, schema: schema))::\(table.lowercased())"
    }

    var sqlCompletionItems: [SQLCompletionItem] {
        guard let connID = activeTab?.connectionID ?? selectedProfileID else {
            return []
        }

        let db = activeTab?.database ?? selectedDatabase
        let schema = activeTab?.schema ?? selectedSchema
        let activeTableName = activeTab?.tableName ?? ""
        let activeCols = columns
        let cacheKey = "\(metadataCacheVersion)|\(connID)|\(db ?? "")|\(schema ?? "")|\(activeTableName)|\(activeCols.count)|\(activeCols.first?.name ?? "")"
        if cachedCompletionKey == cacheKey {
            return cachedCompletionItems
        }

        var items: [SQLCompletionItem] = []

        if let dbs = databasesByConnection[connID] {
            for dbItem in dbs {
                items.append(SQLCompletionItem(text: dbItem.name, kind: .database, detail: "数据库"))
            }
        }

        if let db {
            let scopePrefix = objectCacheKey(connectionID: connID, database: db, schema: schema)
            let objs = objectsByDatabase[scopePrefix] ?? []
            for obj in objs {
                if obj.kind == .table {
                    items.append(SQLCompletionItem(text: obj.name, kind: .table, detail: obj.comment ?? "表"))
                } else if obj.kind == .view {
                    items.append(SQLCompletionItem(text: obj.name, kind: .view, detail: obj.comment ?? "视图"))
                }
            }

            // 当前已打开表的字段
            for col in activeCols {
                let comment = col.comment?.trimmingCharacters(in: .whitespacesAndNewlines)
                let detail = (comment?.isEmpty == false) ? comment! : (activeTab?.tableName ?? "字段")
                items.append(SQLCompletionItem(text: col.name, kind: .column, detail: detail))
            }

            // 当前库中已缓存字段的表列（去重由 SQLTextEditor 负责，优先保留当前表）
            let cachePrefix = "\(scopePrefix)::"
            for (key, cols) in columnsByTable where key.hasPrefix(cachePrefix) {
                let tblName = String(key.dropFirst(cachePrefix.count))
                for col in cols {
                    let comment = col.comment?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let detail = (comment?.isEmpty == false) ? comment! : tblName
                    items.append(SQLCompletionItem(text: col.name, kind: .column, detail: detail))
                }
            }
        }

        cachedCompletionKey = cacheKey
        cachedCompletionItems = items
        return items
    }

    var columnsByTableForCurrentContext: [String: [ColumnMetadata]] {
        guard let connID = activeTab?.connectionID ?? selectedProfileID,
              let db = activeTab?.database ?? selectedDatabase
        else { return [:] }
        let schema = activeTab?.schema ?? selectedSchema
        let activeTableName = activeTab?.tableName ?? ""
        let activeCols = columns
        let cacheKey = "\(metadataCacheVersion)|\(connID)|\(db)|\(schema ?? "")|\(activeTableName)|\(activeCols.count)"
        if cachedContextColsKey == cacheKey {
            return cachedContextCols
        }

        let scopePrefix = objectCacheKey(connectionID: connID, database: db, schema: schema) + "::"
        var map: [String: [ColumnMetadata]] = [:]
        for (key, cols) in columnsByTable where key.hasPrefix(scopePrefix) {
            let tableName = String(key.dropFirst(scopePrefix.count))
            map[tableName] = cols
        }
        if let activeTbl = activeTab?.tableName, !activeCols.isEmpty {
            map[activeTbl.lowercased()] = activeCols
        }
        cachedContextColsKey = cacheKey
        cachedContextCols = map
        return map
    }

    func sqlCompletionItems(for tab: SQLWorkspaceTab) -> [SQLCompletionItem] {
        let connID = tab.connectionID
        let db = tab.database
        let schema = tab.schema
        let activeCols = tab.columns

        var items: [SQLCompletionItem] = []
        if let dbs = databasesByConnection[connID] {
            for dbItem in dbs {
                items.append(SQLCompletionItem(text: dbItem.name, kind: .database, detail: "数据库"))
            }
        }
        if let db {
            let scopePrefix = objectCacheKey(connectionID: connID, database: db, schema: schema)
            let objs = objectsByDatabase[scopePrefix] ?? []
            for obj in objs {
                if obj.kind == .table {
                    items.append(SQLCompletionItem(text: obj.name, kind: .table, detail: obj.comment ?? "表"))
                } else if obj.kind == .view {
                    items.append(SQLCompletionItem(text: obj.name, kind: .view, detail: obj.comment ?? "视图"))
                }
            }
            for col in activeCols {
                let comment = col.comment?.trimmingCharacters(in: .whitespacesAndNewlines)
                let detail = (comment?.isEmpty == false) ? comment! : (tab.tableName ?? "字段")
                items.append(SQLCompletionItem(text: col.name, kind: .column, detail: detail))
            }
            let cachePrefix = "\(scopePrefix)::"
            for (key, cols) in columnsByTable where key.hasPrefix(cachePrefix) {
                let tblName = String(key.dropFirst(cachePrefix.count))
                for col in cols {
                    let comment = col.comment?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let detail = (comment?.isEmpty == false) ? comment! : tblName
                    items.append(SQLCompletionItem(text: col.name, kind: .column, detail: detail))
                }
            }
        }
        return items
    }

    func columnsByTable(for tab: SQLWorkspaceTab) -> [String: [ColumnMetadata]] {
        guard let db = tab.database else { return [:] }
        let scopePrefix = objectCacheKey(connectionID: tab.connectionID, database: db, schema: tab.schema) + "::"
        var map: [String: [ColumnMetadata]] = [:]
        for (key, cols) in columnsByTable where key.hasPrefix(scopePrefix) {
            let tableName = String(key.dropFirst(scopePrefix.count))
            map[tableName] = cols
        }
        if let activeTbl = tab.tableName, !tab.columns.isEmpty {
            map[activeTbl.lowercased()] = tab.columns
        }
        return map
    }

    func ensureColumnsLoadedForCompletion(tableName: String, tabID: UUID? = nil) async {
        let trimmed = tableName.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetTab = tabID.flatMap { id in sqlTabs.first(where: { $0.id == id }) } ?? activeTab
        guard !trimmed.isEmpty,
              let connID = targetTab?.connectionID ?? selectedProfileID,
              let db = targetTab?.database ?? selectedDatabase,
              engine(for: connID).isSQL
        else { return }

        let schema = targetTab?.schema ?? selectedSchema
        let key = tableCacheKey(connectionID: connID, database: db, schema: schema, table: trimmed)
        if columnsByTable[key] != nil {
            return
        }

        let scopeKey = objectCacheKey(connectionID: connID, database: db, schema: schema)
        let matchingObj = (objectsByDatabase[scopeKey] ?? []).first {
            ($0.kind == .table || $0.kind == .view) && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }
        let targetTableName = matchingObj?.name ?? trimmed
        if let cols = try? await backend.getColumns(connectionId: connID, database: db, schema: schema, table: targetTableName),
           !cols.isEmpty {
            cacheTableColumns(cols, forKey: tableCacheKey(connectionID: connID, database: db, schema: schema, table: targetTableName))
        }
    }

    // MARK: - 持久化（连接配置、查询历史、已保存查询）

    private static func loadSavedGroups() -> [ConnectionGroup] {
        guard let data = UserDefaults.standard.data(forKey: savedGroupsKey),
              let decoded = try? JSONDecoder().decode([ConnectionGroup].self, from: data)
        else {
            return []
        }
        return decoded
    }

    func persistConnectionGroups() {
        if let data = try? JSONEncoder().encode(connectionGroups) {
            UserDefaults.standard.set(data, forKey: Self.savedGroupsKey)
        }
    }

    var ungroupedProfiles: [ConnectionProfile] {
        let validGroupIDs = Set(connectionGroups.map(\.id))
        return profiles.filter { profile in
            guard let gid = profile.groupID else { return true }
            return !validGroupIDs.contains(gid)
        }
    }

    func profiles(inGroup groupID: String) -> [ConnectionProfile] {
        profiles.filter { $0.groupID == groupID }
    }

    func createGroup(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let group = ConnectionGroup(name: trimmed)
        connectionGroups.append(group)
        expandedGroupIDs.insert(group.id)
        persistConnectionGroups()
        statusMessage = "已新建分组「\(trimmed)」"
    }

    func renameGroup(id: String, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = connectionGroups.firstIndex(where: { $0.id == id })
        else { return }
        connectionGroups[idx].name = trimmed
        persistConnectionGroups()
        statusMessage = "分组已重命名为「\(trimmed)」"
    }

    func deleteGroup(id: String) {
        for idx in profiles.indices where profiles[idx].groupID == id {
            profiles[idx].groupID = nil
        }
        connectionGroups.removeAll { $0.id == id }
        expandedGroupIDs.remove(id)
        persistConnectionGroups()
        persistProfiles()
        statusMessage = "已删除分组（组内连接已移至未分组）"
    }

    func moveConnection(_ profile: ConnectionProfile, toGroupID groupID: String?) {
        guard let idx = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        profiles[idx].groupID = groupID
        if let groupID {
            expandedGroupIDs.insert(groupID)
        }
        persistProfiles()
        if let groupID, let gName = connectionGroups.first(where: { $0.id == groupID })?.name {
            statusMessage = "已将「\(profile.name)」移入分组「\(gName)」"
        } else {
            statusMessage = "已将「\(profile.name)」移出分组"
        }
    }

    func reorderConnection(sourceID: String, targetID: String) {
        guard sourceID != targetID,
              let sourceIdx = profiles.firstIndex(where: { $0.id == sourceID }),
              let targetIdx = profiles.firstIndex(where: { $0.id == targetID })
        else { return }

        var moving = profiles.remove(at: sourceIdx)
        let targetGroupID = profiles[targetIdx > sourceIdx ? targetIdx - 1 : targetIdx].groupID
        moving.groupID = targetGroupID

        let insertIdx = (sourceIdx < targetIdx) ? targetIdx : targetIdx
        let clampedIdx = min(insertIdx, profiles.count)
        profiles.insert(moving, at: clampedIdx)

        if let gid = targetGroupID {
            expandedGroupIDs.insert(gid)
        }
        persistProfiles()
    }

    func reorderGroup(sourceID: String, targetID: String) {
        guard sourceID != targetID,
              let sourceIdx = connectionGroups.firstIndex(where: { $0.id == sourceID }),
              let targetIdx = connectionGroups.firstIndex(where: { $0.id == targetID })
        else { return }

        let moving = connectionGroups.remove(at: sourceIdx)
        let clampedIdx = min(targetIdx, connectionGroups.count)
        connectionGroups.insert(moving, at: clampedIdx)
        persistConnectionGroups()
    }

    func requestDisconnectAllConnections() {
        let targets = profiles.filter { connectedIDs.contains($0.id) }
        requestDisconnectMultiple(targets: targets, doneMessage: "已关闭所有连接")
    }

    func requestDisconnectGroup(id: String) {
        let targets = profiles(inGroup: id).filter { connectedIDs.contains($0.id) }
        let doneMsg: String
        if let gName = connectionGroups.first(where: { $0.id == id })?.name {
            doneMsg = "已关闭分组「\(gName)」内连接"
        } else {
            doneMsg = "已关闭组内连接"
        }
        requestDisconnectMultiple(targets: targets, doneMessage: doneMsg)
    }

    private func requestDisconnectMultiple(targets: [ConnectionProfile], doneMessage: String) {
        guard !targets.isEmpty else { return }
        let targetIDs = Set(targets.map(\.id))
        let openTxTabs = sqlTabs.filter {
            targetIDs.contains($0.connectionID) && $0.hasUncommittedManualTransaction
        }
        if !openTxTabs.isEmpty {
            let names = openTxTabs.prefix(3).map(\.title).joined(separator: "、")
            let suffix = openTxTabs.count > 3 ? " 等 \(openTxTabs.count) 个标签页" : ""
            pendingTransactionPrompt = PendingTransactionPrompt(
                title: "存在未提交的手动事务",
                message: "待关闭的连接中（\(names)\(suffix)）仍有未提交的手动事务。断开连接前请选择提交或回滚这些事务：",
                actionName: "批量断开连接",
                onCommitAndProceed: { [weak self] in
                    guard let self else { return }
                    for tab in openTxTabs {
                        let ok = await self.commitTransaction(tabID: tab.id, reopen: false)
                        if !ok { return }
                    }
                    for profile in targets {
                        await self.disconnect(profile: profile)
                    }
                    self.statusMessage = doneMessage
                },
                onRollbackAndProceed: { [weak self] in
                    guard let self else { return }
                    for tab in openTxTabs {
                        await self.rollbackTransaction(tabID: tab.id, reopen: false)
                    }
                    for profile in targets {
                        await self.disconnect(profile: profile)
                    }
                    self.statusMessage = doneMessage
                }
            )
            return
        }

        let dirtyGridTabs = sqlTabs.filter {
            targetIDs.contains($0.connectionID) && $0.hasAnyPendingGridChanges
        }
        let dirtyDesigners = designerTabs.filter {
            targetIDs.contains($0.connectionID) && $0.hasUnsavedChanges
        }
        let dirtySQLTabs = sqlTabs.filter {
            targetIDs.contains($0.connectionID) && $0.isModified
        }
        if !dirtyGridTabs.isEmpty || !dirtyDesigners.isEmpty || !dirtySQLTabs.isEmpty {
            var parts: [String] = []
            if !dirtyGridTabs.isEmpty { parts.append("\(dirtyGridTabs.count) 个表格修改") }
            if !dirtyDesigners.isEmpty { parts.append("\(dirtyDesigners.count) 个表设计器修改") }
            if !dirtySQLTabs.isEmpty { parts.append("\(dirtySQLTabs.count) 个未保存的 SQL 文件/查询") }
            pendingGridDiscardPrompt = PendingGridDiscardPrompt(
                actionName: "批量断开连接",
                message: "待关闭的连接下仍有 \(parts.joined(separator: "、"))。断开连接不会自动提交这些更改，确定继续吗？",
                onDiscard: { [weak self] in
                    guard let self else { return }
                    for profile in targets {
                        await self.disconnect(profile: profile)
                    }
                    self.statusMessage = doneMessage
                }
            )
            return
        }

        Task {
            for profile in targets {
                await disconnect(profile: profile)
            }
            statusMessage = doneMessage
        }
    }

    func disconnectAllConnections() async {
        let targets = profiles.filter { connectedIDs.contains($0.id) }
        for profile in targets {
            await disconnect(profile: profile)
        }
        statusMessage = "已关闭所有连接"
    }

    func disconnectGroup(id: String) async {
        let targets = profiles(inGroup: id).filter { connectedIDs.contains($0.id) }
        for profile in targets {
            await disconnect(profile: profile)
        }
        if let gName = connectionGroups.first(where: { $0.id == id })?.name {
            statusMessage = "已关闭分组「\(gName)」内连接"
        }
    }

    func refreshConnectedSidebar() async {
        let targets = profiles.filter { connectedIDs.contains($0.id) }
        guard !targets.isEmpty else {
            statusMessage = "已刷新"
            return
        }
        let busyToken = beginBusy()
        defer { endBusy(busyToken) }
        var refreshed = 0
        for profile in targets {
            if let dbs = try? await backend.listDatabases(connectionId: profile.id) {
                databasesByConnection[profile.id] = dbs
                refreshed += 1
            }
        }
        statusMessage = "已刷新 \(refreshed) 个已打开连接"
    }

    private static func loadSavedProfiles() -> [ConnectionProfile] {
        guard let data = UserDefaults.standard.data(forKey: savedProfilesKey),
              let decoded = try? JSONDecoder().decode([ConnectionProfile].self, from: data)
        else {
            return []
        }
        return decoded
    }

    func persistProfiles() {
        if let data = try? JSONEncoder().encode(profiles) {
            UserDefaults.standard.set(data, forKey: Self.savedProfilesKey)
        }
    }

    private static func loadQueryHistory() -> [QueryHistoryItem] {
        AppStorageFiles.loadJSON(
            [QueryHistoryItem].self,
            filename: queryHistoryFile,
            legacyUserDefaultsKey: queryHistoryKey
        ) ?? []
    }

    func recordHistory(
        sql: String,
        connectionID: String? = nil,
        database: String?,
        schema: String? = nil,
        durationMs: UInt64,
        rowCount: Int,
        error: String?
    ) {
        let maxHistorySQLChars = 16_384
        let storedSQL: String
        if sql.count > maxHistorySQLChars {
            storedSQL = String(sql.prefix(maxHistorySQLChars)) + "\n-- [历史记录已截断，原长 \(sql.count) 字符]"
        } else {
            storedSQL = sql
        }
        let item = QueryHistoryItem(
            sql: storedSQL,
            connectionID: connectionID ?? activeTab?.connectionID ?? selectedProfileID,
            database: database,
            schema: schema ?? activeTab?.schema,
            executedAt: Date(),
            durationMs: durationMs,
            rowCount: rowCount,
            succeeded: error == nil,
            errorMessage: error
        )
        queryHistory.insert(item, at: 0)
        if queryHistory.count > 1000 {
            queryHistory = Array(queryHistory.prefix(1000))
        }
        AppStorageFiles.saveJSONAsync(queryHistory, filename: Self.queryHistoryFile)
    }

    func clearQueryHistory() {
        queryHistory = []
        AppStorageFiles.removeFile(filename: Self.queryHistoryFile, legacyUserDefaultsKey: Self.queryHistoryKey)
    }

    func loadHistoryIntoEditor(_ item: QueryHistoryItem) {
        if activeTab == nil || activeTab?.tableName != nil {
            loadHistoryIntoNewTab(item)
            return
        }
        showingObjectBrowser = false
        activeDesignerID = nil
        sqlText = item.sql
    }

    func loadHistoryIntoNewTab(_ item: QueryHistoryItem) {
        let connID = item.connectionID ?? activeTab?.connectionID ?? selectedProfileID ?? profiles.first(where: { $0.engine.isSQL })?.id
        guard let connID else { return }
        openNewQuery(
            connectionID: connID,
            database: item.database ?? selectedDatabase ?? "",
            schema: item.schema ?? selectedSchema
        )
        sqlText = item.sql
    }

    func renameSQLTab(tabID: UUID, newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = tabIndex(for: tabID) else { return }
        sqlTabs[idx].title = trimmed
        schedulePersistSessionTabs()
    }

    private static func loadSavedQueries() -> [SavedQueryItem] {
        AppStorageFiles.loadJSON(
            [SavedQueryItem].self,
            filename: savedQueriesFile,
            legacyUserDefaultsKey: savedQueriesKey
        ) ?? []
    }

    private func persistSavedQueries() {
        AppStorageFiles.saveJSONAsync(savedQueries, filename: Self.savedQueriesFile)
    }

    func savedQueries(for connectionID: String, database: String, schema: String? = nil) -> [SavedQueryItem] {
        savedQueries.filter { q in
            q.connectionID == connectionID
                && (q.database == database || q.database == nil)
                && (schema == nil || q.schema == nil || q.schema == schema)
        }
    }

    func saveCurrentQuery(name: String, folder: String? = nil) {
        guard let tab = activeTab else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let cleanFolder = folder?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedFolder = (cleanFolder?.isEmpty == false) ? cleanFolder : nil

        if let existingID = tab.savedQueryID,
           let existingIdx = savedQueries.firstIndex(where: { $0.id == existingID }) {
            savedQueries[existingIdx].name = trimmed
            savedQueries[existingIdx].sql = tab.sqlText
            savedQueries[existingIdx].database = tab.database ?? selectedDatabase
            savedQueries[existingIdx].schema = tab.schema ?? selectedSchema
            savedQueries[existingIdx].folder = normalizedFolder
            savedQueries[existingIdx].updatedAt = Date()
            tab.title = trimmed
            tab.savedSQLSnapshot = tab.sqlText
            persistSavedQueries()
            statusMessage = "已更新保存的查询「\(trimmed)」"
            return
        }

        let item = SavedQueryItem(
            name: trimmed,
            connectionID: tab.connectionID,
            database: tab.database ?? selectedDatabase,
            schema: tab.schema ?? selectedSchema,
            sql: tab.sqlText,
            updatedAt: Date(),
            folder: normalizedFolder
        )
        savedQueries.insert(item, at: 0)
        tab.savedQueryID = item.id
        tab.savedSQLSnapshot = tab.sqlText
        tab.title = trimmed
        persistSavedQueries()
        statusMessage = "已保存查询「\(trimmed)」"
    }

    func openSavedQuery(_ item: SavedQueryItem) {
        selectedProfileID = item.connectionID
        if let db = item.database { selectedDatabase = db }
        if let sch = item.schema { selectedSchema = sch }
        if let existing = sqlTabs.first(where: { $0.savedQueryID == item.id }) {
            activeTabID = existing.id
            activeDesignerID = nil
            showingObjectBrowser = false
            return
        }
        let tab = SQLWorkspaceTab(
            title: item.name,
            connectionID: item.connectionID,
            database: item.database,
            schema: item.schema,
            tableName: nil,
            sqlText: item.sql,
            statusMessage: "已打开保存的查询：\(item.name)"
        )
        tab.savedQueryID = item.id
        tab.savedSQLSnapshot = item.sql
        sqlTabs.append(tab)
        activeTabID = tab.id
        activeDesignerID = nil
        showingObjectBrowser = false
    }

    func deleteSavedQuery(_ item: SavedQueryItem) {
        savedQueries.removeAll { $0.id == item.id }
        persistSavedQueries()
        statusMessage = "已删除保存的查询「\(item.name)」"
    }

    @discardableResult
    func openSQLInNewTab(
        title: String,
        sql: String,
        connectionID: String? = nil,
        database: String? = nil,
        schema: String? = nil
    ) -> UUID {
        let connID = connectionID ?? selectedProfileID ?? ""
        let db = database ?? selectedDatabase
        let sc = schema ?? selectedSchema
        let tab = SQLWorkspaceTab(
            title: title,
            connectionID: connID,
            database: db,
            schema: sc,
            sqlText: sql,
            statusMessage: "就绪"
        )
        sqlTabs.append(tab)
        activeTabID = tab.id
        activeDesignerID = nil
        showingObjectBrowser = false
        schedulePersistSessionTabs()
        return tab.id
    }

    // MARK: - 连接与树形展开

    func selectAndConnect(profile: ConnectionProfile) async {
        selectedProfileID = profile.id
        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            if !connectedIDs.contains(profile.id) {
                let password = KeychainService.loadPassword(account: profile.id)
                let sshPass = KeychainService.loadPassword(account: "\(profile.id)::ssh")
                let sshPhrase = KeychainService.loadPassword(account: "\(profile.id)::ssh_passphrase")
                _ = try await backend.connect(
                    profile: profile,
                    password: password,
                    sshPassword: sshPass.isEmpty ? nil : sshPass,
                    sshPassphrase: sshPhrase.isEmpty ? nil : sshPhrase
                )
                connectedIDs.insert(profile.id)
            }
            expandedConnectionIDs.insert(profile.id)
            statusMessage = "已连接 \(profile.name)"

            let dbs = try await backend.listDatabases(connectionId: profile.id)
            databasesByConnection[profile.id] = dbs

            // 仅列出数据库，不自动打开或默认加载第一个库（MySQL/PostgreSQL/Redis 均一致）
            if selectedProfileID == profile.id {
                selectedDatabase = nil
                selectedSchema = nil
                selectedTable = nil
                showingObjectBrowser = false
                if profile.engine == .redis {
                    redisKeys = []
                    bumpRedisKeyListRevision()
                    redisNextCursor = 0
                    selectedRedisKey = nil
                    redisValueDetail = nil
                    redisValueText = ""
                    redisTTLInput = "-1"
                    redisSlowlogText = ""
                }
            }
            statusMessage = "已连接 \(profile.name)（共 \(dbs.count) 个数据库）"
        } catch {
            if let prompt = extractSSHHostKeyPrompt(from: error) {
                pendingSSHHostKeyPrompt = prompt
                pendingSSHHostKeyRetry = { [weak self] in
                    await self?.selectAndConnect(profile: profile)
                }
                statusMessage = "等待确认 SSH 主机指纹"
                return
            }
            if !connectedIDs.contains(profile.id) {
                expandedConnectionIDs.remove(profile.id)
            }
            errorMessage = formatError(error)
            statusMessage = "连接失败"
        }
    }

    func requestDisconnect(profile: ConnectionProfile) {
        let openTxTabs = sqlTabs.filter { $0.connectionID == profile.id && $0.hasUncommittedManualTransaction }
        if !openTxTabs.isEmpty {
            let names = openTxTabs.prefix(3).map(\.title).joined(separator: "、")
            let suffix = openTxTabs.count > 3 ? " 等 \(openTxTabs.count) 个标签页" : ""
            pendingTransactionPrompt = PendingTransactionPrompt(
                title: "存在未提交的手动事务",
                message: "连接「\(profile.name)」下（\(names)\(suffix)）仍有未提交的手动事务。断开连接前请选择提交或回滚这些事务：",
                actionName: "断开连接",
                onCommitAndProceed: { [weak self] in
                    guard let self else { return }
                    for tab in openTxTabs {
                        let ok = await self.commitTransaction(tabID: tab.id, reopen: false)
                        if !ok { return }
                    }
                    await self.disconnect(profile: profile)
                },
                onRollbackAndProceed: { [weak self] in
                    guard let self else { return }
                    for tab in openTxTabs {
                        await self.rollbackTransaction(tabID: tab.id, reopen: false)
                    }
                    await self.disconnect(profile: profile)
                }
            )
            return
        }
        let dirtyGridTabs = sqlTabs.filter { $0.connectionID == profile.id && $0.hasAnyPendingGridChanges }
        let dirtyDesigners = designerTabs.filter { $0.connectionID == profile.id && $0.hasUnsavedChanges }
        let dirtySQLTabs = sqlTabs.filter { $0.connectionID == profile.id && $0.isModified }
        if !dirtyGridTabs.isEmpty || !dirtyDesigners.isEmpty || !dirtySQLTabs.isEmpty {
            var parts: [String] = []
            if !dirtyGridTabs.isEmpty { parts.append("\(dirtyGridTabs.count) 个表格修改") }
            if !dirtyDesigners.isEmpty { parts.append("\(dirtyDesigners.count) 个表设计器修改") }
            if !dirtySQLTabs.isEmpty { parts.append("\(dirtySQLTabs.count) 个未保存的 SQL 文件/查询") }
            pendingGridDiscardPrompt = PendingGridDiscardPrompt(
                actionName: "断开连接",
                message: "连接「\(profile.name)」存在未保存的\(parts.joined(separator: "、"))，断开后这些修改将被丢弃。",
                onDiscard: { [weak self] in
                    await self?.disconnect(profile: profile)
                }
            )
            return
        }
        Task { await disconnect(profile: profile) }
    }

    func disconnect(profile: ConnectionProfile) async {
        let txSessionIDs = sqlTabs
            .filter { $0.connectionID == profile.id && $0.manualTransactionMode && $0.hasOpenTransaction }
            .map { $0.id.uuidString }
        for sid in txSessionIDs {
            await backend.closeTransactionSession(sessionId: sid)
        }
        await backend.disconnect(connectionId: profile.id)
        connectedIDs.remove(profile.id)
        expandedConnectionIDs.remove(profile.id)
        openedDatabaseKeys = openedDatabaseKeys.filter { !$0.hasPrefix("\(profile.id)::") }
        openedRedisDatabases.removeValue(forKey: profile.id)
        redisDBSnapshots = redisDBSnapshots.filter { !$0.key.hasPrefix("\(profile.id)::") }
        redisSnapshotOrder.removeAll { $0.hasPrefix("\(profile.id)::") }
        expandedDatabaseKeys = expandedDatabaseKeys.filter { !$0.hasPrefix("\(profile.id)::") }
        expandedSchemaKeys = expandedSchemaKeys.filter { !$0.hasPrefix("\(profile.id)::") }
        expandedCategoryKeys = expandedCategoryKeys.filter { !$0.hasPrefix("\(profile.id)::") }
        databasesByConnection.removeValue(forKey: profile.id)
        schemasByDatabase = schemasByDatabase.filter { !$0.key.hasPrefix("\(profile.id)::") }
        tablesByDatabase = tablesByDatabase.filter { !$0.key.hasPrefix("\(profile.id)::") }
        objectsByDatabase = objectsByDatabase.filter { !$0.key.hasPrefix("\(profile.id)::") }
        columnsByTable = columnsByTable.filter { !$0.key.hasPrefix("\(profile.id)::") }
        columnsCacheOrder.removeAll { $0.hasPrefix("\(profile.id)::") }
        sqlTabs.removeAll { $0.connectionID == profile.id }
        designerTabs.removeAll { $0.connectionID == profile.id }
        if activeTabIndex == nil {
            activeTabID = sqlTabs.first?.id
        }
        if let activeDID = activeDesignerID, !designerTabs.contains(where: { $0.id == activeDID }) {
            activeDesignerID = designerTabs.last?.id
        }
        if selectedProfileID == profile.id {
            selectedDatabase = nil
            selectedSchema = nil
            selectedTable = nil
            redisKeys = []
            bumpRedisKeyListRevision()
            selectedRedisKey = nil
            redisValueDetail = nil
            redisSlowlogText = ""
        }
        statusMessage = "已断开 \(profile.name)"
    }

    func deleteConnection(_ profile: ConnectionProfile) async {
        await disconnect(profile: profile)
        KeychainService.deletePassword(account: profile.id)
        KeychainService.deletePassword(account: "\(profile.id)::ssh")
        KeychainService.deletePassword(account: "\(profile.id)::ssh_passphrase")
        KeychainService.deletePassword(account: "\(profile.id)::redis_sentinel")
        KeychainService.deletePassword(account: "\(profile.id)::http_tunnel_token")
        profiles.removeAll { $0.id == profile.id }
        if pinnedTables.contains(where: { $0.connectionID == profile.id }) {
            pinnedTables.removeAll { $0.connectionID == profile.id }
            persistPinnedTables()
        }
        if selectedProfileID == profile.id {
            selectedProfileID = nil
        }
        persistProfiles()
    }

    func beginCreateConnection(inGroupID: String? = nil) {
        editingProfile = nil
        creatingConnectionGroupID = inGroupID
        showConnectionSheet = true
    }

    func beginEditConnection(_ profile: ConnectionProfile) {
        editingProfile = profile
        creatingConnectionGroupID = nil
        showConnectionSheet = true
    }

    func saveConnection(
        _ profile: ConnectionProfile,
        password: String,
        sshPassword: String = "",
        sshPassphrase: String = "",
        redisSentinelPassword: String = "",
        autoConnect: Bool = true
    ) async {
        creatingConnectionGroupID = nil
        let oldPassword = KeychainService.loadPassword(account: profile.id)
        let oldSSHPassword = KeychainService.loadPassword(account: "\(profile.id)::ssh")
        let oldSSHPassphrase = KeychainService.loadPassword(account: "\(profile.id)::ssh_passphrase")
        let oldSentinelPassword = KeychainService.loadPassword(account: "\(profile.id)::redis_sentinel")
        let credentialsChanged = oldPassword != password
            || (profile.sshTunnel?.enabled == true && (oldSSHPassword != sshPassword || oldSSHPassphrase != sshPassphrase))
            || (profile.engine == .redis && profile.redisMode == .sentinel && oldSentinelPassword != redisSentinelPassword)

        var keychainFailed = false
        if !KeychainService.savePassword(password, account: profile.id) {
            keychainFailed = true
        }
        if profile.sshTunnel?.enabled == true {
            if !KeychainService.savePassword(sshPassword, account: "\(profile.id)::ssh") {
                keychainFailed = true
            }
            if !KeychainService.savePassword(sshPassphrase, account: "\(profile.id)::ssh_passphrase") {
                keychainFailed = true
            }
        } else {
            KeychainService.deletePassword(account: "\(profile.id)::ssh")
            KeychainService.deletePassword(account: "\(profile.id)::ssh_passphrase")
        }
        if profile.engine == .redis && profile.redisMode == .sentinel {
            if !KeychainService.savePassword(redisSentinelPassword, account: "\(profile.id)::redis_sentinel") {
                keychainFailed = true
            }
        } else {
            KeychainService.deletePassword(account: "\(profile.id)::redis_sentinel")
        }

        if let idx = profiles.firstIndex(where: { $0.id == profile.id }) {
            let oldProfile = profiles[idx]
            let endpointChanged = oldProfile.engine != profile.engine
                || oldProfile.host != profile.host
                || oldProfile.port != profile.port
                || oldProfile.username != profile.username
                || oldProfile.database != profile.database
                || oldProfile.useTLS != profile.useTLS
                || oldProfile.tlsMode != profile.tlsMode
                || oldProfile.tlsInsecure != profile.tlsInsecure
                || oldProfile.sshTunnel != profile.sshTunnel
                || oldProfile.redisMode != profile.redisMode
                || oldProfile.redisNodes != profile.redisNodes
                || oldProfile.redisSentinelMaster != profile.redisSentinelMaster
            if autoConnect || endpointChanged || credentialsChanged {
                await disconnect(profile: oldProfile)
            }
            profiles[idx] = profile
        } else {
            profiles.append(profile)
        }
        persistProfiles()
        if autoConnect {
            await selectAndConnect(profile: profile)
        } else {
            statusMessage = "已保存连接「\(profile.name)」"
        }
        if keychainFailed {
            let warning = "警告：未能将密码写入系统钥匙串（其他已存密码未受影响，请检查钥匙串权限或解锁状态）。"
            if let existing = errorMessage, !existing.isEmpty {
                errorMessage = "\(existing)\n\(warning)"
            } else {
                errorMessage = warning
            }
            statusMessage = "钥匙串写入失败"
        }
    }

    /// 临时连接并拉取数据库列表（用于新建/编辑连接弹窗中的「显示数据库」选择，不污染现有连接池与钥匙串）
    func probeDatabases(
        profile: ConnectionProfile,
        password: String,
        sshPassword: String,
        sshPassphrase: String,
        redisSentinelPassword: String?
    ) async throws -> [DatabaseNode] {
        var probeProfile = profile
        probeProfile.id = "__dbx_probe_\(UUID().uuidString)"
        let connID = try await backend.connect(
            profile: probeProfile,
            password: password,
            sshPassword: profile.sshTunnel?.enabled == true ? sshPassword : nil,
            sshPassphrase: profile.sshTunnel?.enabled == true ? sshPassphrase : nil
        )
        let effectiveID = connID.isEmpty ? probeProfile.id : probeProfile.id
        do {
            let dbs = try await backend.listDatabases(connectionId: effectiveID)
            await backend.disconnect(connectionId: effectiveID)
            return dbs
        } catch {
            await backend.disconnect(connectionId: effectiveID)
            throw error
        }
    }

    func loadDatabaseSchemas(connectionID: String, database: String, forceRefresh: Bool = false) async {
        guard isPostgreSQL(connectionID: connectionID) else { return }
        let dbKey = databaseKey(connectionID: connectionID, database: database)
        if !forceRefresh, schemasByDatabase[dbKey] != nil {
            return
        }

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            let schemas = try await backend.listSchemas(connectionId: connectionID, database: database)
            guard connectedIDs.contains(connectionID) else { return }
            schemasByDatabase[dbKey] = schemas
            let defaultSchema = schemas.contains("public") ? "public" : schemas.first
            if selectedProfileID == connectionID && selectedDatabase == database && (selectedSchema == nil || !schemas.contains(selectedSchema ?? "")) {
                selectedSchema = defaultSchema
            }
            if let defaultSchema {
                expandedSchemaKeys.insert(schemaKey(connectionID: connectionID, database: database, schema: defaultSchema))
                await loadDatabaseObjects(connectionID: connectionID, database: database, schema: defaultSchema, forceRefresh: forceRefresh)
            }
        } catch {
            errorMessage = formatError(error)
            statusMessage = "加载 Schema 失败"
        }
    }

    func loadDatabaseObjects(
        connectionID: String,
        database: String,
        schema: String? = nil,
        forceRefresh: Bool = false
    ) async {
        let effectiveSchema = isPostgreSQL(connectionID: connectionID)
            ? ((schema?.trimmingCharacters(in: .whitespaces).isEmpty == false) ? schema : (selectedSchema ?? "public"))
            : nil
        let key = objectCacheKey(connectionID: connectionID, database: database, schema: effectiveSchema)
        if !forceRefresh, objectsByDatabase[key] != nil {
            return
        }

        let busyToken = beginBusy()
        errorMessage = nil
        defer { endBusy(busyToken) }

        do {
            let items = try await backend.listDatabaseObjects(
                connectionId: connectionID,
                database: database,
                schema: effectiveSchema
            )
            guard connectedIDs.contains(connectionID) else { return }
            if forceRefresh {
                let scopePrefix = "\(key)::"
                columnsByTable = columnsByTable.filter { !$0.key.hasPrefix(scopePrefix) }
                columnsCacheOrder.removeAll { $0.hasPrefix(scopePrefix) }
            }
            objectsByDatabase[key] = items
            tablesByDatabase[key] = items
                .filter { $0.kind == .table || $0.kind == .view }
                .map { TableNode(name: $0.name, tableType: $0.kind.rawValue, comment: $0.comment) }
            let scopeLabel = effectiveSchema.map { "\(database).\($0)" } ?? database
            statusMessage = "\(scopeLabel)：共 \(items.count) 个对象"
        } catch {
            errorMessage = formatError(error)
            statusMessage = "加载对象列表失败"
        }
    }

    func showObjectBrowser(
        connectionID: String,
        database: String,
        schema: String? = nil,
        filter: ObjectBrowserFilter
    ) async {
        selectedProfileID = connectionID
        selectedDatabase = database
        openedDatabaseKeys.insert(databaseKey(connectionID: connectionID, database: database))
        if isPostgreSQL(connectionID: connectionID) {
            selectedSchema = (schema?.trimmingCharacters(in: .whitespaces).isEmpty == false) ? schema : (selectedSchema ?? "public")
        } else {
            selectedSchema = nil
        }
        objectBrowserFilter = filter
        showingObjectBrowser = true
        activeDesignerID = nil
        selectedObjectID = nil
        await loadDatabaseObjects(connectionID: connectionID, database: database, schema: selectedSchema)
    }

    func expandAndLoadDatabase(connectionID: String, database: String) async {
        selectedProfileID = connectionID
        selectedDatabase = database
        let key = databaseKey(connectionID: connectionID, database: database)
        openedDatabaseKeys.insert(key)
        expandedDatabaseKeys.insert(key)

        guard engine(for: connectionID).isSQL else {
            await loadRedisKeys(reset: true)
            return
        }

        if isPostgreSQL(connectionID: connectionID) {
            await loadDatabaseSchemas(connectionID: connectionID, database: database)
        } else {
            selectedSchema = nil
            await loadDatabaseObjects(connectionID: connectionID, database: database)
        }
    }

    func requestCloseDatabase(connectionID: String, database: String) {
        let openTxTabs = sqlTabs.filter {
            $0.connectionID == connectionID && $0.database == database && $0.hasUncommittedManualTransaction
        }
        if !openTxTabs.isEmpty {
            let names = openTxTabs.prefix(3).map(\.title).joined(separator: "、")
            let suffix = openTxTabs.count > 3 ? " 等 \(openTxTabs.count) 个标签页" : ""
            pendingTransactionPrompt = PendingTransactionPrompt(
                title: "存在未提交的手动事务",
                message: "数据库「\(database)」下（\(names)\(suffix)）仍有未提交的手动事务。关闭数据库前请选择提交或回滚：",
                actionName: "关闭数据库",
                onCommitAndProceed: { [weak self] in
                    guard let self else { return }
                    for tab in openTxTabs {
                        let ok = await self.commitTransaction(tabID: tab.id, reopen: false)
                        if !ok { return }
                    }
                    self.closeDatabase(connectionID: connectionID, database: database)
                },
                onRollbackAndProceed: { [weak self] in
                    guard let self else { return }
                    for tab in openTxTabs {
                        await self.rollbackTransaction(tabID: tab.id, reopen: false)
                    }
                    self.closeDatabase(connectionID: connectionID, database: database)
                }
            )
            return
        }
        let dirtyGridTabs = sqlTabs.filter {
            $0.connectionID == connectionID && $0.database == database && $0.hasAnyPendingGridChanges
        }
        let dirtyDesigners = designerTabs.filter {
            $0.connectionID == connectionID && $0.database == database && $0.hasUnsavedChanges
        }
        let dirtySQLTabs = sqlTabs.filter {
            $0.connectionID == connectionID && $0.database == database && $0.isModified
        }
        if !dirtyGridTabs.isEmpty || !dirtyDesigners.isEmpty || !dirtySQLTabs.isEmpty {
            var parts: [String] = []
            if !dirtyGridTabs.isEmpty { parts.append("\(dirtyGridTabs.count) 个表格修改") }
            if !dirtyDesigners.isEmpty { parts.append("\(dirtyDesigners.count) 个表设计器修改") }
            if !dirtySQLTabs.isEmpty { parts.append("\(dirtySQLTabs.count) 个未保存的 SQL 文件/查询") }
            pendingGridDiscardPrompt = PendingGridDiscardPrompt(
                actionName: "关闭数据库",
                message: "数据库「\(database)」存在未保存的\(parts.joined(separator: "、"))，关闭后这些修改将被丢弃。",
                onDiscard: { [weak self] in
                    self?.closeDatabase(connectionID: connectionID, database: database)
                }
            )
            return
        }
        closeDatabase(connectionID: connectionID, database: database)
    }

    func closeDatabase(connectionID: String, database: String) {
        let dbKey = databaseKey(connectionID: connectionID, database: database)
        let prefix = "\(dbKey)::"
        let txSessionIDs = sqlTabs
            .filter { $0.connectionID == connectionID && $0.database == database && $0.manualTransactionMode && $0.hasOpenTransaction }
            .map { $0.id.uuidString }
        if !txSessionIDs.isEmpty {
            Task {
                for sid in txSessionIDs {
                    await backend.closeTransactionSession(sessionId: sid)
                }
            }
        }
        openedDatabaseKeys.remove(dbKey)
        expandedDatabaseKeys.remove(dbKey)
        expandedSchemaKeys = expandedSchemaKeys.filter { $0 != dbKey && !$0.hasPrefix(prefix) }
        expandedCategoryKeys = expandedCategoryKeys.filter { $0 != dbKey && !$0.hasPrefix(prefix) }
        schemasByDatabase.removeValue(forKey: dbKey)
        tablesByDatabase = tablesByDatabase.filter { $0.key != dbKey && !$0.key.hasPrefix(prefix) }
        objectsByDatabase = objectsByDatabase.filter { $0.key != dbKey && !$0.key.hasPrefix(prefix) }
        columnsByTable = columnsByTable.filter { !$0.key.hasPrefix(prefix) }
        columnsCacheOrder.removeAll { $0.hasPrefix(prefix) }

        sqlTabs.removeAll { $0.connectionID == connectionID && $0.database == database }
        designerTabs.removeAll { $0.connectionID == connectionID && $0.database == database }

        if activeTabIndex == nil {
            activeTabID = sqlTabs.first?.id
        }
        if let activeDID = activeDesignerID, !designerTabs.contains(where: { $0.id == activeDID }) {
            activeDesignerID = designerTabs.last?.id
        }

        if selectedProfileID == connectionID && selectedDatabase == database {
            selectedDatabase = activeTab?.database
            selectedSchema = activeTab?.schema
            selectedTable = activeTab?.tableName
            showingObjectBrowser = false
        }
        statusMessage = "已关闭数据库 \(database)"
    }

    func expandAndLoadSchema(connectionID: String, database: String, schema: String) async {
        selectedProfileID = connectionID
        selectedDatabase = database
        selectedSchema = schema
        expandedSchemaKeys.insert(schemaKey(connectionID: connectionID, database: database, schema: schema))
        await loadDatabaseObjects(connectionID: connectionID, database: database, schema: schema)
    }

    func testConnection(
        _ profile: ConnectionProfile,
        password: String,
        sshPassword: String = "",
        sshPassphrase: String = "",
        redisSentinelPassword: String? = nil,
        httpTunnelToken: String? = nil
    ) async -> Result<String, Error> {
        do {
            let msg = try await backend.testConnection(
                profile: profile,
                password: password,
                sshPassword: sshPassword.isEmpty ? nil : sshPassword,
                sshPassphrase: sshPassphrase.isEmpty ? nil : sshPassphrase,
                redisSentinelPassword: redisSentinelPassword,
                httpTunnelToken: httpTunnelToken
            )
            return .success(msg)
        } catch {
            return .failure(error)
        }
    }

    func extractSSHHostKeyPrompt(from error: Error) -> SSHHostKeyPrompt? {
        guard let dbxErr = error as? DbxError,
              case .SshHostKeyUntrusted(
                  let host,
                  let port,
                  let algorithm,
                  let fingerprint,
                  let publicKeyOpenssh,
                  let previousFingerprint
              ) = dbxErr
        else {
            return nil
        }
        return SSHHostKeyPrompt(
            host: host,
            port: port,
            algorithm: algorithm,
            fingerprint: fingerprint,
            publicKeyOpenSSH: publicKeyOpenssh,
            previousFingerprint: previousFingerprint
        )
    }

    func trustSSHHostKey(_ prompt: SSHHostKeyPrompt) throws {
        try backend.trustSSHHostKey(
            host: prompt.host,
            port: prompt.port,
            publicKeyOpenSSH: prompt.publicKeyOpenSSH,
            replaceExisting: prompt.isChanged
        )
    }

    struct SSHHostKeyAlertPayload {
        let prompt: SSHHostKeyPrompt
        let retry: (@MainActor () async -> Void)?
    }

    var currentSSHHostKeyAlertPayload: SSHHostKeyAlertPayload? {
        guard let prompt = pendingSSHHostKeyPrompt else { return nil }
        return SSHHostKeyAlertPayload(prompt: prompt, retry: pendingSSHHostKeyRetry)
    }

    func confirmPendingSSHHostKey(payload: SSHHostKeyAlertPayload? = nil) async {
        guard let prompt = payload?.prompt ?? pendingSSHHostKeyPrompt else { return }
        let retry = payload?.retry ?? pendingSSHHostKeyRetry
        pendingSSHHostKeyPrompt = nil
        pendingSSHHostKeyRetry = nil
        do {
            try trustSSHHostKey(prompt)
            await retry?()
        } catch {
            errorMessage = formatError(error)
            statusMessage = "保存 SSH 主机指纹失败"
        }
    }

    func cancelPendingSSHHostKey() {
        pendingSSHHostKeyPrompt = nil
        pendingSSHHostKeyRetry = nil
        statusMessage = "已取消 SSH 连接"
    }

    func formatError(_ error: Error) -> String {
        if let dbxErr = error as? DbxError {
            switch dbxErr {
            case .Connection(let message): return "连接错误：\(message)"
            case .Query(let message): return "查询错误：\(message)"
            case .Unsupported(let message): return "暂不支持：\(message)"
            case .NotConnected(let connectionId): return "未连接到数据库（\(connectionId)）"
            case .SshHostKeyUntrusted(let host, let port, _, let fingerprint, _, let previousFingerprint):
                if let prev = previousFingerprint {
                    return "SSH 主机指纹已变更（\(host):\(port)）。原指纹：\(prev)，新指纹：\(fingerprint)。可能存在中间人攻击。"
                }
                return "需要确认 SSH 主机指纹（\(host):\(port)）：\(fingerprint)"
            }
        }
        return error.localizedDescription
    }
}
