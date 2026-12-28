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

    var body: some View {
        inspectorView
    }

    // MARK: - 右侧检查器

    private var inspectorView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Picker("", selection: $inspectorTab) {
                    ForEach(InspectorTab.allCases) { tab in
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
    }

    @ViewBuilder
    private var inspectorRowDetailView: some View {
        if let result = resultDisplayBridge.displayResult(for: appState.queryResult),
           let rowIdx = appState.selectedRowIndex,
           rowIdx >= 0, rowIdx < result.rows.count {
            let srcRow = resultDisplayBridge.sourceRowIndex(forDisplayRow: rowIdx, source: appState.queryResult)
            List {
                Section("第 #\(srcRow + 1) 行（共 \(result.columns.count) 列）") {
                    ForEach(Array(result.columns.enumerated()), id: \.offset) { idx, colName in
                        let coord = CellCoordinate(row: srcRow, col: idx)
                        let baseVal = idx < result.rows[rowIdx].count ? result.rows[rowIdx][idx] : nil
                        let rawVal = appState.pendingEdits.keys.contains(coord) ? (appState.pendingEdits[coord] ?? nil) : baseVal
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(colName)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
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
                            }
                            if let val = rawVal {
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
        } else {
            ContentUnavailableView(
                "未选中数据行",
                systemImage: "list.bullet.rectangle",
                description: Text("点击左侧数据表中的任意一行，即可在此查看完整字段值。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var inspectorStructureView: some View {
        if !appState.columns.isEmpty && appState.activeProfile?.engine.isSQL == true {
            List {
                Section("表结构（\(appState.selectedTable ?? "") · \(appState.columns.count) 列）") {
                    ForEach(appState.columns) { col in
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
            }
            .listStyle(.inset)
        } else {
            ContentUnavailableView(
                "暂无表结构",
                systemImage: "tablecells",
                description: Text("打开任意数据表后，可在此快速查看字段与类型。")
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

    @ViewBuilder
    private var inspectorHistoryView: some View {
        if !appState.queryHistory.isEmpty {
            List {
                Section {
                    ForEach(appState.queryHistory.prefix(30)) { item in
                        Button {
                            appState.loadHistoryIntoEditor(item)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(item.succeeded ? .green : .red)
                                        .frame(width: 6, height: 6)
                                    Text(item.database ?? "SQL")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text("\(item.durationMs) ms")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                                Text(item.sql.replacingOccurrences(of: "\n", with: " "))
                                    .font(.caption.monospaced())
                                    .lineLimit(2)
                                    .foregroundStyle(.primary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    HStack {
                        Text("最近查询历史（\(min(appState.queryHistory.count, 30))）")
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
                "暂无查询历史",
                systemImage: "clock",
                description: Text("执行 SQL 后会记录在这里，点击即可回填到编辑器。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
