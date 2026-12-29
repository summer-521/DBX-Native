import Foundation
import Observation
import SwiftUI

enum DatabaseEngine: String, CaseIterable, Identifiable, Codable, Sendable {
    case mysql
    case mariadb
    case postgresql
    case sqlite
    case redis

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .mysql: "MySQL"
        case .mariadb: "MariaDB"
        case .postgresql: "PostgreSQL"
        case .sqlite: "SQLite"
        case .redis: "Redis"
        }
    }

    var defaultPort: UInt16 {
        switch self {
        case .mysql, .mariadb: 3306
        case .postgresql: 5432
        case .sqlite: 0
        case .redis: 6379
        }
    }

    var systemImage: String {
        switch self {
        case .mysql, .mariadb: "cylinder.split.1x2"
        case .postgresql: "cylinder.split.1x2.fill"
        case .sqlite: "internaldrive"
        case .redis: "bolt.horizontal.circle"
        }
    }

    var accentColor: Color {
        switch self {
        case .mysql: .blue
        case .mariadb: .teal
        case .postgresql: .indigo
        case .sqlite: .orange
        case .redis: .red
        }
    }

    var isSQL: Bool {
        self != .redis
    }

    var isLocalFile: Bool {
        self == .sqlite
    }

    var usesDoubleQuoteIdentifiers: Bool {
        self == .postgresql || self == .sqlite
    }

    static func isSystemDatabase(_ name: String, engine: DatabaseEngine) -> Bool {
        let lower = name.lowercased()
        switch engine {
        case .mysql, .mariadb:
            return lower == "information_schema"
                || lower == "mysql"
                || lower == "performance_schema"
                || lower == "sys"
        case .postgresql:
            return lower == "template0" || lower == "template1"
        case .sqlite, .redis:
            return false
        }
    }
}

struct SSHTunnelProfile: Hashable, Codable, Sendable {
    var enabled: Bool = false
    var host: String = ""
    var port: UInt16 = 22
    var username: String = "root"
    var privateKeyPath: String = ""
}

struct ConnectionGroup: Identifiable, Hashable, Codable, Sendable {
    var id: String = UUID().uuidString
    var name: String
}

enum ConnectionEnvironment: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case none
    case dev
    case staging
    case prod

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .none: "无"
        case .dev: "开发"
        case .staging: "测试"
        case .prod: "生产"
        }
    }

    var shortLabel: String {
        switch self {
        case .none: ""
        case .dev: "DEV"
        case .staging: "TEST"
        case .prod: "PROD"
        }
    }

    var tintColor: Color {
        switch self {
        case .none: .clear
        case .dev: .blue
        case .staging: .orange
        case .prod: .red
        }
    }
}

enum RedisConnectionMode: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case standalone
    case cluster
    case sentinel

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .standalone: "单机 (Standalone)"
        case .cluster: "集群 (Cluster)"
        case .sentinel: "哨兵 (Sentinel)"
        }
    }
}

struct RedisPubSubMessage: Identifiable, Hashable, Sendable {
    let id: UUID = UUID()
    let channel: String
    let pattern: String?
    let payload: String
    let timestampMs: UInt64
}

struct ConnectionProfile: Identifiable, Hashable, Codable, Sendable {
    var id: String = UUID().uuidString
    var name: String
    var engine: DatabaseEngine
    var host: String
    var port: UInt16
    var username: String
    var database: String
    var useTLS: Bool = false
    var sshTunnel: SSHTunnelProfile? = nil
    var groupID: String? = nil
    var environment: ConnectionEnvironment = .none
    var isReadOnly: Bool = false
    var redisMode: RedisConnectionMode = .standalone
    var redisNodes: String = ""
    var redisSentinelMaster: String = ""
    var tlsMode: String = "require"
    var tlsInsecure: Bool = false
    /// 侧边栏白名单过滤；为 `nil` 时表示显示全部（受 `showSystemDatabases` 约束）
    var visibleDatabases: [String]? = nil
    /// 侧边栏是否显示系统库（如 information_schema / performance_schema / template0 等）
    var showSystemDatabases: Bool = false

