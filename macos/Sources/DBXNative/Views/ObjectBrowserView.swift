import AppKit
import SwiftUI

/// 对象列表视图（名称、类型、引擎、行数、注释、大小、创建时间）
struct ObjectBrowserView: View {
    @Bindable var appState: AppState
    @State private var sortOrder: [KeyPathComparator<DatabaseObjectItem>] = [
        KeyPathComparator(\.name, order: .forward)
    ]
    @State private var selectedObjectIDs: Set<DatabaseObjectItem.ID> = []
    @State private var appliedSearchText: String = ""
    @State private var searchDebounceTask: Task<Void, Never>?
    @State private var cachedFilteredObjects: [DatabaseObjectItem] = []

    private var tableReloadID: String {
        "\(appState.selectedProfileID ?? "")::\(appState.selectedDatabase ?? "")::\(appState.selectedSchema ?? "")::\(appState.objectBrowserFilter.title)::\(appliedSearchText)"
    }

    private var filteredObjects: [DatabaseObjectItem] {
        cachedFilteredObjects
    }

    private func recomputeFilteredObjects() {
        let base = appState.currentBrowserObjects
        let query = appliedSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matched = query.isEmpty ? base : base.filter {
            $0.name.lowercased().contains(query)
                || ($0.comment?.lowercased().contains(query) ?? false)
                || $0.kind.displayName.contains(query)
        }
        cachedFilteredObjects = matched.sorted(using: sortOrder)
    }

    private var selectedItems: [DatabaseObjectItem] {
        guard !selectedObjectIDs.isEmpty else { return [] }
        return cachedFilteredObjects.filter { selectedObjectIDs.contains($0.id) }
    }

