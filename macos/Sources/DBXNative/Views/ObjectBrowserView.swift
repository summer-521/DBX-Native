import AppKit
import SwiftUI

/// 对象列表视图（名称、类型、引擎、行数、注释、大小、创建时间）
struct ObjectBrowserView: View {
    @Bindable var appState: AppState
    @State private var sortOrder: [KeyPathComparator<DatabaseObjectItem>] = [
        KeyPathComparator(\.name, order: .forward)
    ]

    private var filteredObjects: [DatabaseObjectItem] {
        let base = appState.currentBrowserObjects
        let query = appState.objectSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matched = query.isEmpty ? base : base.filter {
            $0.name.lowercased().contains(query)
                || ($0.comment?.lowercased().contains(query) ?? false)
                || $0.kind.displayName.contains(query)
        }
        return matched.sorted(using: sortOrder)
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbarBar
            Divider()

            if filteredObjects.isEmpty {
                ContentUnavailableView(
                    appState.objectSearchText.isEmpty ? "暂无\(appState.objectBrowserFilter.title)" : "未找到匹配对象",
                    systemImage: "tray",
                    description: Text(
                        appState.objectSearchText.isEmpty
                            ? "当前作用域下暂无此类对象，点击左侧其他分类或刷新重试。"
                            : "请尝试其他搜索关键词。"
                    )
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(filteredObjects, selection: $appState.selectedObjectID, sortOrder: $sortOrder) {
                    TableColumn("名称", value: \.name) { item in
                        HStack(spacing: 7) {
                            Image(systemName: item.kind.systemImage)
                                .font(.callout)
                                .foregroundStyle(item.kind.tintColor)
                                .frame(width: 16)
                            Text(item.name)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                        }
                    }
                    .width(min: 180, ideal: 240)

                    TableColumn("类型", value: \.kind.displayName) { item in
                        Text(item.kind.displayName)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 64, ideal: 76, max: 96)

                    TableColumn("引擎", value: \.sortEngine) { item in
                        Text(item.engine ?? "")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 76, ideal: 96, max: 130)

                    TableColumn("行数", value: \.sortRows) { item in
                        Text(item.rowCount.map { "\($0)" } ?? "")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 64, ideal: 80, max: 110)

                    TableColumn("注释", value: \.sortComment) { item in
                        Text(item.comment ?? "")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help(item.comment ?? "")
                    }
                    .width(min: 120, ideal: 220)

                    TableColumn("大小", value: \.sortSize) { item in
                        Text(item.formattedSize)
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 72, ideal: 92, max: 120)

                    TableColumn("创建时间", value: \.sortCreatedAt) { item in
                        Text(item.createdAt ?? "")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 145, ideal: 165, max: 195)
                }
                .tableStyle(.inset(alternatesRowBackgrounds: true))
                .contextMenu(forSelectionType: DatabaseObjectItem.ID.self) { ids in
                    if let id = ids.first,
                       let item = filteredObjects.first(where: { $0.id == id }) {
                        if item.kind == .table || item.kind == .view {
                            Button("打开数据") {
                                openObject(item)
                            }
                        }
                        if item.kind == .table,
                           let conn = appState.activeProfile,
                           let db = appState.selectedDatabase {
                            Button("设计表（编辑表结构）") {
                                Task {
                                    await appState.openEditTableDesigner(
                                        connection: conn,
                                        database: db,
                                        schema: appState.selectedSchema,
                                        tableName: item.name
                                    )
                                }
                            }
                        }
                        Button("查看 DDL 定义") {
                            openObjectDDL(item)
                        }
                        Divider()
                        Button("复制名称") {
                            copyToClipboard(item.name)
                        }
                        if item.kind == .table,
                           let connID = appState.selectedProfileID,
                           let db = appState.selectedDatabase {
                            let schema = appState.selectedSchema
                            Menu("复制表") {
                                Button("仅结构") {
                                    Task { await appState.duplicateTable(connectionID: connID, database: db, schema: schema, tableName: item.name, includeData: false) }
                                }
                                Button("结构和数据") {
                                    Task { await appState.duplicateTable(connectionID: connID, database: db, schema: schema, tableName: item.name, includeData: true) }
                                }
                            }
                            Divider()
                            Button("导入向导 (CSV / Excel / JSON / TXT)…") {
                                appState.importTarget = ImportTarget(connectionID: connID, database: db, schema: schema, tableName: item.name)
                            }
                            Menu("导出向导") {
                                Button("导出为 CSV…") {
                                    Task { await appState.exportTableData(connectionID: connID, database: db, schema: schema, tableName: item.name, format: .csv) }
                                }
                                Button("导出为 Excel (.xlsx)…") {
                                    Task { await appState.exportTableData(connectionID: connID, database: db, schema: schema, tableName: item.name, format: .xlsx) }
                                }
                                Button("导出为 JSON…") {
                                    Task { await appState.exportTableData(connectionID: connID, database: db, schema: schema, tableName: item.name, format: .json) }
                                }
                                Button("导出为 SQL INSERT…") {
                                    Task { await appState.exportTableData(connectionID: connID, database: db, schema: schema, tableName: item.name, format: .sqlInsert) }
                                }
                            }
                            Menu("转储 SQL 文件") {
                                Button("结构和数据…") {
                                    Task { await appState.dumpSQLFile(connectionID: connID, database: db, schema: schema, tableName: item.name, includeData: true) }
                                }
                                Button("仅结构…") {
                                    Task { await appState.dumpSQLFile(connectionID: connID, database: db, schema: schema, tableName: item.name, includeData: false) }
                                }
                            }
                            Divider()
                            Button("清空表 (DELETE)", role: .destructive) {
                                appState.requestClearTable(connectionID: connID, database: db, schema: schema, tableName: item.name)
                            }
                            Button("截断表 (TRUNCATE)", role: .destructive) {
                                appState.requestTruncateTable(connectionID: connID, database: db, schema: schema, tableName: item.name)
                            }
                            Button("删除表 (DROP)", role: .destructive) {
                                appState.requestDropTable(connectionID: connID, database: db, schema: schema, tableName: item.name)
                            }
                        } else if let connID = appState.selectedProfileID, let db = appState.selectedDatabase {
                            Divider()
                            Button("删除\(item.kind.displayName) (DROP)", role: .destructive) {
                                appState.requestDropObject(connectionID: connID, database: db, schema: appState.selectedSchema, object: item)
                            }
                        }
                    }
                } primaryAction: { ids in
                    if let id = ids.first,
                       let item = filteredObjects.first(where: { $0.id == id }) {
                        openObject(item)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var toolbarBar: some View {
        let barFont = Font.system(size: 11.5, weight: .medium)
        return HStack(spacing: 8) {
            if let db = appState.selectedDatabase {
                let scopeText = appState.selectedSchema.map { "\(db).\($0)" } ?? db
                Text(scopeText)
                    .font(.system(size: 11.5, weight: .semibold))
                    .padding(.horizontal, 9)
                    .frame(height: 25)
                    .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
            }

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                TextField("搜索表、视图、序列、函数、触发器或存储过程…", text: $appState.objectSearchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                if !appState.objectSearchText.isEmpty {
                    Button {
                        appState.objectSearchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: 420, minHeight: 25, maxHeight: 25)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))

            Spacer()

            if let conn = appState.activeProfile, let db = appState.selectedDatabase {
                Button {
                    appState.openNewTableDesigner(connection: conn, database: db, schema: appState.selectedSchema)
                } label: {
                    Label("新建表", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .font(barFont)
            }

            Text("\(appState.objectBrowserFilter.title) \(filteredObjects.count)")
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(.secondary)

            Button {
                if let connID = appState.selectedProfileID, let db = appState.selectedDatabase {
                    Task {
                        await appState.loadDatabaseObjects(
                            connectionID: connID,
                            database: db,
                            schema: appState.selectedSchema,
                            forceRefresh: true
                        )
                    }
                }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .font(barFont)
            .help("刷新对象列表")

            Button {
                if let id = appState.selectedObjectID,
                   let item = filteredObjects.first(where: { $0.id == id }) {
                    copyToClipboard(item.name)
                }
            } label: {
                Label("复制名称", systemImage: "doc.on.doc")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .font(barFont)
            .disabled(appState.selectedObjectID == nil)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private func openObject(_ item: DatabaseObjectItem) {
        guard let connID = appState.selectedProfileID, let db = appState.selectedDatabase else { return }
        if item.kind == .table || item.kind == .view {
            Task {
                await appState.selectTable(
                    connectionID: connID,
                    database: db,
                    schema: appState.selectedSchema,
                    tableName: item.name
                )
            }
        } else {
            openObjectDDL(item)
        }
    }

    private func openObjectDDL(_ item: DatabaseObjectItem) {
        guard let connID = appState.selectedProfileID, let db = appState.selectedDatabase else { return }
        Task {
            await appState.openObjectDDL(
                connectionID: connID,
                database: db,
                schema: appState.selectedSchema,
                object: item
            )
        }
    }

    private func copyToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        appState.statusMessage = "已复制「\(text)」"
    }
}