    var displayAddress: String {
        if engine.isLocalFile {
            let trimmed = database.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return "未指定文件" }
            if trimmed.caseInsensitiveCompare(":memory:") == .orderedSame { return ":memory:" }
            return URL(fileURLWithPath: trimmed).lastPathComponent
        }
        return "\(host):\(port)"
    }

    enum CodingKeys: String, CodingKey {
        case id, name, engine, host, port, username, database, useTLS, sshTunnel, groupID, environment, isReadOnly
        case redisMode, redisNodes, redisSentinelMaster
        case tlsMode, tlsInsecure
        case visibleDatabases, showSystemDatabases
    }

    init(
        id: String = UUID().uuidString,
        name: String,
        engine: DatabaseEngine,
        host: String,
        port: UInt16,
        username: String,
        database: String,
        useTLS: Bool = false,
        sshTunnel: SSHTunnelProfile? = nil,
        groupID: String? = nil,
        environment: ConnectionEnvironment = .none,
        isReadOnly: Bool = false,
        redisMode: RedisConnectionMode = .standalone,
        redisNodes: String = "",
        redisSentinelMaster: String = "",
        tlsMode: String = "require",
        tlsInsecure: Bool = false,
        visibleDatabases: [String]? = nil,
        showSystemDatabases: Bool = false
    ) {
        self.id = id
        self.name = name
        self.engine = engine
        self.host = host
        self.port = port
        self.username = username
        self.database = database
        self.useTLS = useTLS
        self.sshTunnel = sshTunnel
        self.groupID = groupID
        self.environment = environment
        self.isReadOnly = isReadOnly
        self.redisMode = redisMode
        self.redisNodes = redisNodes
        self.redisSentinelMaster = redisSentinelMaster
        self.tlsMode = tlsMode
        self.tlsInsecure = tlsInsecure
        self.visibleDatabases = visibleDatabases
        self.showSystemDatabases = showSystemDatabases
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try c.decode(String.self, forKey: .name)
        engine = try c.decode(DatabaseEngine.self, forKey: .engine)
        host = try c.decode(String.self, forKey: .host)
        port = try c.decode(UInt16.self, forKey: .port)
        username = try c.decode(String.self, forKey: .username)
        database = try c.decode(String.self, forKey: .database)
        useTLS = try c.decodeIfPresent(Bool.self, forKey: .useTLS) ?? false
        sshTunnel = try c.decodeIfPresent(SSHTunnelProfile.self, forKey: .sshTunnel)
        groupID = try c.decodeIfPresent(String.self, forKey: .groupID)
        environment = try c.decodeIfPresent(ConnectionEnvironment.self, forKey: .environment) ?? .none
        isReadOnly = try c.decodeIfPresent(Bool.self, forKey: .isReadOnly) ?? false
        redisMode = try c.decodeIfPresent(RedisConnectionMode.self, forKey: .redisMode) ?? .standalone
        redisNodes = try c.decodeIfPresent(String.self, forKey: .redisNodes) ?? ""
        redisSentinelMaster = try c.decodeIfPresent(String.self, forKey: .redisSentinelMaster) ?? ""
        tlsMode = try c.decodeIfPresent(String.self, forKey: .tlsMode) ?? "require"
        tlsInsecure = try c.decodeIfPresent(Bool.self, forKey: .tlsInsecure) ?? false
        visibleDatabases = try c.decodeIfPresent([String].self, forKey: .visibleDatabases)
        showSystemDatabases = try c.decodeIfPresent(Bool.self, forKey: .showSystemDatabases) ?? false
    }
}

struct DatabaseNode: Identifiable, Hashable, Sendable {
    var id: String { name }
    let name: String
    let sizeBytes: Int64?
    let comment: String?
}

struct TableNode: Identifiable, Hashable, Sendable {
    var id: String { name }
    let name: String
    let tableType: String
    let comment: String?
}