    private var selectedTables: [DatabaseObjectItem] {
        selectedItems.filter { $0.kind == .table }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbarBar
            Divider()

            if let errorMessage = appState.errorMessage, !errorMessage.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                    Spacer()
                    Button("复制") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(errorMessage, forType: .string)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    Button {
                        appState.errorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("关闭错误提示")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.08))
                Divider()
            }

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
                Table(filteredObjects, selection: $selectedObjectIDs, sortOrder: $sortOrder) {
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
                    let targetItems = filteredObjects.filter { ids.contains($0.id) }
                    let targetTables = targetItems.filter { $0.kind == .table }

                    if targetItems.count > 1 {
                        if !targetTables.isEmpty,
                           let connID = appState.selectedProfileID,
                           let db = appState.selectedDatabase {
                            Button("生成 ER 关系图（已选 \(targetTables.count) 张表）") {
                                appState.erDiagramTarget = ERDiagramTarget(
                                    connectionID: connID,
                                    database: db,
                                    schema: appState.selectedSchema,
                                    selectedTables: targetTables.map(\.name)
                                )
                            }
                            Divider()
                        }

                        Button("复制名称（\(targetItems.count) 项）") {
                            copyToClipboard(targetItems.map(\.name).joined(separator: "\n"))
                        }

                        if let connID = appState.selectedProfileID,
                           let db = appState.selectedDatabase {
                            let schema = appState.selectedSchema
                            Divider()
                            if targetItems.allSatisfy({ $0.kind == .table }) {
                                Button("清空表 (DELETE)（\(targetTables.count) 张）", role: .destructive) {
                                    appState.requestBatchClearTables(
                                        connectionID: connID,
                                        database: db,
                                        schema: schema,
                                        tableNames: targetTables.map(\.name)
                                    )
                                }
                                Button("截断表 (TRUNCATE)（\(targetTables.count) 张）", role: .destructive) {
                                    appState.requestBatchTruncateTables(
                                        connectionID: connID,
                                        database: db,
                                        schema: schema,
                                        tableNames: targetTables.map(\.name)
                                    )
                                }
                                Button("删除表 (DROP)（\(targetTables.count) 张）", role: .destructive) {
                                    appState.requestBatchDropTables(
                                        connectionID: connID,
                                        database: db,
                                        schema: schema,
                                        tableNames: targetTables.map(\.name)
                                    )
                                }
                            } else {
                                Button("删除选中对象 (DROP)（\(targetItems.count) 项）", role: .destructive) {
                                    appState.requestBatchDropObjects(
                                        connectionID: connID,
                                        database: db,
                                        schema: schema,
                                        objects: targetItems
                                    )
                                }
                            }
                        }
                    } else if let item = targetItems.first {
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
                            Button("生成 ER 关系图") {
                                appState.erDiagramTarget = ERDiagramTarget(
                                    connectionID: conn.id,
                                    database: db,
                                    schema: appState.selectedSchema,
                                    selectedTables: [item.name]
                                )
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
                            let isReadOnly = appState.isReadOnlyConnection(connID)
                            Menu("复制表") {
                                Button("仅结构") {
                                    Task { await appState.duplicateTable(connectionID: connID, database: db, schema: schema, tableName: item.name, includeData: false) }
                                }
                                Button("结构和数据") {
                                    Task { await appState.duplicateTable(connectionID: connID, database: db, schema: schema, tableName: item.name, includeData: true) }
                                }
                            }
                            .disabled(isReadOnly)
                            Divider()
                            Button("生成 Mock 测试数据…") {
                                appState.mockDataTarget = MockDataTarget(connectionID: connID, database: db, schema: schema, tableName: item.name)
                            }
                            .disabled(isReadOnly)
                            Button("导入向导 (CSV / Excel / JSON / TXT)…") {
                                guard !appState.blockIfSQLReadOnly(connID, action: "导入数据") else { return }
                                appState.importTarget = ImportTarget(connectionID: connID, database: db, schema: schema, tableName: item.name)
                            }
                            .disabled(isReadOnly)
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
                            Menu("表维护") {
                                let engine = appState.engine(for: connID)
                                Button("分析统计信息 (ANALYZE)") {
                                    Task { await appState.runTableMaintenance(connectionID: connID, database: db, schema: schema, tableName: item.name, action: "ANALYZE") }
                                }
                                if engine == .postgresql {
                                    Button("回收空间并分析 (VACUUM ANALYZE)") {
                                        Task { await appState.runTableMaintenance(connectionID: connID, database: db, schema: schema, tableName: item.name, action: "VACUUM") }
                                    }
                                } else if engine == .sqlite {
                                    Button("整理数据库文件 (VACUUM)") {
                                        Task { await appState.runTableMaintenance(connectionID: connID, database: db, schema: schema, tableName: item.name, action: "VACUUM") }
                                    }
                                    Button("完整性检查 (PRAGMA integrity_check)") {
                                        Task { await appState.runTableMaintenance(connectionID: connID, database: db, schema: schema, tableName: item.name, action: "INTEGRITY") }
                                    }
                                } else {
                                    Button("优化表空间 (OPTIMIZE TABLE)") {
                                        Task { await appState.runTableMaintenance(connectionID: connID, database: db, schema: schema, tableName: item.name, action: "OPTIMIZE") }
                                    }
                                }
                            }
                            .disabled(isReadOnly)
                            Divider()
                            Button("清空表 (DELETE)", role: .destructive) {
                                appState.requestClearTable(connectionID: connID, database: db, schema: schema, tableName: item.name)
                            }
                            .disabled(isReadOnly)
                            Button("截断表 (TRUNCATE)", role: .destructive) {
                                appState.requestTruncateTable(connectionID: connID, database: db, schema: schema, tableName: item.name)
                            }
                            .disabled(isReadOnly)
                            Button("删除表 (DROP)", role: .destructive) {
                                appState.requestDropTable(connectionID: connID, database: db, schema: schema, tableName: item.name)
                            }
                            .disabled(isReadOnly)
                        } else if let connID = appState.selectedProfileID, let db = appState.selectedDatabase {
                            let isReadOnly = appState.isReadOnlyConnection(connID)
                            if item.kind == .view, item.engine?.uppercased().contains("MATERIALIZED") == true {
                                Divider()
                                Button("刷新物化视图 (REFRESH)") {
                                    Task { await appState.refreshMaterializedView(connectionID: connID, database: db, schema: appState.selectedSchema, viewName: item.name, concurrently: false) }
                                }
                                .disabled(isReadOnly)
                                Button("并发刷新物化视图 (CONCURRENTLY)") {
                                    Task { await appState.refreshMaterializedView(connectionID: connID, database: db, schema: appState.selectedSchema, viewName: item.name, concurrently: true) }
                                }
                                .disabled(isReadOnly)
                            } else if item.kind == .sequence {
                                Divider()
                                Button("重置序列值为 1 (setval)") {
                                    Task { await appState.resetSequenceValue(connectionID: connID, database: db, schema: appState.selectedSchema, sequenceName: item.name, newValue: 1) }
                                }
                                .disabled(isReadOnly)
                            }
                            Divider()
                            Button("删除\(item.kind.displayName) (DROP)", role: .destructive) {
                                appState.requestDropObject(connectionID: connID, database: db, schema: appState.selectedSchema, object: item)
                            }
                            .disabled(isReadOnly)
                        }
                    }
                } primaryAction: { ids in
                    if let id = ids.first,
                       let item = filteredObjects.first(where: { $0.id == id }) {
                        openObject(item)
                    }
                }
                .id(tableReloadID)
                .transaction { $0.animation = nil }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            appliedSearchText = appState.objectSearchText
            recomputeFilteredObjects()
        }
        .onDisappear {
            searchDebounceTask?.cancel()
            searchDebounceTask = nil
        }
        .onChange(of: appState.objectSearchText) { _, newValue in
            searchDebounceTask?.cancel()
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                appliedSearchText = ""
                recomputeFilteredObjects()
                return
            }
            searchDebounceTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                appliedSearchText = newValue
                recomputeFilteredObjects()
            }
        }
        .onChange(of: appState.currentBrowserObjects) { _, _ in
            recomputeFilteredObjects()
        }
        .onChange(of: sortOrder) { _, _ in
            recomputeFilteredObjects()
        }
        .onChange(of: selectedObjectIDs) { _, newIDs in
            appState.selectedObjectID = newIDs.count == 1 ? newIDs.first : nil
        }
        .onChange(of: appState.selectedDatabase) { _, _ in
            selectedObjectIDs.removeAll()
            recomputeFilteredObjects()
        }
        .onChange(of: appState.selectedSchema) { _, _ in
            selectedObjectIDs.removeAll()
            recomputeFilteredObjects()
        }
        .onChange(of: appState.objectBrowserFilter) { _, _ in
            selectedObjectIDs.removeAll()
            recomputeFilteredObjects()
        }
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

                if !selectedTables.isEmpty {
                    Button {
                        appState.erDiagramTarget = ERDiagramTarget(
                            connectionID: conn.id,
                            database: db,
                            schema: appState.selectedSchema,
                            selectedTables: selectedTables.map(\.name)
                        )
                    } label: {
                        Label("ER 图 (\(selectedTables.count))", systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .font(barFont)
                    .help("仅基于选中的 \(selectedTables.count) 张表生成 ER 关系图")
                }
            }

            if selectedItems.count > 1 {
                Text("已选 \(selectedItems.count) / \(filteredObjects.count)")
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(Color.accentColor)
            } else {
                Text("\(appState.objectBrowserFilter.title) \(filteredObjects.count)")
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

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
                if !selectedItems.isEmpty {
                    copyToClipboard(selectedItems.map(\.name).joined(separator: "\n"))
                }
            } label: {
                Label(selectedItems.count > 1 ? "复制名称 (\(selectedItems.count))" : "复制名称", systemImage: "doc.on.doc")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .font(barFont)
            .disabled(selectedItems.isEmpty)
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
