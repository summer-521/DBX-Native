import Foundation
import SwiftUI

enum DatabaseEngine: String, CaseIterable, Identifiable, Codable, Sendable {
    case mysql
    case mariadb
    case postgresql
    case redis

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .mysql: "MySQL"
        case .mariadb: "MariaDB"
        case .postgresql: "PostgreSQL"
        case .redis: "Redis"
        }
    }

    var defaultPort: UInt16 {
        switch self {
        case .mysql, .mariadb: 3306
        case .postgresql: 5432
        case .redis: 6379
        }
    }

    var systemImage: String {
        switch self {
        case .mysql, .mariadb: "cylinder.split.1x2"
        case .postgresql: "cylinder.split.1x2.fill"
        case .redis: "bolt.horizontal.circle"
        }
    }

    var accentColor: Color {
        switch self {
        case .mysql: .blue
        case .mariadb: .teal
        case .postgresql: .indigo
        case .redis: .red
        }
    }

    var isSQL: Bool {
        self != .redis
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

    static let sampleProfiles: [ConnectionProfile] = [
        ConnectionProfile(
            name: "本地 MySQL",
            engine: .mysql,
            host: "127.0.0.1",
            port: 3306,
            username: "root",
            database: "app_prod"
        ),
        ConnectionProfile(
            name: "本地 MariaDB",
            engine: .mariadb,
            host: "127.0.0.1",
            port: 3307,
            username: "admin",
            database: "metrics"
        ),
        ConnectionProfile(
            name: "本地 PostgreSQL",
            engine: .postgresql,
            host: "127.0.0.1",
            port: 5432,
            username: "postgres",
            database: "postgres"
        ),
        ConnectionProfile(
            name: "本地 Redis",
            engine: .redis,
            host: "127.0.0.1",
            port: 6379,
            username: "",
            database: "0"
        ),
    ]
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

enum DatabaseObjectKind: String, CaseIterable, Identifiable, Hashable, Sendable {
    case table = "TABLE"
    case view = "VIEW"
    case procedure = "PROCEDURE"
    case function = "FUNCTION"
    case trigger = "TRIGGER"
    case event = "EVENT"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .table: "表"
        case .view: "视图"
        case .procedure: "存储过程"
        case .function: "函数"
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
}

struct NamedQueryResult: Identifiable, Sendable {
    let id: UUID = UUID()
    let title: String
    let sql: String
    var result: QueryResultSet
}

struct CellCoordinate: Hashable, Sendable {
    let row: Int
    let col: Int
}

struct SQLWorkspaceTab: Identifiable {
    let id: UUID = UUID()
    var title: String
    var connectionID: String
    var database: String?
    var schema: String?
    var tableName: String?
    var sqlText: String
    var result: QueryResultSet?
    var resultSets: [NamedQueryResult] = []
    var activeResultIndex: Int = 0
    var columns: [ColumnMetadata] = []
    var selectedRowIndex: Int?
    var pendingEdits: [CellCoordinate: String?] = [:]
    var errorMessage: String?
    var statusMessage: String = "就绪"
    var viewMode: TableTabMode = .data
    var pageIndex: Int = 0
    var pageSize: Int = 1000
    var filterWhere: String = ""
    var sortColumn: String? = nil
    var sortAscending: Bool = true
    var totalRowCount: Int64? = nil
    var indexes: [IndexMetadata] = []
    var tableDDL: String = ""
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
    var id: String { key }
    let key: String
    let keyType: String
    var ttl: Int64
    var valuePreview: String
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
    let redisType: String
    let ttl: Int64
    let valueText: String
    let entries: [RedisEntryItem]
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