enum DatabaseObjectKind: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case table = "TABLE"
    case view = "VIEW"
    case procedure = "PROCEDURE"
    case function = "FUNCTION"
    case sequence = "SEQUENCE"
    case trigger = "TRIGGER"
    case event = "EVENT"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .table: "表"
        case .view: "视图"
        case .procedure: "存储过程"
        case .function: "函数"
        case .sequence: "序列"
        case .trigger: "触发器"
        case .event: "事件"
        }
    }

    var systemImage: String {
        switch self {
        case .table: "tablecells"
        case .view: "eye"
        case .procedure: "scroll"
        case .function: "curlybraces"
        case .sequence: "list.number"
        case .trigger: "bolt"
        case .event: "clock"
        }
    }

    var tintColor: Color {
        switch self {
        case .table: .green
        case .view: .purple
        case .procedure: .blue
        case .function: .orange
        case .sequence: .teal
        case .trigger: .yellow
        case .event: .orange
        }
    }
}

enum ObjectBrowserFilter: Hashable, Sendable {
    case all
    case kind(DatabaseObjectKind)

    var title: String {
        switch self {
        case .all: "全部对象"
        case .kind(let kind): kind.displayName
        }
    }
}

struct DatabaseObjectItem: Identifiable, Hashable, Sendable {
    var id: String { "\(kind.rawValue)::\(name)" }
    let name: String
    let kind: DatabaseObjectKind
    let engine: String?
    let rowCount: Int64?
    let comment: String?
    let sizeBytes: Int64?
    let createdAt: String?
    let updatedAt: String?
    let collation: String?

    var formattedSize: String {
        guard let bytes = sizeBytes, bytes >= 0 else { return "" }
        if bytes < 1024 {
            return "\(bytes) B"
        } else if bytes < 1024 * 1024 {
            let kb = Double(bytes) / 1024.0
            return kb >= 100 ? String(format: "%.0f KB", kb) : String(format: "%.1f KB", kb)
        } else if bytes < 1024 * 1024 * 1024 {
            return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
        } else {
            return String(format: "%.2f GB", Double(bytes) / (1024.0 * 1024.0 * 1024.0))
        }
    }

    var sortSize: Int64 { sizeBytes ?? -1 }
    var sortRows: Int64 { rowCount ?? -1 }
    var sortEngine: String { engine ?? "" }
    var sortComment: String { comment ?? "" }
    var sortCreatedAt: String { createdAt ?? "" }
}

struct ColumnMetadata: Identifiable, Hashable, Sendable {
    var id: String { name }
    let name: String
    let dataType: String
    let isNullable: Bool
    let isPrimaryKey: Bool
    let columnDefault: String?
    let comment: String?
    let extra: String?

    var isAutoIncrement: Bool {
        if let extra {
            let lower = extra.lowercased()
            if lower.contains("auto_increment") || lower.contains("identity") {
                return true
            }
        }
        if let def = columnDefault {
            let lower = def.lowercased()
            if lower.contains("nextval") || lower.contains("identity") {
                return true
            }
        }
        return false
    }

    var isStringOrUUIDType: Bool {
        let lower = dataType.lowercased()
        return lower.contains("char") || lower.contains("text") || lower.contains("uuid") || lower.contains("string")
    }

    var isDateTimeType: Bool {
        let lower = dataType.lowercased()
        return lower.contains("timestamp") || lower.contains("datetime") || lower.contains("date")
    }

    var isDateOnlyType: Bool {
        dataType.lowercased() == "date"
    }

    var preferredUUIDCompact: Bool {
        guard let open = dataType.firstIndex(of: "("),
              let close = dataType[dataType.index(after: open)...].firstIndex(of: ")"),
              let length = Int(dataType[dataType.index(after: open)..<close].trimmingCharacters(in: .whitespaces))
        else { return false }
        return length < 36
    }
}

struct IndexMetadata: Identifiable, Hashable, Sendable {
    var id: String { name }
    let name: String
    let columns: [String]
    let isUnique: Bool
    let isPrimary: Bool
    let indexType: String?
}

struct ForeignKeyMetadata: Identifiable, Hashable, Sendable {
    var id: String { name }
    let name: String
    let columns: [String]
    let referencedSchema: String?
    let referencedTable: String
    let referencedColumns: [String]
    let onDelete: String
    let onUpdate: String

    init(
        name: String,
        columns: [String],
        referencedSchema: String? = nil,
        referencedTable: String,
        referencedColumns: [String],
        onDelete: String,
        onUpdate: String
    ) {
        self.name = name
        self.columns = columns
        self.referencedSchema = referencedSchema
        self.referencedTable = referencedTable
        self.referencedColumns = referencedColumns
        self.onDelete = onDelete
        self.onUpdate = onUpdate
    }
}

