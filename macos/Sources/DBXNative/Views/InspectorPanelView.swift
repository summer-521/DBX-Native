import AppKit
import SwiftUI

private enum InspectorTab: String, CaseIterable, Identifiable {
    case rowDetail = "行详情"
    case structure = "结构"
    case ddl = "DDL"
    case history = "历史"

    var id: String { rawValue }
}

/// 右侧检查器（行详情 / 表结构 / DDL / 查询历史；独立 View 结构体隔离重绘）
struct InspectorPanelView: View {
    @Bindable var appState: AppState
    let resultDisplayBridge: ResultDisplayBridge
    @State private var inspectorTab: InspectorTab = .rowDetail
    @State private var expandedJSONKeys: Set<String> = []
    @State private var expandedHexKeys: Set<String> = []
    @State private var historySearch: String = ""
    @State private var historyStatusFilter: Int = 0 // 0=全部, 1=成功, 2=失败
    @State private var historyCurrentConnectionOnly: Bool = false
    @State private var fieldSearchText: String = ""
    @State private var isEditingInspectorRow: Bool = false

    var body: some View {
        inspectorView
    }

    // MARK: - 右侧检查器

    private var availableInspectorTabs: [InspectorTab] {
        // 表浏览模式的主区域已内置「数据 / 结构 / DDL」切换，右侧检查器自动隐藏重复项
        if appState.activeTab?.tableName != nil {
            return [.rowDetail, .history]
        }
        return InspectorTab.allCases
    }

    private var inspectorView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Picker("", selection: $inspectorTab) {
                    ForEach(availableInspectorTabs) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
            .background(.bar)

            Divider()

            switch inspectorTab {
            case .rowDetail:
                inspectorRowDetailView
            case .structure:
                inspectorStructureView
            case .ddl:
                inspectorDDLView
            case .history:
                inspectorHistoryView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: appState.activeTabID) { _, _ in
            if !availableInspectorTabs.contains(inspectorTab) {
                inspectorTab = .rowDetail
            }
        }
    }