enum TableTabMode: String, CaseIterable, Identifiable, Hashable, Sendable {
    case data = "数据"
    case structure = "结构"
    case ddl = "DDL"

    var id: String { rawValue }
}

struct QueryResultSet: Sendable {
    let id: UUID = UUID()
    let columns: [String]
    let columnTypes: [String]
    var rows: [[String?]]
    let affectedRows: UInt64
    let executionTimeMs: UInt64
    let truncated: Bool

    init(
        columns: [String],
        columnTypes: [String],
        rows: [[String?]],
        affectedRows: UInt64,
        executionTimeMs: UInt64,
        truncated: Bool = false
    ) {
        self.columns = columns
        self.columnTypes = columnTypes
        self.rows = rows
        self.affectedRows = affectedRows
        self.executionTimeMs = executionTimeMs
        self.truncated = truncated
    }
}

struct NamedQueryResult: Identifiable, Sendable {
    let id: UUID = UUID()
    let title: String
    let sql: String
    var result: QueryResultSet
}

struct PinnedQueryResult: Identifiable, Sendable {
    let id: UUID = UUID()
    var title: String
    let sql: String
    let pinnedAt: Date
    let result: QueryResultSet
}

struct QueryLogEntry: Identifiable, Sendable {
    let id: UUID = UUID()
    let timestamp: Date
    let sql: String
    let succeeded: Bool
    let durationMs: UInt64
    let affectedRows: UInt64
    let rowCount: Int
    let message: String
}

struct SavedSessionTab: Codable, Sendable {
    let title: String
    let connectionID: String
    let database: String?
    let schema: String?
    let sqlText: String
    var isPinned: Bool? = nil
}

struct PinnedTableEntry: Identifiable, Codable, Hashable, Sendable {
    var connectionID: String
    var database: String
    var schema: String?
    var tableName: String
    var kind: DatabaseObjectKind = .table

    var id: String {
        "\(connectionID)::\(database)::\(schema ?? "")::\(tableName)"
    }
}

struct CellCoordinate: Hashable, Sendable {
    let row: Int
    let col: Int
}

enum TableFilterLogic: String, CaseIterable, Identifiable, Sendable {
    case and = "AND"
    case or = "OR"

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .and: "满足全部 (AND)"
        case .or: "满足任一 (OR)"
        }
    }
}

enum TableFilterOperator: String, CaseIterable, Identifiable, Sendable {
    case equals = "="
    case notEquals = "!="
    case greaterThan = ">"
    case greaterOrEqual = ">="
    case lessThan = "<"
    case lessOrEqual = "<="
    case contains = "LIKE %…%"
    case like = "LIKE"
    case notLike = "NOT LIKE"
    case inList = "IN"
    case notInList = "NOT IN"
    case between = "BETWEEN"
    case isNull = "IS NULL"
    case isNotNull = "IS NOT NULL"

    var id: String { rawValue }

    var needsValue: Bool {
        self != .isNull && self != .isNotNull
    }

    var needsSecondValue: Bool {
        self == .between
    }
}

struct TableFilterRule: Identifiable, Hashable, Sendable {
    let id: UUID = UUID()
    var isEnabled: Bool = true
    var column: String
    var op: TableFilterOperator = .equals
    var value: String = ""
    var secondValue: String = ""
}

@Observable
@MainActor
final class SQLWorkspaceTab: Identifiable {
    let id: UUID = UUID()
    var title: String
    var connectionID: String
    var database: String?
    var schema: String?
    var tableName: String?
    var inferredTableName: String? = nil
    var inferredDatabase: String? = nil
    var inferredSchema: String? = nil
    var lastResultSQL: String? = nil
    var hasSQLContent: Bool

    var effectiveEditableTableName: String? { tableName ?? inferredTableName }
    var effectiveEditableDatabase: String? { database ?? inferredDatabase }
    var effectiveEditableSchema: String? { schema ?? inferredSchema }
    var sqlText: String {
        didSet {
            let nonEmpty = sqlText.contains(where: { !$0.isWhitespace && !$0.isNewline })
            if hasSQLContent != nonEmpty {
                hasSQLContent = nonEmpty
            }
        }
    }
    var result: QueryResultSet?
    var resultSets: [NamedQueryResult] = []
    var activeResultIndex: Int = 0
    var pinnedResults: [PinnedQueryResult] = []
    var activePinnedResultID: UUID? = nil
    var executionLogs: [QueryLogEntry] = []
    var showingMessages: Bool = false
    var manualTransactionMode: Bool = false
    var hasOpenTransaction: Bool = false
    var columns: [ColumnMetadata] = []
    var selectedRowIndex: Int?
    var pendingEdits: [CellCoordinate: String?] = [:]
    var pendingInserts: [[String?]] = []
    var errorMessage: String?
    var statusMessage: String = "就绪"
    var viewMode: TableTabMode = .data
    var pageIndex: Int = 0
    var pageSize: Int = 1000
    var filterWhere: String = ""
    var showVisualFilterBar: Bool = false
    var filterLogic: TableFilterLogic = .and
    var filterRules: [TableFilterRule] = []
    var hiddenColumns: Set<String> = []
    var pinnedColumns: [String] = []
    var sortColumn: String? = nil
    var sortAscending: Bool = true
    var totalRowCount: Int64? = nil
    var indexes: [IndexMetadata] = []
    var foreignKeys: [ForeignKeyMetadata] = []
    var tableDDL: String = ""
    var isPinned: Bool = false

    init(
        title: String,
        connectionID: String,
        database: String? = nil,
        schema: String? = nil,
        tableName: String? = nil,
        sqlText: String = "",
        result: QueryResultSet? = nil,
        resultSets: [NamedQueryResult] = [],
        activeResultIndex: Int = 0,
        executionLogs: [QueryLogEntry] = [],
        showingMessages: Bool = false,
        manualTransactionMode: Bool = false,
        hasOpenTransaction: Bool = false,
        columns: [ColumnMetadata] = [],
        selectedRowIndex: Int? = nil,
        pendingEdits: [CellCoordinate: String?] = [:],
        errorMessage: String? = nil,
        statusMessage: String = "就绪",
        viewMode: TableTabMode = .data,
        pageIndex: Int = 0,
        pageSize: Int = 1000,
        filterWhere: String = "",
        sortColumn: String? = nil,
        sortAscending: Bool = true,
        totalRowCount: Int64? = nil,
        indexes: [IndexMetadata] = [],
        tableDDL: String = "",
        isPinned: Bool = false
    ) {
        self.title = title
        self.connectionID = connectionID
        self.database = database
        self.schema = schema
        self.tableName = tableName
        self.hasSQLContent = sqlText.contains(where: { !$0.isWhitespace && !$0.isNewline })
        self.sqlText = sqlText
        self.result = result
        self.resultSets = resultSets
        self.activeResultIndex = activeResultIndex
        self.executionLogs = executionLogs
        self.showingMessages = showingMessages
        self.manualTransactionMode = manualTransactionMode
        self.hasOpenTransaction = hasOpenTransaction
        self.columns = columns
        self.selectedRowIndex = selectedRowIndex
        self.pendingEdits = pendingEdits
        self.errorMessage = errorMessage
        self.statusMessage = statusMessage
        self.viewMode = viewMode
        self.pageIndex = pageIndex
        self.pageSize = pageSize
        self.filterWhere = filterWhere
        self.sortColumn = sortColumn
        self.sortAscending = sortAscending
        self.totalRowCount = totalRowCount
        self.indexes = indexes
        self.tableDDL = tableDDL
        self.isPinned = isPinned
    }
}

struct SavedQueryItem: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String
    var connectionID: String
    var database: String?
    var schema: String?
    var sql: String
    var updatedAt: Date
}

struct RedisKeyItem: Identifiable, Hashable, Sendable {
    var id: String { keyRawBase64 ?? key }
    let key: String
    let keyRawBase64: String?
    let keyType: String
    var ttl: Int64
    var valuePreview: String