    @ViewBuilder
    private var inspectorRowDetailView: some View {
        if let result = resultDisplayBridge.displayResult(for: appState.queryResult),
           let rowIdx = appState.selectedRowIndex,
           rowIdx >= 0, rowIdx < result.rows.count {
            let srcRow = resultDisplayBridge.sourceRowIndex(forDisplayRow: rowIdx, source: appState.queryResult)
            let canEdit = appState.canEditCurrentGrid && resultDisplayBridge.filteredCache == nil
            let visibleCols: [(Int, String)] = result.columns.enumerated().compactMap { idx, colName in
                guard colName != "__dbx_ctid" && colName != "__dbx_rowid" else { return nil }
                let kw = fieldSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !kw.isEmpty {
                    let baseVal = idx < result.rows[rowIdx].count ? (result.rows[rowIdx][idx] ?? "") : ""
                    if !colName.localizedCaseInsensitiveContains(kw) && !baseVal.localizedCaseInsensitiveContains(kw) {
                        return nil
                    }
                }
                return (idx, colName)
            }

            VStack(spacing: 0) {
                // Row Navigation + Edit Toggle + Field Search
                VStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Text("#\(srcRow + 1) / \(result.rows.count)")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.secondary)

                        Button {
                            if let tabIdx = appState.activeTabIndex, rowIdx > 0 {
                                appState.sqlTabs[tabIdx].selectedRowIndex = rowIdx - 1
                            }
                        } label: {
                            Image(systemName: "chevron.up")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(rowIdx <= 0)
                        .help("上一行")
                        .accessibilityLabel("上一行")

                        Button {
                            if let tabIdx = appState.activeTabIndex, rowIdx + 1 < result.rows.count {
                                appState.sqlTabs[tabIdx].selectedRowIndex = rowIdx + 1
                            }
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(rowIdx + 1 >= result.rows.count)
                        .help("下一行")
                        .accessibilityLabel("下一行")

                        Spacer()

                        if canEdit {
                            Toggle("编辑", isOn: $isEditingInspectorRow)
                                .toggleStyle(.button)
                                .controlSize(.small)
                                .font(.system(size: 11.5, weight: .medium))
                        }
                    }

                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        TextField("搜索字段名或值...", text: $fieldSearchText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                        if !fieldSearchText.isEmpty {
                            Button {
                                fieldSearchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清除字段搜索")
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.2)))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))

                Divider()

                List {
                    Section("第 #\(srcRow + 1) 行（显示 \(visibleCols.count) 列）") {
                        ForEach(visibleCols, id: \.0) { idx, colName in
                            let coord = CellCoordinate(row: srcRow, col: idx)
                            let isDirty = appState.pendingEdits.keys.contains(coord)
                            let baseVal = idx < result.rows[rowIdx].count ? result.rows[rowIdx][idx] : nil
                            let rawVal = isDirty ? (appState.pendingEdits[coord] ?? nil) : baseVal
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(colName)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(isDirty ? .orange : .secondary)
                                    Spacer()
                                    if canEdit && isEditingInspectorRow {
                                        Button {
                                            appState.recordCellEdit(row: srcRow, col: idx, newValue: nil)
                                        } label: {
                                            Text("NULL")
                                                .font(.system(size: 9.5, design: .monospaced))
                                                .foregroundStyle(rawVal == nil ? .orange : .secondary)
                                        }
                                        .buttonStyle(.plain)
                                        .help("设为 NULL")
                                    }
                                    Button {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(rawVal ?? "NULL", forType: .string)
                                        appState.statusMessage = "已复制字段「\(colName)」"
                                    } label: {
                                        Image(systemName: "doc.on.doc")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("复制字段值")
                                    .accessibilityLabel("复制字段 \(colName)")
                                }
                                if canEdit && isEditingInspectorRow {
                                    TextField(
                                        "NULL",
                                        text: Binding(
                                            get: { rawVal ?? "" },
                                            set: { newVal in
                                                appState.recordCellEdit(row: srcRow, col: idx, newValue: newVal)
                                            }
                                        )
                                    )
                                    .textFieldStyle(.roundedBorder)
                                    .font(.callout.monospaced())
                                } else if let val = rawVal {
                                    let colType = idx < result.columnTypes.count ? result.columnTypes[idx] : ""
                                    Text(val)
                                        .font(.callout.monospaced())
                                        .lineLimit(6)
                                        .textSelection(.enabled)

                                    if let ts = SmartValueInspector.detectUnixTimestamp(val, columnType: colType, columnName: colName) {
                                        HStack(spacing: 5) {
                                            Image(systemName: "clock")
                                                .font(.caption2)
                                                .foregroundStyle(.blue)
                                            Text("\(ts.localFormatted) (\(ts.timeZoneLabel)) · \(ts.relativeText)")
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(.blue)
                                                .textSelection(.enabled)
                                        }
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                                    } else if let jsonNodes = SmartValueInspector.parseJSONTree(val) {
                                        let expandKey = "\(srcRow)::\(idx)::\(colName)"
                                        let isExpanded = expandedJSONKeys.contains(expandKey)
                                        VStack(alignment: .leading, spacing: 4) {
                                            Button {
                                                withAnimation(.easeInOut(duration: 0.15)) {
                                                    if isExpanded {
                                                        expandedJSONKeys.remove(expandKey)
                                                    } else {
                                                        expandedJSONKeys.insert(expandKey)
                                                    }
                                                }
                                            } label: {
                                                HStack(spacing: 5) {
                                                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                                        .font(.system(size: 9, weight: .semibold))
                                                        .frame(width: 10)
                                                    Image(systemName: "curlybraces")
                                                        .font(.caption2)
                                                    Text("JSON 树形预览 (\(jsonNodes.count) 项)")
                                                        .font(.caption.weight(.medium))
                                                    Spacer(minLength: 0)
                                                }
                                                .foregroundStyle(.purple)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 3)
                                                .background(Color.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)

                                            if isExpanded {
                                                VStack(alignment: .leading, spacing: 2) {
                                                    ForEach(jsonNodes) { node in
                                                        JSONTreeRowView(node: node, depth: 0) { copiedText, label in
                                                            NSPasteboard.general.clearContents()
                                                            NSPasteboard.general.setString(copiedText, forType: .string)
                                                            appState.statusMessage = "已复制\(label)"
                                                        }
                                                    }
                                                }
                                                .padding(6)
                                                .background(Color(nsColor: .textBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 5)
                                                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
                                                )
                                            }
                                        }
                                        .padding(.top, 2)
                                    } else if let bin = SmartValueInspector.decodeBinaryPayload(val, columnType: colType) {
                                        if bin.isImage, let nsImage = NSImage(data: bin.data) {
                                            VStack(alignment: .leading, spacing: 4) {
                                                Image(nsImage: nsImage)
                                                    .resizable()
                                                    .aspectRatio(contentMode: .fit)
                                                    .frame(maxWidth: 240, maxHeight: 120, alignment: .leading)
                                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                                    .overlay(
                                                        RoundedRectangle(cornerRadius: 6)
                                                            .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.7)
                                                    )
                                                Text("\(bin.detectedFormat) · \(Int(nsImage.size.width))×\(Int(nsImage.size.height)) · \(ByteCountFormatter.string(fromByteCount: Int64(bin.data.count), countStyle: .file))")
                                                    .font(.caption2.monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                            }
                                            .padding(.top, 2)
                                        } else {
                                            let hexKey = "\(srcRow)::\(idx)::\(colName)"
                                            let isHexExpanded = expandedHexKeys.contains(hexKey)
                                            VStack(alignment: .leading, spacing: 4) {
                                                Button {
                                                    withAnimation(.easeInOut(duration: 0.15)) {
                                                        if isHexExpanded {
                                                            expandedHexKeys.remove(hexKey)
                                                        } else {
                                                            expandedHexKeys.insert(hexKey)
                                                        }
                                                    }
                                                } label: {
                                                    HStack(spacing: 5) {
                                                        Image(systemName: isHexExpanded ? "chevron.down" : "chevron.right")
                                                            .font(.system(size: 9, weight: .semibold))
                                                            .frame(width: 10)
                                                        Image(systemName: "memorychip")
                                                            .font(.caption2)
                                                        Text("Hex 预览 · \(bin.detectedFormat) (\(ByteCountFormatter.string(fromByteCount: Int64(bin.data.count), countStyle: .file)))")
                                                            .font(.caption)
                                                        Spacer(minLength: 0)
                                                    }
                                                    .foregroundStyle(.secondary)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 3)
                                                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                                                    .contentShape(Rectangle())
                                                }
                                                .buttonStyle(.plain)

                                                if isHexExpanded {
                                                    Text(SmartValueInspector.formatHexDump(bin.data, maxBytes: 512))
                                                        .font(.system(size: 10, design: .monospaced))
                                                        .textSelection(.enabled)
                                                        .padding(6)
                                                        .background(Color(nsColor: .textBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
                                                }
                                            }
                                            .padding(.top, 2)
                                        }
                                    }
                                } else {
                                    Text("NULL")
                                        .font(.callout.monospaced().italic())
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .padding(.vertical, 1)
                        }
                    }
                }
                .listStyle(.inset)
            }
        } else {
            ContentUnavailableView(
                "未选中数据行",
                systemImage: "list.bullet.rectangle",
                description: Text("点击左侧数据表中的任意一行，即可在此查看或编辑完整字段值。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var inspectorStructureView: some View {
        let visibleColumns = appState.columns.filter { $0.name != "__dbx_ctid" && $0.name != "__dbx_rowid" }
        let indexes = appState.activeTab?.indexes ?? []
        let foreignKeys = appState.activeTab?.foreignKeys ?? []
        if !visibleColumns.isEmpty && appState.activeProfile?.engine.isSQL == true {
            List {
                Section("字段（\(appState.selectedTable ?? "") · \(visibleColumns.count) 列）") {
                    ForEach(visibleColumns) { col in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 4) {
                                if col.isPrimaryKey {
                                    Image(systemName: "key.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                                Text(col.name)
                                    .font(.callout.monospaced().weight(.medium))
                                Spacer()
                                Text(col.isNullable ? "NULL" : "NOT NULL")
                                    .font(.caption2)
                                    .foregroundStyle(col.isNullable ? Color.secondary : Color.orange)
                            }
                            Text(col.dataType)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            if let comment = col.comment, !comment.isEmpty {
                                Text(comment)
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(2)
                            }
                        }
                        .padding(.vertical, 1)
                    }
                }

                if !indexes.isEmpty {
                    Section("索引（\(indexes.count)）") {
                        ForEach(indexes) { idx in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 4) {
                                    Image(systemName: idx.isPrimary ? "key.fill" : (idx.isUnique ? "sparkles" : "list.bullet"))
                                        .font(.caption2)
                                        .foregroundStyle(idx.isPrimary ? .orange : (idx.isUnique ? .blue : .secondary))
                                    Text(idx.name)
                                        .font(.caption.monospaced().weight(.medium))
                                        .lineLimit(1)
                                    Spacer()
                                    if let type = idx.indexType, !type.isEmpty {
                                        Text(type)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                Text(idx.columns.joined(separator: ", "))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 1)
                        }
                    }
                }

                if !foreignKeys.isEmpty {
                    Section("外键（\(foreignKeys.count)）") {
                        ForEach(foreignKeys) { fk in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(fk.name)
                                    .font(.caption.monospaced().weight(.medium))
                                    .lineLimit(1)
                                Text("\(fk.columns.joined(separator: ", ")) → \(fk.referencedTable)(\(fk.referencedColumns.joined(separator: ", ")))")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.blue)
                                if !fk.onDelete.isEmpty {
                                    Text("ON DELETE \(fk.onDelete)")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .padding(.vertical, 1)
                        }
                    }
                }
            }
            .listStyle(.inset)
        } else {
            ContentUnavailableView(
                "暂无表结构",
                systemImage: "tablecells",
                description: Text("打开任意数据表后，可在此快速查看字段、索引与外键。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var inspectorDDLView: some View {
        if let tab = appState.activeTab, let table = tab.tableName {
            VStack(spacing: 0) {
                HStack {
                    Text(table)
                        .font(.caption.monospaced().weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(tab.tableDDL, forType: .string)
                        appState.statusMessage = "已复制 DDL 建表语句"
                    } label: {
                        Label("复制", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(tab.tableDDL.isEmpty)
                }
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(.bar)

                Divider()

                ScrollView {
                    Text(tab.tableDDL.isEmpty ? "正在加载 DDL…" : tab.tableDDL)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .background(Color(nsColor: .textBackgroundColor))
            }
            .task(id: tab.id) {
                if tab.tableDDL.isEmpty {
                    await appState.loadCurrentTabIndexesAndDDL()
                }
            }
        } else {
            ContentUnavailableView(
                "暂无 DDL",
                systemImage: "doc.plaintext",
                description: Text("打开任意数据表后，可在此查看完整建表语句。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private static let historyTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    @ViewBuilder
    private var inspectorHistoryView: some View {
        let activeConnID = appState.activeTab?.connectionID ?? appState.selectedProfileID
        let filteredHistory: [QueryHistoryItem] = appState.queryHistory.filter { item in
            if historyStatusFilter == 1 && !item.succeeded { return false }
            if historyStatusFilter == 2 && item.succeeded { return false }
            if historyCurrentConnectionOnly, let activeConnID, item.connectionID != activeConnID {
                return false
            }
            let kw = historySearch.trimmingCharacters(in: .whitespacesAndNewlines)
            if !kw.isEmpty {
                let inSQL = item.sql.localizedCaseInsensitiveContains(kw)
                let inDB = item.database?.localizedCaseInsensitiveContains(kw) == true
                let inErr = item.errorMessage?.localizedCaseInsensitiveContains(kw) == true
                return inSQL || inDB || inErr
            }
            return true
        }

        VStack(spacing: 0) {
            // Search & Filter Bar
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    TextField("搜索 SQL / 数据库 / 错误...", text: $historySearch)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                    if !historySearch.isEmpty {
                        Button {
                            historySearch = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.2)))

                HStack(spacing: 8) {
                    Picker("", selection: $historyStatusFilter) {
                        Text("全部").tag(0)
                        Text("成功").tag(1)
                        Text("失败").tag(2)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .fixedSize()

                    Spacer()

                    Toggle("本连接", isOn: $historyCurrentConnectionOnly)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.system(size: 12))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))

            Divider()

            if !filteredHistory.isEmpty {
                List {
                    Section {
                        ForEach(filteredHistory.prefix(200)) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(item.succeeded ? .green : .red)
                                        .frame(width: 6, height: 6)
                                    if let connID = item.connectionID,
                                       let prof = appState.profile(for: connID) {
                                        Text(prof.name)
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(prof.engine.accentColor)
                                            .lineLimit(1)
                                    }
                                    if let db = item.database, !db.isEmpty {
                                        Text(item.schema.map { "\(db).\($0)" } ?? db)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Text("\(item.durationMs) ms")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }

                                Text(item.sql.replacingOccurrences(of: "\n", with: " "))
                                    .font(.caption.monospaced())
                                    .lineLimit(2)
                                    .foregroundStyle(.primary)

                                if let err = item.errorMessage, !err.isEmpty {
                                    Text(err)
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                        .lineLimit(2)
                                }

                                HStack(spacing: 8) {
                                    Text(Self.historyTimeFormatter.string(from: item.executedAt))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                    if item.succeeded {
                                        Text("\(item.rowCount) 行")
                                            .font(.system(size: 10))
                                            .foregroundStyle(.tertiary)
                                    }
                                    Spacer()
                                    Button {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(item.sql, forType: .string)
                                        appState.statusMessage = "已复制历史 SQL"
                                    } label: {
                                        Image(systemName: "doc.on.doc")
                                            .font(.system(size: 10.5))
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(.secondary)
                                    .help("复制 SQL")

                                    Button {
                                        appState.loadHistoryIntoNewTab(item)
                                    } label: {
                                        Image(systemName: "plus.square")
                                            .font(.system(size: 10.5))
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(.secondary)
                                    .help("在新查询标签页中打开")
                                }
                            }
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                appState.loadHistoryIntoEditor(item)
                            }
                            .contextMenu {
                                Button("回填到当前编辑器") {
                                    appState.loadHistoryIntoEditor(item)
                                }
                                Button("在新查询标签页打开") {
                                    appState.loadHistoryIntoNewTab(item)
                                }
                                Button("复制 SQL") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(item.sql, forType: .string)
                                }
                            }
                        }
                    } header: {
                        HStack {
                            Text("匹配 \(filteredHistory.count) / 共 \(appState.queryHistory.count) 条")
                            Spacer()
                            Button("清空") {
                                appState.clearQueryHistory()
                            }
                            .font(.caption2)
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                        }
                    }
                }
                .listStyle(.inset)
            } else {
                ContentUnavailableView(
                    appState.queryHistory.isEmpty ? "暂无查询历史" : "无匹配的历史记录",
                    systemImage: "clock",
                    description: Text(appState.queryHistory.isEmpty ? "执行 SQL 后会记录在这里，点击即可回填到编辑器。" : "尝试调整搜索关键词或筛选条件。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}