    init(
        key: String,
        keyRawBase64: String? = nil,
        keyType: String,
        ttl: Int64,
        valuePreview: String
    ) {
        self.key = key
        self.keyRawBase64 = keyRawBase64
        self.keyType = keyType
        self.ttl = ttl
        self.valuePreview = valuePreview
    }
}

struct RedisScanPage: Sendable {
    let nextCursor: UInt64
    let keys: [RedisKeyItem]
}

struct RedisEntryItem: Identifiable, Hashable, Sendable {
    let id: UUID = UUID()
    var field: String?
    var value: String
    var score: Double?
    var index: Int64?
}

struct RedisValueDetail: Sendable {
    let key: String
    let keyRawBase64: String?
    let redisType: String
    let ttl: Int64
    let valueText: String
    let entries: [RedisEntryItem]
    let isBinary: Bool
    let rawBase64: String?
    let truncated: Bool
    let totalBytes: UInt64?
    let totalCount: UInt64?

    init(
        key: String,
        keyRawBase64: String? = nil,
        redisType: String,
        ttl: Int64,
        valueText: String,
        entries: [RedisEntryItem],
        isBinary: Bool = false,
        rawBase64: String? = nil,
        truncated: Bool = false,
        totalBytes: UInt64? = nil,
        totalCount: UInt64? = nil
    ) {
        self.key = key
        self.keyRawBase64 = keyRawBase64
        self.redisType = redisType
        self.ttl = ttl
        self.valueText = valueText
        self.entries = entries
        self.isBinary = isBinary
        self.rawBase64 = rawBase64
        self.truncated = truncated
        self.totalBytes = totalBytes
        self.totalCount = totalCount
    }
}

enum ExportFormat {
    case csv
    case json
    case sqlInsert
    case xlsx

    var fileExtension: String {
        switch self {
        case .csv: "csv"
        case .json: "json"
        case .sqlInsert: "sql"
        case .xlsx: "xlsx"
        }
    }
}

enum ImportMode: String, CaseIterable, Identifiable, Sendable {
    case append
    case update
    case appendOrUpdate
    case appendIgnore
    case delete
    case copy

    var id: String { rawValue }

    var title: String {
        switch self {
        case .append: "追加：添加记录到目标表"
        case .update: "更新：更新目标和源记录相符的记录"
        case .appendOrUpdate: "追加或更新：如果目标存在相同记录，更新它。否则，添加它"
        case .appendIgnore: "不更新追加：如果目标中存在记录，则跳过；否则，添加它"
        case .delete: "删除：删除目标中和源记录相符的记录"
        case .copy: "复制：删除目标所有记录，并从源重新导入"
        }
    }

    var requiresPrimaryKey: Bool {
        switch self {
        case .update, .appendOrUpdate, .delete: true
        case .append, .appendIgnore, .copy: false
        }
    }
}

struct QueryHistoryItem: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    let sql: String
    let database: String?
    let executedAt: Date
    let durationMs: UInt64
    let rowCount: Int
    let succeeded: Bool
    let errorMessage: String?
}

enum SQLCompletionKind: String, Hashable, Sendable {
    case keyword
    case function
    case table
    case view
    case column
    case database

    var badgeText: String {
        switch self {
        case .keyword: "K"
        case .function: "F"
        case .table: "T"
        case .view: "V"
        case .column: "C"
        case .database: "D"
        }
    }

    var defaultDetail: String {
        switch self {
        case .keyword: "关键字"
        case .function: "函数"
        case .table: "表"
        case .view: "视图"
        case .column: "字段"
        case .database: "数据库"
        }
    }
}

struct SQLCompletionItem: Identifiable, Hashable, Sendable {
    var id: String { "\(kind.rawValue)::\(text.lowercased())" }
    let text: String
    let kind: SQLCompletionKind
    let detail: String?
}

enum AppAppearanceMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

struct AppPreferences: Codable, Equatable, Sendable {
    var editorFontSize: Double = 12.0
    var defaultPageSize: Int = 1000
    var autoCompletionEnabled: Bool = true
    var appearance: AppAppearanceMode = .system
    var gridSingleClickToEdit: Bool = true
    var autoClosePairs: Bool = true
    var autoSpaceAfterCompletion: Bool = true
    var functionCompletionWithParams: Bool = true
    var autoAddTableAlias: Bool = false
    var preferredTableAlias: String = ""

    enum CodingKeys: String, CodingKey {
        case editorFontSize
        case defaultPageSize
        case autoCompletionEnabled
        case appearance
        case gridSingleClickToEdit
        case autoClosePairs
        case autoSpaceAfterCompletion
        case functionCompletionWithParams
        case autoAddTableAlias
        case preferredTableAlias
    }

    init(
        editorFontSize: Double = 12.0,
        defaultPageSize: Int = 1000,
        autoCompletionEnabled: Bool = true,
        appearance: AppAppearanceMode = .system,
        gridSingleClickToEdit: Bool = true,
        autoClosePairs: Bool = true,
        autoSpaceAfterCompletion: Bool = true,
        functionCompletionWithParams: Bool = true,
        autoAddTableAlias: Bool = false,
        preferredTableAlias: String = ""
    ) {
        self.editorFontSize = editorFontSize
        self.defaultPageSize = defaultPageSize
        self.autoCompletionEnabled = autoCompletionEnabled
        self.appearance = appearance
        self.gridSingleClickToEdit = gridSingleClickToEdit
        self.autoClosePairs = autoClosePairs
        self.autoSpaceAfterCompletion = autoSpaceAfterCompletion
        self.functionCompletionWithParams = functionCompletionWithParams
        self.autoAddTableAlias = autoAddTableAlias
        self.preferredTableAlias = preferredTableAlias
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        editorFontSize = try c.decodeIfPresent(Double.self, forKey: .editorFontSize) ?? 12.0
        defaultPageSize = try c.decodeIfPresent(Int.self, forKey: .defaultPageSize) ?? 1000
        autoCompletionEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoCompletionEnabled) ?? true
        appearance = try c.decodeIfPresent(AppAppearanceMode.self, forKey: .appearance) ?? .system
        gridSingleClickToEdit = try c.decodeIfPresent(Bool.self, forKey: .gridSingleClickToEdit) ?? true
        autoClosePairs = try c.decodeIfPresent(Bool.self, forKey: .autoClosePairs) ?? true
        autoSpaceAfterCompletion = try c.decodeIfPresent(Bool.self, forKey: .autoSpaceAfterCompletion) ?? true
        functionCompletionWithParams = try c.decodeIfPresent(Bool.self, forKey: .functionCompletionWithParams) ?? true
        autoAddTableAlias = try c.decodeIfPresent(Bool.self, forKey: .autoAddTableAlias) ?? false
        preferredTableAlias = try c.decodeIfPresent(String.self, forKey: .preferredTableAlias) ?? ""
    }
}

struct SQLSnippet: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var trigger: String
    var title: String
    var body: String

    static let defaults: [SQLSnippet] = [
        SQLSnippet(trigger: "sel", title: "基础查询 (LIMIT 100)", body: "SELECT *\nFROM table_name\nLIMIT 100;"),
        SQLSnippet(trigger: "cnt", title: "统计表行数", body: "SELECT COUNT(*) AS total\nFROM table_name;"),
        SQLSnippet(trigger: "grp", title: "分组聚合排序", body: "SELECT col, COUNT(*) AS cnt\nFROM table_name\nGROUP BY col\nORDER BY cnt DESC\nLIMIT 50;"),
        SQLSnippet(trigger: "upd", title: "按条件更新", body: "UPDATE table_name\nSET col = 'value'\nWHERE id = 1;"),
        SQLSnippet(trigger: "ins", title: "插入记录", body: "INSERT INTO table_name (col1, col2)\nVALUES ('val1', 'val2');"),
        SQLSnippet(trigger: "idx", title: "创建普通索引", body: "CREATE INDEX idx_table_col ON table_name (col);"),
    ]
}

struct ConnectionBackupPayload: Codable, Sendable {
    let exportedAt: Date
    let groups: [ConnectionGroup]
    let profiles: [ConnectionProfile]
}

struct SSHHostKeyPrompt: Identifiable, Sendable {
    let id = UUID()
    let host: String
    let port: UInt16
    let algorithm: String
    let fingerprint: String
    let publicKeyOpenSSH: String
    let previousFingerprint: String?

    var isChanged: Bool { previousFingerprint != nil }
}
