import AppKit
import SwiftUI

private struct ExplainPlanRequest: Identifiable {
    let id = UUID()
    let result: QueryResultSet
    let isPostgreSQL: Bool
}

enum SQLResultPanelMode {
    case table
    case query
}

struct FilteredGridCache: Sendable {
    let sourceResultID: UUID
    let query: String
    let caseSensitive: Bool
    let displayResult: QueryResultSet
    let sourceRowIndices: [Int]
}

/// 在结果网格与右侧检查器之间共享筛选后的行映射，不污染 ContentView / Sidebar 的 @Observable 追踪
@Observable
@MainActor
final class ResultDisplayBridge {
    var filteredCache: FilteredGridCache? = nil

    func displayResult(for source: QueryResultSet?) -> QueryResultSet? {
        guard let source else { return nil }
        if let cache = filteredCache, cache.sourceResultID == source.id {
            return cache.displayResult
        }
        return source
    }

    func sourceRowIndex(forDisplayRow displayRow: Int, source: QueryResultSet?) -> Int {
        guard let source,
              let cache = filteredCache,
              cache.sourceResultID == source.id,
              displayRow >= 0, displayRow < cache.sourceRowIndices.count
        else { return displayRow }
        return cache.sourceRowIndices[displayRow]
    }
}

/// SQL 结果网格与表数据工作面板（独立持有搜索、筛选、多选统计、单元格弹窗状态，避免触发编辑器与侧边栏重绘）
struct SQLResultPanelView: View {
    @Bindable var appState: AppState
    let tabID: UUID
    let editorController: SQLEditorController
    let resultDisplayBridge: ResultDisplayBridge
    let mode: SQLResultPanelMode

    @State private var generatedSQLRequest: GeneratedSQLRequest? = nil
    @State private var cellDetailRequest: CellDetailRequest? = nil
    @State private var explainPlanRequest: ExplainPlanRequest? = nil
    @State private var jumpToTableRequest: JumpToTableRequest? = nil
    @State private var resultDiffRequest: ResultDiffRequest? = nil
    @State private var resultSearchText: String = ""
    @State private var resultSearchCaseSensitive: Bool = false
    @State private var resultSearchFilterRowsOnly: Bool = false
    @State private var resultSearchMatches: [CellCoordinate] = []
    @State private var resultSearchMatchIndex: Int = 0
    @State private var resultSearchDebounceTask: Task<Void, Never>? = nil
    @State private var showDiscardPendingConfirm: Bool = false
    @State private var showPendingSQLPreview: Bool = false
    @State private var showPageJumpPopover: Bool = false
    @State private var pageJumpInput: String = ""
    @State private var showExportOptionsSheet: Bool = false
    @State private var resultSearchComputeTask: Task<Void, Never>? = nil
    @FocusState private var isResultSearchFocused: Bool
    @State private var showColumnManagerPopover: Bool = false
    @State private var selectedGridRows: [Int] = []
    @State private var selectedGridCol: Int? = nil
    @State private var cachedSelectionStats: SelectionStatsSummary? = nil
    @State private var showSelectionStatsPopover: Bool = false
    @State private var showChartSheet: Bool = false

    private var filteredGridCache: FilteredGridCache? {
        get { resultDisplayBridge.filteredCache }
        nonmutating set { resultDisplayBridge.filteredCache = newValue }
    }

    private var currentTabIndex: Int? {
        appState.tabIndex(for: tabID)
    }

    private var rawTabResult: QueryResultSet? {
        guard let tab = currentTab else { return nil }
        if let pinnedID = tab.activePinnedResultID,
           let pinned = tab.pinnedResults.first(where: { $0.id == pinnedID })
        {
            return pinned.result
        }
        return tab.result
    }

    private var activeDisplayResult: QueryResultSet? {
        guard let result = rawTabResult else { return nil }
        let q = resultSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard resultSearchFilterRowsOnly, !q.isEmpty else { return result }
        if let cache = filteredGridCache,
           cache.sourceResultID == result.id,
           cache.query == q,
           cache.caseSensitive == resultSearchCaseSensitive
        {
            return cache.displayResult
        }
        return result
    }

    private var activeResultSearchMatch: CellCoordinate? {
        guard !resultSearchMatches.isEmpty,
              resultSearchMatchIndex >= 0,
              resultSearchMatchIndex < resultSearchMatches.count
        else { return nil }
        return resultSearchMatches[resultSearchMatchIndex]
    }

    private func stepResultSearchMatch(delta: Int) {
        guard !resultSearchMatches.isEmpty else { return }
        let count = resultSearchMatches.count
        resultSearchMatchIndex = (resultSearchMatchIndex + delta % count + count) % count
        if let match = activeResultSearchMatch, let idx = appState.tabIndex(for: tabID) {
            appState.sqlTabs[idx].selectedRowIndex = match.row
        }
    }

    private func sourceRowIndex(forDisplayRow displayRow: Int) -> Int {
        guard let result = rawTabResult else { return displayRow }
        let q = resultSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard resultSearchFilterRowsOnly,
              !q.isEmpty,
              let cache = filteredGridCache,
              cache.sourceResultID == result.id,
              cache.query == q,
              cache.caseSensitive == resultSearchCaseSensitive,
              displayRow >= 0, displayRow < cache.sourceRowIndices.count
        else { return displayRow }
        return cache.sourceRowIndices[displayRow]
    }

    private func refreshFilteredGridCache() {
        resultSearchComputeTask?.cancel()
        resultSearchComputeTask = nil

        let q = resultSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let result = rawTabResult else {
            filteredGridCache = nil
            resultSearchMatches = []
            resultSearchMatchIndex = 0
            return
        }

        let hiddenCols = currentTab?.hiddenColumns ?? []
        let caseSensitive = resultSearchCaseSensitive
        let filterRowsOnly = resultSearchFilterRowsOnly
        let existingCache = filteredGridCache
        let cacheValid = filterRowsOnly
            && existingCache != nil
            && existingCache?.sourceResultID == result.id
            && existingCache?.query == q
            && existingCache?.caseSensitive == caseSensitive
        let cachedDisplayResult = cacheValid ? existingCache?.displayResult : nil

        resultSearchComputeTask = Task {
            let computed: (cache: FilteredGridCache?, coords: [CellCoordinate])? = await Task.detached(priority: .userInitiated) {
                let compareOptions: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
                let visibleColumnIndices = result.columns.indices.filter { colIdx in
                    let colName = result.columns[colIdx]
                    return colName != "__dbx_ctid" && !hiddenCols.contains(colName)
                }

                func matches(_ text: String) -> Bool {
                    text.range(of: q, options: compareOptions) != nil
                }

                var coords: [CellCoordinate] = []
                let maxMatches = 2_000
                var nextCache: FilteredGridCache? = nil

                if filterRowsOnly {
                    if let targetResult = cachedDisplayResult {
                        nextCache = existingCache
                        outer: for (rIdx, row) in targetResult.rows.enumerated() {
                            if Task.isCancelled { return nil }
                            for colIdx in visibleColumnIndices where colIdx < row.count {
                                if matches(row[colIdx] ?? "NULL") {
                                    coords.append(CellCoordinate(row: rIdx, col: colIdx))
                                    if coords.count >= maxMatches { break outer }
                                }
                            }
                        }
                    } else {
                        var matchedRows: [[String?]] = []
                        var sourceIndices: [Int] = []
                        for (idx, row) in result.rows.enumerated() {
                            if idx % 256 == 0 && Task.isCancelled { return nil }
                            var rowMatched = false
                            let displayRowIndex = matchedRows.count
                            for colIdx in visibleColumnIndices where colIdx < row.count {
                                if matches(row[colIdx] ?? "NULL") {
                                    rowMatched = true
                                    if coords.count < maxMatches {
                                        coords.append(CellCoordinate(row: displayRowIndex, col: colIdx))
                                    }
                                }
                            }
                            if rowMatched {
                                matchedRows.append(row)
                                sourceIndices.append(idx)
                            }
                        }
                        let display = QueryResultSet(
                            columns: result.columns,
                            columnTypes: result.columnTypes,
                            rows: matchedRows,
                            affectedRows: result.affectedRows,
                            executionTimeMs: result.executionTimeMs,
                            truncated: result.truncated
                        )
                        nextCache = FilteredGridCache(
                            sourceResultID: result.id,
                            query: q,
                            caseSensitive: caseSensitive,
                            displayResult: display,
                            sourceRowIndices: sourceIndices
                        )
                    }
                } else {
                    outer: for (rIdx, row) in result.rows.enumerated() {
                        if rIdx % 256 == 0 && Task.isCancelled { return nil }
                        for colIdx in visibleColumnIndices where colIdx < row.count {
                            if matches(row[colIdx] ?? "NULL") {
                                coords.append(CellCoordinate(row: rIdx, col: colIdx))
                                if coords.count >= maxMatches { break outer }
                            }
                        }
                    }
                }

                return (nextCache, coords)
            }.value

            guard !Task.isCancelled, let computed else { return }
            filteredGridCache = computed.cache
            resultSearchMatches = computed.coords
            if computed.coords.isEmpty {
                resultSearchMatchIndex = 0
            } else {
                resultSearchMatchIndex = min(resultSearchMatchIndex, computed.coords.count - 1)
            }
        }
    }

    private var currentTab: SQLWorkspaceTab? {
        appState.sqlTabs.first(where: { $0.id == tabID })
    }

    var body: some View {
        Group {
            if let tab = currentTab {
                switch mode {
                case .table:
                    VStack(spacing: 0) {
                        tableModeStrip(tab: tab)
                        if tab.viewMode == .data && tab.showVisualFilterBar,
                           let tabIdx = currentTabIndex
                        {
                            Divider()
                            VisualFilterBarView(
                                rules: Binding(
                                    get: { appState.sqlTabs.indices.contains(tabIdx) ? appState.sqlTabs[tabIdx].filterRules : [] },
                                    set: { if appState.sqlTabs.indices.contains(tabIdx) { appState.sqlTabs[tabIdx].filterRules = $0 } }
                                ),
                                logic: Binding(
                                    get: { appState.sqlTabs.indices.contains(tabIdx) ? appState.sqlTabs[tabIdx].filterLogic : .and },
                                    set: { if appState.sqlTabs.indices.contains(tabIdx) { appState.sqlTabs[tabIdx].filterLogic = $0 } }
                                ),
                                columns: tab.columns,
                                fallbackColumnNames: tab.result?.columns ?? [],
                                engine: appState.engine(for: tab.connectionID),
                                onApply: { generatedWhere in
                                    Task { await appState.applyTableFilter(generatedWhere) }
                                },
                                onClear: {
                                    Task { await appState.applyTableFilter("") }
                                }
                            )
                        }
                        Divider()

                        // 使用 ZStack 保持数据网格存活，切换 数据/结构/DDL 时零重建延迟
                        ZStack {
                            resultGridArea(tab: tab, showExecuteButton: false)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .opacity(tab.viewMode == .data ? 1 : 0)
                                .allowsHitTesting(tab.viewMode == .data)

                            if tab.viewMode == .structure {
                                TableStructureView(appState: appState)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            } else if tab.viewMode == .ddl {
                                TableDDLView(appState: appState)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                case .query:
                    resultGridArea(tab: tab, showExecuteButton: true)
                }
            }
        }
        .onDisappear {
            resultSearchDebounceTask?.cancel()
            resultSearchDebounceTask = nil
            resultSearchComputeTask?.cancel()
            resultSearchComputeTask = nil
            resultDisplayBridge.filteredCache = nil
        }
        .onChange(of: tabID) { _, _ in
            resultSearchText = ""
            selectedGridRows = []
            selectedGridCol = nil
            cachedSelectionStats = nil
            filteredGridCache = nil
            refreshFilteredGridCache()
        }
        .onChange(of: resultSearchText) { _, newValue in
            selectedGridRows = []
            selectedGridCol = nil
            cachedSelectionStats = nil
            resultSearchMatchIndex = 0
            resultSearchDebounceTask?.cancel()
            if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                refreshFilteredGridCache()
            } else {
                resultSearchDebounceTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    guard !Task.isCancelled else { return }
                    refreshFilteredGridCache()
                }
            }
        }
        .onChange(of: resultSearchCaseSensitive) { _, _ in
            resultSearchMatchIndex = 0
            refreshFilteredGridCache()
        }
        .onChange(of: resultSearchFilterRowsOnly) { _, _ in
            selectedGridRows = []
            selectedGridCol = nil
            cachedSelectionStats = nil
            resultSearchMatchIndex = 0
            refreshFilteredGridCache()
        }
        .onChange(of: appState.resultFindTriggerToken) { _, _ in
            guard tabID == appState.activeTabID, let idx = currentTabIndex else { return }
            appState.sqlTabs[idx].showingMessages = false
            NSApp.keyWindow?.makeFirstResponder(nil)
            DispatchQueue.main.async {
                isResultSearchFocused = true
            }
        }
        .onChange(of: appState.exportOptionsTriggerToken) { _, _ in
            guard tabID == appState.activeTabID, rawTabResult != nil else { return }
            showExportOptionsSheet = true
        }
        .onChange(of: rawTabResult?.id) { _, _ in
            selectedGridRows = []
            selectedGridCol = nil
            cachedSelectionStats = nil
            resultSearchMatchIndex = 0
            refreshFilteredGridCache()
        }
        .sheet(item: $generatedSQLRequest) { req in
            GeneratedSQLSheet(request: req)
        }
        .sheet(item: $cellDetailRequest) { req in
            CellDetailEditorSheet(
                request: req,
                onSave: { newValue in
                    appState.recordCellEdit(row: req.rowIndex, col: req.colIndex, newValue: newValue)
                },
                onSaveExpression: { expr in
                    appState.stageCellExpression(row: req.rowIndex, col: req.colIndex, expression: expr)
                }
            )
        }
        .sheet(isPresented: $showChartSheet) {
            if let res = activeDisplayResult, let tab = currentTab {
                ResultChartSheet(title: tab.title, result: res)
            }
        }
        .sheet(item: $explainPlanRequest) { req in
            ExplainPlanSheet(result: req.result, isPostgreSQL: req.isPostgreSQL)
        }
        .sheet(item: $jumpToTableRequest) { req in
            JumpToTableSheet(appState: appState, request: req)
        }
        .sheet(item: $resultDiffRequest) { req in
            ResultDiffSheet(request: req)
        }
        .sheet(isPresented: $showExportOptionsSheet) {
            if let raw = rawTabResult, let tab = currentTab {
                let displayRes = activeDisplayResult ?? raw
                let allUserCols = raw.columns.indices.filter { raw.columns[$0] != "__dbx_ctid" && raw.columns[$0] != "__dbx_rowid" }
                let pinnedIndices = tab.pinnedColumns.compactMap { name in
                    allUserCols.first(where: { raw.columns[$0] == name && !tab.hiddenColumns.contains(name) })
                }
                let pinnedSet = Set(pinnedIndices)
                let visibleColIndices = pinnedIndices + allUserCols.filter {
                    !tab.hiddenColumns.contains(raw.columns[$0]) && !pinnedSet.contains($0)
                }
                let filteredRowIndices: [Int]? = {
                    let q = resultSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if resultSearchFilterRowsOnly, !q.isEmpty,
                       let cache = filteredGridCache,
                       cache.sourceResultID == raw.id,
                       cache.query == q,
                       cache.caseSensitive == resultSearchCaseSensitive
                    {
                        return cache.sourceRowIndices
                    }
                    return nil
                }()
                ExportOptionsSheet(
                    title: tab.title,
                    totalRowCount: raw.rows.count,
                    tableTotalRowCount: tab.totalRowCount,
                    filteredRowCount: displayRes.rows.count,
                    selectedRowCount: selectedGridRows.count,
                    totalColumnCount: allUserCols.count,
                    visibleColumnCount: visibleColIndices.count
                ) { options in
                    appState.exportResultWithOptions(
                        options,
                        result: raw,
                        tab: tab,
                        visibleColumnIndices: visibleColIndices,
                        filteredRowIndices: filteredRowIndices,
                        selectedDisplayRowIndices: Set(selectedGridRows)
                    )
                }
            }
        }
    }

    private func resultGridArea(tab: SQLWorkspaceTab, showExecuteButton: Bool) -> some View {
        VStack(spacing: 0) {
            Group {
                if tab.showingMessages {
                    VStack(spacing: 0) {
                        resultHeaderBar(tab: tab, currentResult: rawTabResult)
                        Divider()
                        executionLogsView(tab: tab)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error = tab.errorMessage, tab.activePinnedResultID == nil {
                    VStack(spacing: 0) {
                        resultHeaderBar(tab: tab, currentResult: rawTabResult)
                        Divider()
                        VStack(spacing: 14) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 32))
                                .foregroundStyle(.red)
                            Text("查询执行失败")
                                .font(.headline)
                            ScrollView {
                                Text(error)
                                    .font(.callout.monospaced())
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(12)
                            }
                            .frame(maxWidth: 640, maxHeight: 160)
                            .background(Color.red.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.red.opacity(0.28), lineWidth: 1))

                            HStack(spacing: 10) {
                                if let loc = tab.lastErrorLocation, tab.tableName == nil {
                                    Button {
                                        appState.requestJumpToError(tabID: tab.id, location: loc)
                                    } label: {
                                        let posText = loc.line.map { "第 \($0) 行" } ?? "报错位置"
                                        Label("定位到\(posText)", systemImage: "scope")
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }

                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(error, forType: .string)
                                    appState.statusMessage = "已复制错误信息"
                                } label: {
                                    Label("复制错误信息", systemImage: "doc.on.doc")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                if tab.result != nil, let idx = currentTabIndex {
                                    Button("返回数据视图") {
                                        appState.sqlTabs[idx].errorMessage = nil
                                        appState.errorMessage = nil
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                        }
                        .padding(24)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let displayResult = activeDisplayResult {
                    let isFilteringRows = resultSearchFilterRowsOnly && !resultSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    let editableColSet: Set<String>? = tab.columns.isEmpty ? nil : Set(
                        tab.columns
                            .filter { !($0.extra?.uppercased().contains("GENERATED") ?? false) }
                            .map { $0.name.lowercased() }
                    )
                    VStack(spacing: 0) {
                        resultHeaderBar(tab: tab, currentResult: displayResult)
                        Divider()

                        let colTypeMap = Dictionary(
                            tab.columns.map { ($0.name.lowercased(), $0.dataType) },
                            uniquingKeysWith: { first, _ in first }
                        )
                        let colCommentMap = appState.resolvedColumnComments(for: tab)
                        let fkMap: [String: ForeignKeyJumpTarget] = {
                            var map: [String: ForeignKeyJumpTarget] = [:]
                            for fk in tab.foreignKeys {
                                for (i, localCol) in fk.columns.enumerated() {
                                    let refCol = i < fk.referencedColumns.count
                                        ? fk.referencedColumns[i]
                                        : (fk.referencedColumns.first ?? "id")
                                    let key = localCol.lowercased()
                                    if map[key] == nil {
                                        map[key] = ForeignKeyJumpTarget(
                                            referencedSchema: fk.referencedSchema,
                                            referencedTable: fk.referencedTable,
                                            referencedColumn: refCol
                                        )
                                    }
                                }
                            }
                            return map
                        }()
                        let isViewingPinned = tab.activePinnedResultID != nil
                        let tabCanEdit = appState.canEditGrid(for: tab)
                        let tabSelectedRowBinding = Binding<Int?>(
                            get: { appState.sqlTabs.first(where: { $0.id == tab.id })?.selectedRowIndex },
                            set: { newVal in
                                if let idx = appState.tabIndex(for: tab.id) {
                                    appState.sqlTabs[idx].selectedRowIndex = newVal
                                }
                            }
                        )
                        if tab.isTransposeMode {
                            transposeRecordView(
                                tab: tab,
                                result: displayResult,
                                isEditable: tabCanEdit && !isFilteringRows && !isViewingPinned
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                        let displayPendingEdits: [CellCoordinate: String?] = {
                            guard !isViewingPinned else { return [:] }
                            guard isFilteringRows, let cache = filteredRowCache else { return tab.pendingEdits }
                            var mapped: [CellCoordinate: String?] = [:]
                            for (displayRow, srcRow) in cache.sourceRowIndices.enumerated() {
                                for (coord, val) in tab.pendingEdits where coord.row == srcRow {
                                    mapped[CellCoordinate(row: displayRow, col: coord.col)] = val
                                }
                            }
                            return mapped
                        }()
                        let displayPendingDeletes: Set<Int> = {
                            guard !isViewingPinned else { return [] }
                            guard isFilteringRows, let cache = filteredRowCache else { return tab.pendingDeletes }
                            var mapped: Set<Int> = []
                            for (displayRow, srcRow) in cache.sourceRowIndices.enumerated() where tab.pendingDeletes.contains(srcRow) {
                                mapped.insert(displayRow)
                            }
                            return mapped
                        }()
                        let displayPendingExprs: Set<CellCoordinate> = {
                            guard !isViewingPinned else { return [] }
                            guard isFilteringRows, let cache = filteredRowCache else { return tab.pendingExpressionCells }
                            var mapped: Set<CellCoordinate> = []
                            for (displayRow, srcRow) in cache.sourceRowIndices.enumerated() {
                                for coord in tab.pendingExpressionCells where coord.row == srcRow {
                                    mapped.insert(CellCoordinate(row: displayRow, col: coord.col))
                                }
                            }
                            return mapped
                        }()
                        VirtualizedDataGrid(
                            result: displayResult,
                            pendingEdits: displayPendingEdits,
                            pendingInserts: (isFilteringRows || isViewingPinned) ? [] : tab.pendingInserts,
                            pendingDeletes: displayPendingDeletes,
                            pendingExpressionCells: displayPendingExprs,
                            rowHeight: appState.preferences.gridDensity.rowHeight,
                            isEditable: tabCanEdit && !isViewingPinned,
                            editableColumnNames: editableColSet,
                            singleClickToEdit: appState.preferences.gridSingleClickToEdit,
                            isPostgreSQL: appState.isPostgreSQL(connectionID: tab.connectionID),
                            columnTypeOverrides: colTypeMap,
                            columnComments: colCommentMap,
                            foreignKeyTargets: fkMap,
                            tableName: tab.tableName,
                            sortColumn: tab.sortColumn,
                            sortAscending: tab.sortAscending,
                            searchQuery: resultSearchText,
                            searchCaseSensitive: resultSearchCaseSensitive,
                            activeSearchMatch: activeResultSearchMatch,
                            hiddenColumns: tab.hiddenColumns,
                            pinnedColumns: tab.pinnedColumns,
                            selectedRowIndex: tabSelectedRowBinding,
                            onCellEdited: { row, col, newValue in
                                let srcRow = sourceRowIndex(forDisplayRow: row)
                                appState.recordCellEdit(row: srcRow, col: col, newValue: newValue)
                            },
                            onDeleteRows: { rows in
                                let mapped = rows.map { sourceRowIndex(forDisplayRow: $0) }
                                appState.requestDeleteRows(at: mapped, tabID: tab.id)
                            },
                            onStageDeleteRows: { rows in
                                let mapped = rows.map { sourceRowIndex(forDisplayRow: $0) }
                                appState.stageDeleteRows(at: mapped, tabID: tab.id)
                            },
                            onRevertCellEdit: { row, col in
                                appState.revertCellEdit(row: sourceRowIndex(forDisplayRow: row), col: col, tabID: tab.id)
                            },
                            onRevertRowEdits: { row in
                                appState.revertRowEdits(row: sourceRowIndex(forDisplayRow: row), tabID: tab.id)
                            },
                            onSetCellExpression: { row, col, expr in
                                appState.stageCellExpression(row: sourceRowIndex(forDisplayRow: row), col: col, expression: expr, tabID: tab.id)
                            },
                            onBatchSetColumnValue: { rows, col, val in
                                let mapped = rows.map { sourceRowIndex(forDisplayRow: $0) }
                                appState.batchEditColumn(rows: mapped, col: col, value: val, tabID: tab.id)
                            },
                            onFillDownColumn: { rows, col in
                                let mapped = rows.map { sourceRowIndex(forDisplayRow: $0) }
                                appState.fillDownColumn(rows: mapped, col: col, tabID: tab.id)
                            },
                            onPasteTSV: { row, col, tsv in
                                appState.pasteTSVIntoGrid(startingAtRow: sourceRowIndex(forDisplayRow: row), col: col, tsv: tsv, tabID: tab.id)
                            },
                            onUndoGridEdit: {
                                appState.undoGridEdit(tabID: tab.id)
                            },
                            onRedoGridEdit: {
                                appState.redoGridEdit(tabID: tab.id)
                            },
                            onQuickFilter: tab.tableName != nil ? { col, op, val in
                                Task { await appState.applyQuickCellFilter(column: col, op: op, value: val, tabID: tab.id) }
                            } : nil,
                            onGenerateSQL: { kind, rowIndices in
                                let exportColIndices = displayResult.columns.indices.filter { displayResult.columns[$0] != "__dbx_ctid" && displayResult.columns[$0] != "__dbx_rowid" }
                                let selectedRows: [[String?]] = rowIndices.compactMap { rowIdx in
                                    guard rowIdx >= 0, rowIdx < displayResult.rows.count else { return nil }
                                    return exportColIndices.map { colIdx in
                                        let srcRow = sourceRowIndex(forDisplayRow: rowIdx)
                                        let coord = CellCoordinate(row: srcRow, col: colIdx)
                                        if tab.pendingEdits.keys.contains(coord) {
                                            return tab.pendingEdits[coord] ?? nil
                                        }
                                        return colIdx < displayResult.rows[rowIdx].count ? displayResult.rows[rowIdx][colIdx] : nil
                                    }
                                }
                                let connProfile = appState.profiles.first(where: { $0.id == tab.connectionID })
                                generatedSQLRequest = GeneratedSQLRequest(
                                    kind: kind,
                                    connectionTitle: connProfile?.name ?? tab.database ?? "SQL",
                                    engine: connProfile?.engine ?? .mysql,
                                    database: tab.database,
                                    schema: tab.schema,
                                    tableName: tab.tableName ?? "table_name",
                                    columns: exportColIndices.map { displayResult.columns[$0] },
                                    columnTypes: exportColIndices.map { $0 < displayResult.columnTypes.count ? displayResult.columnTypes[$0] : "" },
                                    primaryKeyColumns: tab.columns.filter(\.isPrimaryKey).map(\.name),
                                    rows: selectedRows
                                )
                            },
                            onSortColumn: { col in
                                Task { await appState.toggleSort(column: col) }
                            },
                            onSetSortColumn: { col, asc in
                                Task { await appState.setSort(column: col, ascending: asc) }
                            },
                            onFilterByColumn: tab.tableName != nil ? { col in
                                appState.openVisualFilterForColumn(col, tabID: tab.id)
                            } : nil,
                            onInspectCell: { row, col, colName, colType, value in
                                let mappedRow = row >= displayResult.rows.count ? row : sourceRowIndex(forDisplayRow: row)
                                let colIsEditable = editableColSet?.contains(colName.lowercased()) ?? true
                                let resolvedType = colTypeMap[colName.lowercased()] ?? colType
                                cellDetailRequest = CellDetailRequest(
                                    rowIndex: mappedRow,
                                    colIndex: col,
                                    columnName: colName,
                                    columnType: resolvedType,
                                    isPostgreSQL: appState.isPostgreSQL(connectionID: tab.connectionID),
                                    initialValue: value,
                                    isEditable: tabCanEdit && !isFilteringRows && !isViewingPinned && colIsEditable
                                )
                            },
                            onSelectionChanged: { rows, col in
                                selectedGridRows = rows
                                selectedGridCol = col
                                cachedSelectionStats = computeSelectionStats(result: displayResult, rows: rows, col: col)
                            },
                            onTogglePinColumn: { colName in
                                appState.togglePinColumn(colName)
                            },
                            onHideColumn: { colName in
                                appState.toggleColumnVisibility(colName)
                                refreshFilteredGridCache()
                            },
                            onShowAllColumns: {
                                appState.showAllHiddenColumns()
                                refreshFilteredGridCache()
                            },
                            onDuplicateRowsAsDraft: { rows in
                                let mapped = rows.map { sourceRowIndex(forDisplayRow: $0) }
                                appState.duplicateRowsAsDraft(at: mapped)
                            },
                            onRemoveDraftRows: { rows in
                                appState.removeDraftInsertRows(at: rows)
                            },
                            onForeignKeyJump: { fkTarget, cellValue in
                                guard let db = tab.database ?? appState.selectedDatabase, !db.isEmpty else { return }
                                let targetSchema = fkTarget.referencedSchema ?? tab.schema ?? appState.selectedSchema
                                Task {
                                    await appState.openTableWithFilter(
                                        connectionID: tab.connectionID,
                                        database: db,
                                        schema: targetSchema,
                                        tableName: fkTarget.referencedTable,
                                        columnName: fkTarget.referencedColumn,
                                        value: cellValue
                                    )
                                }
                            },
                            onJumpToTableWithValue: { colName, cellValue in
                                guard let db = tab.database ?? appState.selectedDatabase, !db.isEmpty else { return }
                                jumpToTableRequest = JumpToTableRequest(
                                    connectionID: tab.connectionID,
                                    database: db,
                                    schema: tab.schema ?? appState.selectedSchema,
                                    sourceColumnName: colName,
                                    value: cellValue
                                )
                            }
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView(
                        "暂无查询结果",
                        systemImage: "tablecells",
                        description: Text("点击左侧数据表，或在上方输入 SQL 后按 ⌘↩ 执行。")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            if tab.errorMessage == nil, let err = appState.errorMessage, !err.isEmpty {
                Divider()
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                    Text(err)
                        .font(.system(size: 11.5).monospaced())
                        .foregroundStyle(.red)
                        .lineLimit(3)
                        .textSelection(.enabled)
                        .help(err)
                    Spacer(minLength: 8)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(err, forType: .string)
                        appState.statusMessage = "已复制错误信息"
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("复制错误信息")
                    .accessibilityLabel("复制错误信息")
                    Button {
                        appState.errorMessage = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("关闭错误提示")
                    .accessibilityLabel("关闭错误提示")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.08))
            }

            Divider()

            HStack(spacing: 10) {
                SQLResultStatusLabel(appState: appState, tabHasError: tab.errorMessage != nil)

                if tab.tableName == nil,
                   !appState.canEditGrid(for: tab),
                   let reason = tab.editabilityReason,
                   !reason.isEmpty,
                   tab.result?.columns.isEmpty == false {
                    Label(reason, systemImage: "lock.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.1), in: Capsule())
                        .help("结果集只读原因：\(reason)")
                }

                Spacer(minLength: 8)

                if !tab.gridUndoStack.isEmpty || !tab.gridRedoStack.isEmpty {
                    HStack(spacing: 4) {
                        Button {
                            appState.undoGridEdit(tabID: tab.id)
                        } label: {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.caption)
                        }
                        .buttonStyle(.plain)
                        .disabled(tab.gridUndoStack.isEmpty)
                        .help("撤销表格编辑 (⌘Z)")
                        .accessibilityLabel("撤销表格编辑")

                        Button {
                            appState.redoGridEdit(tabID: tab.id)
                        } label: {
                            Image(systemName: "arrow.uturn.forward")
                                .font(.caption)
                        }
                        .buttonStyle(.plain)
                        .disabled(tab.gridRedoStack.isEmpty)
                        .help("重做表格编辑 (⇧⌘Z)")
                        .accessibilityLabel("重做表格编辑")
                    }
                    .foregroundStyle(.secondary)

                    Divider().frame(height: 14)
                }

                let tabHasPending = tab.hasAnyPendingGridChanges
                if tabHasPending {
                    let editCount = tab.pendingEdits.count
                    let insertCount = tab.pendingInserts.count
                    let deleteCount = tab.pendingDeletes.count
                    let summary = [
                        editCount > 0 ? "改 \(editCount)" : nil,
                        insertCount > 0 ? "增 \(insertCount)" : nil,
                        deleteCount > 0 ? "删 \(deleteCount)" : nil,
                    ].compactMap { $0 }.joined(separator: " · ")

                    Button {
                        showPendingSQLPreview.toggle()
                    } label: {
                        Label("预览 SQL", systemImage: "doc.text.magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("预览即将提交的所有 UPDATE / INSERT / DELETE 语句")
                    .popover(isPresented: $showPendingSQLPreview, arrowEdge: .top) {
                        pendingCommitSQLPreviewPopover(tab: tab)
                    }

                    Button {
                        showDiscardPendingConfirm = true
                    } label: {
                        Text("放弃修改")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .alert("放弃所有未提交的表格修改？", isPresented: $showDiscardPendingConfirm) {
                        Button("取消", role: .cancel) {}
                        Button("确认放弃", role: .destructive) {
                            appState.discardPendingEdits()
                        }
                    } message: {
                        Text("将丢弃当前表格的 \(summary) 待提交变更，且不可恢复。")
                    }

                    let hasFilledInsert = tab.pendingInserts.contains { row in
                        row.contains { $0 != nil }
                    }
                    let canCommitPending = editCount > 0 || deleteCount > 0 || hasFilledInsert

                    Button {
                        Task { await appState.commitPendingEdits() }
                    } label: {
                        Label("提交修改 (\(summary))", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(
                                !canCommitPending
                                    ? Color.secondary.opacity(0.55)
                                    : (deleteCount > 0 ? Color.red : (insertCount > 0 && editCount == 0 ? Color.green : Color.orange))
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canCommitPending)
                    .help(canCommitPending ? "提交当前所有待保存修改 (⌘S)" : "请先为新增行填写至少一个字段值后再提交")
                }

                if mode == .table {
                    if tabHasPending || !tab.gridUndoStack.isEmpty || !tab.gridRedoStack.isEmpty {
                        Divider()
                            .frame(height: 14)
                    }
                    tablePaginationBar(tab: tab)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: mode == .table ? 34 : 30)
            .background(.bar)
        }
    }

    @ViewBuilder
    private func tablePaginationBar(tab: SQLWorkspaceTab) -> some View {
        let barFont = Font.system(size: 11.5, weight: .medium)
        let totalPages: Int? = tab.totalRowCount.map { max(1, Int(ceil(Double($0) / Double(max(1, tab.pageSize))))) }
        let atLastPage: Bool = {
            if let total = tab.totalRowCount {
                return Int64(tab.pageIndex + 1) * Int64(tab.pageSize) >= total
            }
            return (tab.result?.rows.count ?? 0) < tab.pageSize
        }()

        HStack(spacing: 4) {
            Button {
                Task { await appState.refreshCurrentTableData() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .font(barFont)
            .help("刷新当前表数据")

            Divider()
                .frame(height: 14)
                .padding(.horizontal, 2)

            Button {
                pageJumpInput = "\(tab.pageIndex + 1)"
                showPageJumpPopover.toggle()
            } label: {
                if let total = tab.totalRowCount, let totalPages {
                    Text("共 \(total) 行 · 第 \(tab.pageIndex + 1)/\(totalPages) 页")
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Text("第 \(tab.pageIndex + 1) 页")
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            .padding(.trailing, 4)
            .help("点击输入页码快速跳转")
            .popover(isPresented: $showPageJumpPopover, arrowEdge: .top) {
                HStack(spacing: 6) {
                    Text("跳转到第")
                        .font(.caption)
                    TextField("页码", text: $pageJumpInput)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 64)
                        .onSubmit {
                            if let p = Int(pageJumpInput.trimmingCharacters(in: .whitespaces)), p >= 1 {
                                showPageJumpPopover = false
                                Task { await appState.goToPage(p - 1) }
                            }
                        }
                    Text("页")
                        .font(.caption)
                    Button("跳转") {
                        if let p = Int(pageJumpInput.trimmingCharacters(in: .whitespaces)), p >= 1 {
                            showPageJumpPopover = false
                            Task { await appState.goToPage(p - 1) }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(10)
            }

            Button {
                Task { await appState.goToPage(0) }
            } label: {
                Image(systemName: "chevron.left.to.line")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .font(barFont)
            .disabled(tab.pageIndex == 0 || appState.runningQueriesByTab[tab.id] != nil)
            .help("首页")

            Button {
                Task { await appState.prevPage() }
            } label: {
                Image(systemName: "chevron.left")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .font(barFont)
            .disabled(tab.pageIndex == 0 || appState.runningQueriesByTab[tab.id] != nil)
            .help("上一页")

            Button {
                Task { await appState.nextPage() }
            } label: {
                Image(systemName: "chevron.right")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .font(barFont)
            .disabled(appState.runningQueriesByTab[tab.id] != nil || atLastPage)
            .help("下一页")

            if let totalPages, totalPages > 1 {
                Button {
                    Task { await appState.goToPage(totalPages - 1) }
                } label: {
                    Image(systemName: "chevron.right.to.line")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .font(barFont)
                .disabled(appState.runningQueriesByTab[tab.id] != nil || atLastPage)
                .help("末页（第 \(totalPages) 页）")
            }

            Picker("", selection: Binding(
                get: { tab.pageSize },
                set: { newSize in
                    Task { await appState.setPageSize(newSize) }
                }
            )) {
                Text("100条").tag(100)
                Text("500条").tag(500)
                Text("1000条").tag(1000)
                Text("2000条").tag(2000)
            }
            .frame(width: 82)
            .controlSize(.small)
            .font(barFont)
        }
    }

    @ViewBuilder
    private func pendingCommitSQLPreviewPopover(tab: SQLWorkspaceTab) -> some View {
        let plan = appState.buildPendingCommitStatements(for: tab)
        let joinedSQL = plan.statements.joined(separator: "\n")
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("待提交变更 SQL 预览", systemImage: "terminal")
                    .font(.headline)
                Spacer()
                Text("\(plan.statements.count) 条语句")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let err = plan.error {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else {
                ScrollView {
                    Text(joinedSQL.isEmpty ? "-- 无变更语句" : joinedSQL)
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(width: 520, height: 220)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.2)))
            }

            HStack {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(joinedSQL, forType: .string)
                    appState.statusMessage = "已复制待提交 SQL"
                } label: {
                    Label("复制全部 SQL", systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(joinedSQL.isEmpty)

                Spacer()

                Button("关闭") {
                    showPendingSQLPreview = false
                }
                .controlSize(.small)

                Button("立即提交") {
                    showPendingSQLPreview = false
                    Task { await appState.commitPendingEdits() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(plan.error != nil || plan.statements.isEmpty)
            }
        }
        .padding(14)
    }

    @ViewBuilder
    private func transposeRecordView(tab: SQLWorkspaceTab, result: QueryResultSet, isEditable: Bool) -> some View {
        let totalRows = result.rows.count
        let currentRow = min(max(0, tab.selectedRowIndex ?? 0), max(0, totalRows - 1))

        if totalRows == 0 {
            ContentUnavailableView(
                "暂无数据记录",
                systemImage: "rectangle.split.2x1",
                description: Text("当前结果集为空，无法展示转置表单。")
            )
        } else {
            let row = result.rows[currentRow]
            let srcRow = sourceRowIndex(forDisplayRow: currentRow)
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Text("单条记录转置视图")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("第 \(currentRow + 1) / \(totalRows) 行")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button {
                        if let idx = appState.tabIndex(for: tab.id), currentRow > 0 {
                            appState.sqlTabs[idx].selectedRowIndex = currentRow - 1
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(currentRow <= 0)

                    Button {
                        if let idx = appState.tabIndex(for: tab.id), currentRow + 1 < totalRows {
                            appState.sqlTabs[idx].selectedRowIndex = currentRow + 1
                        }
                    } label: {
                        Image(systemName: "chevron.right")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(currentRow + 1 >= totalRows)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))

                Divider()

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(result.columns.enumerated()), id: \.offset) { colIdx, colName in
                            if colName != "__dbx_ctid" && colName != "__dbx_rowid" && !tab.hiddenColumns.contains(colName) {
                                let coord = CellCoordinate(row: srcRow, col: colIdx)
                                let isDirty = tab.pendingEdits.keys.contains(coord)
                                let val: String? = isDirty
                                    ? (tab.pendingEdits[coord] ?? nil)
                                    : (colIdx < row.count ? row[colIdx] : nil)
                                let colType = colIdx < result.columnTypes.count ? result.columnTypes[colIdx] : ""

                                HStack(alignment: .top, spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(colName)
                                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(isDirty ? .orange : .primary)
                                        if !colType.isEmpty {
                                            Text(colType)
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                    .frame(width: 180, alignment: .leading)

                                    if isEditable {
                                        TextField(
                                            "NULL",
                                            text: Binding(
                                                get: { val ?? "" },
                                                set: { newVal in
                                                    appState.recordCellEdit(row: srcRow, col: colIdx, newValue: newVal)
                                                }
                                            )
                                        )
                                        .textFieldStyle(.roundedBorder)
                                        .font(.system(size: 12, design: .monospaced))

                                        Button {
                                            appState.recordCellEdit(row: srcRow, col: colIdx, newValue: nil)
                                        } label: {
                                            Text("NULL")
                                                .font(.caption2.monospaced())
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                        .disabled(val == nil)
                                    } else {
                                        Text(val ?? "NULL")
                                            .font(.system(size: 12, design: .monospaced))
                                            .foregroundStyle(val == nil ? .tertiary : .primary)
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 4)
                                Divider()
                            }
                        }
                    }
                    .padding(.vertical, 8)
                }
            }
        }
    }

    private func computeSelectionStats(result: QueryResultSet, rows: [Int], col selectedCol: Int?) -> SelectionStatsSummary? {
        guard !rows.isEmpty else { return nil }
        let validRows = rows.filter { $0 >= 0 && $0 < result.rows.count }
        guard !validRows.isEmpty else { return nil }

        // 优先统计用户点击的列；若只有 1 行且未点到列则不干扰显示
        let candidateCol: Int? = {
            if let col = selectedCol, col >= 0, col < result.columns.count, result.columns[col] != "__dbx_ctid" {
                return col
            }
            guard validRows.count > 1 else { return nil }
            for col in 0..<result.columns.count where result.columns[col] != "__dbx_ctid" {
                let colType = col < result.columnTypes.count ? result.columnTypes[col].lowercased() : ""
                let looksNumeric = colType.contains("int") || colType.contains("decimal")
                    || colType.contains("numeric") || colType.contains("float") || colType.contains("double")
                guard looksNumeric else { continue }
                let nums = validRows.compactMap { row -> Double? in
                    guard col < result.rows[row].count, let s = result.rows[row][col] else { return nil }
                    return Double(s)
                }
                if !nums.isEmpty { return col }
            }
            return nil
        }()

        guard let col = candidateCol else {
            return validRows.count > 1
                ? SelectionStatsSummary(
                    rowCount: validRows.count,
                    columnIndex: nil,
                    columnName: nil,
                    nonNullCount: 0,
                    nullCount: 0,
                    distinctCount: 0,
                    numericCount: 0,
                    sum: nil,
                    avg: nil,
                    median: nil,
                    min: nil,
                    max: nil
                )
                : nil
        }

        // Only show stats bar for multi-row selection, OR single row when popover is already open
        guard validRows.count > 1 else { return nil }

        var nonNullCount = 0
        var nullCount = 0
        var distinctValues = Set<String>()
        var decimalValues: [Decimal] = []

        for row in validRows {
            let val = col < result.rows[row].count ? result.rows[row][col] : nil
            if let val {
                nonNullCount += 1
                distinctValues.insert(val)
                let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, let dec = Decimal(string: trimmed) {
                    decimalValues.append(dec)
                }
            } else {
                nullCount += 1
            }
        }

        var sum: Double? = nil
        var avg: Double? = nil
        var median: Double? = nil
        var minVal: Double? = nil
        var maxVal: Double? = nil

        if !decimalValues.isEmpty {
            let s = decimalValues.reduce(Decimal(0), +)
            sum = NSDecimalNumber(decimal: s).doubleValue
            avg = NSDecimalNumber(decimal: s / Decimal(decimalValues.count)).doubleValue
            let sorted = decimalValues.sorted()
            minVal = NSDecimalNumber(decimal: sorted.first!).doubleValue
            maxVal = NSDecimalNumber(decimal: sorted.last!).doubleValue
            let mid = sorted.count / 2
            median = sorted.count.isMultiple(of: 2)
                ? NSDecimalNumber(decimal: (sorted[mid - 1] + sorted[mid]) / Decimal(2)).doubleValue
                : NSDecimalNumber(decimal: sorted[mid]).doubleValue
        }

        return SelectionStatsSummary(
            rowCount: validRows.count,
            columnIndex: col,
            columnName: result.columns[col],
            nonNullCount: nonNullCount,
            nullCount: nullCount,
            distinctCount: distinctValues.count,
            numericCount: decimalValues.count,
            sum: sum,
            avg: avg,
            median: median,
            min: minVal,
            max: maxVal
        )
    }

    @ViewBuilder
    private func resultHeaderBar(tab: SQLWorkspaceTab, currentResult: QueryResultSet?) -> some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    if tab.resultSets.count > 1 {
                        ForEach(Array(tab.resultSets.enumerated()), id: \.element.id) { idx, item in
                            let isActive = !tab.showingMessages && tab.activePinnedResultID == nil && idx == tab.activeResultIndex
                            Button {
                                appState.selectResultSet(index: idx)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: item.result.columns.isEmpty ? "checkmark.circle" : "tablecells")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(isActive ? Color.accentColor : .secondary)
                                    Text(item.title)
                                        .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                                    Text(
                                        item.result.columns.isEmpty
                                            ? "影响 \(item.result.affectedRows) 行"
                                            : "\(item.result.rows.count) 行"
                                    )
                                    .font(.system(size: 10.5).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 8)
                                .frame(height: 24)
                                .background(
                                    isActive ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 6)
                                )
                            }
                            .buttonStyle(.plain)
                            .help(item.sql)
                        }
                    } else if tab.result != nil {
                        let isActive = !tab.showingMessages && tab.activePinnedResultID == nil
                        Button {
                            appState.selectLiveResult(for: tab.id)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "tablecells")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(isActive ? Color.accentColor : .secondary)
                                Text("结果")
                                    .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                            }
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                            .background(
                                isActive ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    ForEach(tab.pinnedResults) { pin in
                        let isPinActive = !tab.showingMessages && tab.activePinnedResultID == pin.id
                        HStack(spacing: 4) {
                            Button {
                                appState.selectPinnedResult(id: pin.id, for: tab.id)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "pin.fill")
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(.orange)
                                    Text(pin.title)
                                        .font(.system(size: 11, weight: isPinActive ? .semibold : .medium))
                                        .lineLimit(1)
                                    Text("\(pin.result.rows.count) 行")
                                        .font(.system(size: 10).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            .help(pin.sql)

                            Button {
                                appState.unpinResult(id: pin.id, for: tab.id)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("取消固定此快照")
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(
                            isPinActive ? Color.orange.opacity(0.16) : Color.orange.opacity(0.07),
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                    }

                    if tab.tableName == nil {
                        let isMsgActive = tab.showingMessages
                        Button {
                            if let idx = appState.sqlTabs.firstIndex(where: { $0.id == tab.id }) {
                                appState.sqlTabs[idx].showingMessages = true
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "text.bubble")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(isMsgActive ? Color.accentColor : .secondary)
                                Text("消息")
                                    .font(.system(size: 11.5, weight: isMsgActive ? .semibold : .medium))
                                if !tab.executionLogs.isEmpty {
                                    Text("\(tab.executionLogs.count)")
                                        .font(.system(size: 10).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                            .background(
                                isMsgActive ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !tab.showingMessages, tab.activePinnedResultID != nil {
                Label("只读快照", systemImage: "pin.fill")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.12), in: Capsule())
            }

            if !tab.showingMessages, tab.tableName == nil, tab.activePinnedResultID == nil, let inferredTable = tab.inferredTableName, appState.canEditCurrentGrid {
                Label("可编辑: \(inferredTable)", systemImage: "pencil.circle.fill")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.green)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.green.opacity(0.10), in: Capsule())
                    .help("单表查询且包含主键，单击单元格可直接编辑并提交回表 \(inferredTable)")
            }

            if !tab.showingMessages, let currentResult, ExplainPlanSheet.looksLikeExplainResult(currentResult) {
                Button {
                    explainPlanRequest = ExplainPlanRequest(
                        result: currentResult,
                        isPostgreSQL: appState.isPostgreSQL(connectionID: tab.connectionID)
                    )
                } label: {
                    Label("可视化解读", systemImage: "bolt.horizontal.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .help("打开可视化 EXPLAIN 执行计划分析")
            }

            if !tab.showingMessages, let currentResult, currentResult.truncated {
                Label("已截断（仅显示前 \(currentResult.rows.count) 行）", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.12), in: Capsule())
                    .help("查询结果超过单次显示上限，已被截断。如需完整数据请缩小查询范围或使用导出功能。")
            }

            if !tab.showingMessages, let currentResult, let stats = cachedSelectionStats {
                Button {
                    showSelectionStatsPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "sum")
                            .font(.system(size: 10))
                            .foregroundStyle(Color.accentColor)
                        Text(stats.compactText)
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("点击查看完整选中统计或切换统计列")
                .popover(isPresented: $showSelectionStatsPopover, arrowEdge: .bottom) {
                    SelectionStatsDetailPopover(
                        stats: stats,
                        result: currentResult,
                        selectedRows: selectedGridRows,
                        onSelectColumn: { newColIdx in
                            selectedGridCol = newColIdx
                            cachedSelectionStats = computeSelectionStats(result: currentResult, rows: selectedGridRows, col: newColIdx)
                        },
                        onCopy: { text, label in
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                            appState.statusMessage = "已复制\(label)：\(text)"
                        }
                    )
                }
            }

            if !tab.showingMessages, appState.isCurrentGridKeyless {
                Label("无主键兜底编辑", systemImage: "info.circle")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.10), in: Capsule())
                    .help(
                        appState.isPostgreSQL(connectionID: tab.connectionID)
                            ? "无主键表：已自动启用 PostgreSQL ctid 精准定位行更新/删除"
                            : "无主键表：已自动启用全列原值匹配 + LIMIT 1 兜底更新/删除"
                    )
            }

            Spacer(minLength: 4)

            if !tab.showingMessages, let currentResult {
                let allUserColumns = currentResult.columns.filter { $0 != "__dbx_ctid" }
                if !allUserColumns.isEmpty {
                    if tab.activePinnedResultID == nil {
                        Button {
                            appState.pinCurrentResult(for: tab.id)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "pin")
                                    .font(.system(size: 10.5))
                                Text("固定")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .frame(height: 23)
                            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .help("将当前查询结果固定为快照，后续重新执行 SQL 不会覆盖它，可用于结果对比")
                    }

                    Button {
                        openResultDiffSheet(tab: tab, currentResult: currentResult)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.left.arrow.right.square")
                                .font(.system(size: 10.5))
                            Text("对比")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .frame(height: 23)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("对比两个结果集（如当前结果 vs 固定快照），或对比选中的两行记录")
                }

                if !currentResult.rows.isEmpty && !allUserColumns.isEmpty {
                    Button {
                        showChartSheet = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chart.bar.xaxis")
                                .font(.system(size: 10.5))
                            Text("图表")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .frame(height: 23)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("使用 Swift Charts 将查询结果可视化并导出图片")
                }

                let hiddenCount = tab.hiddenColumns.intersection(Set(allUserColumns)).count
                let pinnedCount = tab.pinnedColumns.filter { allUserColumns.contains($0) && !tab.hiddenColumns.contains($0) }.count

                // 列管理弹窗（隐藏/显示、左侧固定）
                Button {
                    showColumnManagerPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "rectangle.split.3x1")
                            .font(.system(size: 10.5))
                        Text(hiddenCount > 0 ? "列 (-\(hiddenCount))" : (pinnedCount > 0 ? "列 (📌\(pinnedCount))" : "列"))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(hiddenCount > 0 || pinnedCount > 0 ? Color.accentColor : .secondary)
                    .padding(.horizontal, 7)
                    .frame(height: 23)
                    .background(
                        (hiddenCount > 0 || pinnedCount > 0 ? Color.accentColor.opacity(0.12) : Color(nsColor: .textBackgroundColor)),
                        in: RoundedRectangle(cornerRadius: 6)
                    )
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("管理列显示/隐藏与左侧固定")
                .popover(isPresented: $showColumnManagerPopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("列显示与固定 (\(allUserColumns.count - hiddenCount)/\(allUserColumns.count))")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            if hiddenCount > 0 || pinnedCount > 0 {
                                Button("重置") {
                                    appState.resetColumnLayout()
                                    refreshFilteredGridCache()
                                }
                                .buttonStyle(.borderless)
                                .font(.caption)
                            }
                        }
                        Divider()
                        ScrollView {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(allUserColumns, id: \.self) { colName in
                                    let isVisible = !tab.hiddenColumns.contains(colName)
                                    let isPinned = tab.pinnedColumns.contains(colName)
                                    HStack(spacing: 8) {
                                        Button {
                                            appState.toggleColumnVisibility(colName)
                                            refreshFilteredGridCache()
                                        } label: {
                                            Image(systemName: isVisible ? "checkmark.square.fill" : "square")
                                                .foregroundStyle(isVisible ? Color.accentColor : .secondary)
                                        }
                                        .buttonStyle(.plain)

                                        Text(colName)
                                            .font(.system(size: 12, design: .monospaced))
                                            .foregroundStyle(isVisible ? .primary : .tertiary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)

                                        Spacer()

                                        Button {
                                            appState.togglePinColumn(colName)
                                        } label: {
                                            Image(systemName: isPinned ? "pin.fill" : "pin")
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(isPinned ? Color.accentColor : .secondary)
                                                .frame(width: 20, height: 20)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .help(isPinned ? "取消固定" : "固定到左侧")
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                            .padding(.trailing, 14)
                        }
                        .frame(maxHeight: 260)

                        Divider()

                        HStack(spacing: 8) {
                            Text("行高密度")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Picker("", selection: Binding(
                                get: { appState.preferences.gridDensity },
                                set: { newVal in
                                    appState.preferences.gridDensity = newVal
                                    appState.persistPreferences()
                                }
                            )) {
                                ForEach(GridDensity.allCases) { density in
                                    Text(density.title).tag(density)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .controlSize(.small)
                            .frame(width: 156)
                        }
                    }
                    .padding(12)
                    .frame(width: 280)
                }

                // 结果集 Cmd+F 搜索条（高亮跳转 + 区分大小写 + 仅显示匹配行切换）
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10.5))
                        .foregroundStyle(isResultSearchFocused ? Color.accentColor : .secondary)

                    TextField("搜索结果集 (⇧⌘F)…", text: $resultSearchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5))
                        .focused($isResultSearchFocused)
                        .onSubmit {
                            stepResultSearchMatch(delta: 1)
                        }

                    if !resultSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(
                            resultSearchMatches.isEmpty
                                ? "0/0"
                                : "\(resultSearchMatchIndex + 1)/\(resultSearchMatches.count)"
                        )
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(resultSearchMatches.isEmpty ? Color.orange : Color.secondary)

                        Button {
                            stepResultSearchMatch(delta: -1)
                        } label: {
                            Image(systemName: "chevron.up")
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .disabled(resultSearchMatches.isEmpty)
                        .help("上一个匹配")

                        Button {
                            stepResultSearchMatch(delta: 1)
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .disabled(resultSearchMatches.isEmpty)
                        .help("下一个匹配 (Enter)")
                    }

                    Button {
                        resultSearchCaseSensitive.toggle()
                    } label: {
                        Text("Aa")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(resultSearchCaseSensitive ? Color.accentColor : .secondary)
                            .padding(.horizontal, 3)
                            .padding(.vertical, 1)
                            .background(
                                resultSearchCaseSensitive ? Color.accentColor.opacity(0.15) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 3)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("区分大小写")

                    Button {
                        resultSearchFilterRowsOnly.toggle()
                    } label: {
                        Image(systemName: resultSearchFilterRowsOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                            .font(.system(size: 11))
                            .foregroundStyle(resultSearchFilterRowsOnly ? Color.accentColor : .secondary)
                    }
                    .buttonStyle(.plain)
                    .help(resultSearchFilterRowsOnly ? "当前：仅显示匹配行（点击切回高亮跳转）" : "当前：高亮并跳转（点击切换仅显示匹配行）")

                    if !resultSearchText.isEmpty {
                        Button {
                            resultSearchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .frame(minWidth: 230, maxWidth: 320, minHeight: 23, maxHeight: 23)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(isResultSearchFocused ? Color.accentColor.opacity(0.7) : Color.secondary.opacity(0.25), lineWidth: 1)
                )
            } else if tab.showingMessages, !tab.executionLogs.isEmpty {
                Button("清空日志") {
                    appState.clearExecutionLogs()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .font(.system(size: 11))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.bar)
    }

    @ViewBuilder
    private func executionLogsView(tab: SQLWorkspaceTab) -> some View {
        if tab.executionLogs.isEmpty {
            ContentUnavailableView(
                "暂无执行消息",
                systemImage: "text.bubble",
                description: Text("执行 SQL 语句后，这里会记录每条语句的耗时、影响行数与详细消息。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(tab.executionLogs.reversed()) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Image(systemName: entry.succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(entry.succeeded ? .green : .red)
                                Text(entry.timestamp, style: .time)
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text(entry.message)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(entry.succeeded ? Color.primary : Color.red)
                                Spacer()
                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString("\(entry.sql)\n-- \(entry.message)", forType: .string)
                                    appState.statusMessage = "已复制日志"
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("复制 SQL 与日志")
                            }
                            Text(entry.sql)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                                .textSelection(.enabled)
                        }
                        .padding(10)
                        .background(
                            entry.succeeded ? Color(nsColor: .controlBackgroundColor).opacity(0.6) : Color.red.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 7)
                        )
                    }
                }
                .padding(12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func tableModeStrip(tab: SQLWorkspaceTab) -> some View {
        let barFont = Font.system(size: 11.5, weight: .medium)
        return HStack(spacing: 8) {
            Picker("", selection: Binding(
                get: { tab.viewMode },
                set: { newMode in
                    Task { await appState.switchTableViewMode(newMode) }
                }
            )) {
                ForEach(TableTabMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .font(barFont)
            .fixedSize()

            if tab.viewMode == .data {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    TextField(
                        "快速 WHERE 筛选（例如 status = 1）",
                        text: Binding(
                            get: { appState.sqlTabs.first(where: { $0.id == tab.id })?.filterWhere ?? "" },
                            set: { val in
                                if let idx = appState.tabIndex(for: tab.id) {
                                    appState.sqlTabs[idx].filterWhere = val
                                }
                            }
                        )
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5, design: .monospaced))
                    .onSubmit {
                        Task { await appState.applyTableFilter(tab.filterWhere) }
                    }
                }
                .padding(.horizontal, 8)
                .frame(maxWidth: 300, minHeight: 25, maxHeight: 25)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))

                let activeRuleCount = tab.filterRules.filter(\.isEnabled).count
                Button {
                    if let idx = appState.tabIndex(for: tab.id) {
                        appState.sqlTabs[idx].showVisualFilterBar.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: tab.showVisualFilterBar ? "slider.horizontal.3" : "line.3.horizontal.decrease")
                        Text(activeRuleCount > 0 ? "筛选 (\(activeRuleCount))" : "可视化筛选")
                    }
                }
                .buttonStyle(.bordered)
                .tint(tab.showVisualFilterBar || activeRuleCount > 0 ? Color.accentColor : nil)
                .controlSize(.small)
                .font(barFont)
                .help("展开/收起可视化多条件 WHERE 筛选栏")

                Spacer()

                if let conn = appState.profile(for: tab.connectionID),
                   let db = tab.database,
                   let tbl = tab.tableName {
                    Button {
                        Task {
                            await appState.openEditTableDesigner(
                                connection: conn,
                                database: db,
                                schema: tab.schema,
                                tableName: tbl
                            )
                        }
                    } label: {
                        Label("设计表", systemImage: "pencil.and.list.clipboard")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .font(barFont)
                }

                let isFilteringRowsBar = resultSearchFilterRowsOnly && !resultSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let barCanEdit = appState.canEditGrid(for: tab)
                Menu {
                    Button {
                        appState.appendEmptyDraftRow()
                    } label: {
                        Label("表格底部新增空白行", systemImage: "tablecells.badge.ellipsis")
                    }
                    .disabled(!barCanEdit || isFilteringRowsBar)

                    Button {
                        if let sel = tab.selectedRowIndex {
                            appState.duplicateRowsAsDraft(at: [sourceRowIndex(forDisplayRow: sel)])
                        }
                    } label: {
                        Label("复制选中行为新行（克隆到底部）", systemImage: "doc.on.doc")
                    }
                    .disabled(
                        !barCanEdit
                        || isFilteringRowsBar
                        || tab.selectedRowIndex == nil
                        || (tab.selectedRowIndex ?? -1) >= (activeDisplayResult?.rows.count ?? 0)
                    )

                    Divider()

                    Button {
                        appState.showInsertRowSheet = true
                    } label: {
                        Label("表单弹窗新增…", systemImage: "plus.square.on.square")
                    }
                } label: {
                    Label("新增行", systemImage: "plus")
                } primaryAction: {
                    if !barCanEdit || isFilteringRowsBar {
                        appState.showInsertRowSheet = true
                    } else {
                        appState.appendEmptyDraftRow()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .font(barFont)
                .fixedSize()
                .help(isFilteringRowsBar ? "当前处于「仅显示筛选行」，点击将打开表单弹窗新增，点击箭头展开更多方式" : "在表格底部新增空白草稿行（支持双击填值，统一事务提交），点击箭头展开更多方式")
            } else {
                Spacer()
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(.bar)
    }

    private func openResultDiffSheet(tab: SQLWorkspaceTab, currentResult: QueryResultSet) {
        var sources: [ResultDiffSource] = []
        if tab.resultSets.count > 1 {
            for item in tab.resultSets where !item.result.columns.isEmpty {
                sources.append(ResultDiffSource(
                    id: "rs::\(item.id.uuidString)",
                    title: "\(item.title) (\(item.result.rows.count) 行)",
                    result: item.result
                ))
            }
        } else if let live = tab.result, !live.columns.isEmpty {
            sources.append(ResultDiffSource(
                id: "live",
                title: "当前结果 (\(live.rows.count) 行)",
                result: live
            ))
        }
        for pin in tab.pinnedResults {
            sources.append(ResultDiffSource(
                id: "pin::\(pin.id.uuidString)",
                title: "\(pin.title) (\(pin.result.rows.count) 行)",
                result: pin.result
            ))
        }
        // 跨标签页对比：收集其它已打开 SQL 标签页的结果集
        for otherTab in appState.sqlTabs where otherTab.id != tab.id {
            if let otherRes = otherTab.result, !otherRes.columns.isEmpty {
                sources.append(ResultDiffSource(
                    id: "tab::\(otherTab.id.uuidString)",
                    title: "[标签页] \(otherTab.title) (\(otherRes.rows.count) 行)",
                    result: otherRes
                ))
            }
        }
        if sources.isEmpty {
            sources.append(ResultDiffSource(
                id: "active",
                title: "当前结果 (\(currentResult.rows.count) 行)",
                result: currentResult
            ))
        }

        let sortedSelected = selectedGridRows.sorted()
        let hasTwoSelectedRows = sortedSelected.count >= 2
        let rowA = hasTwoSelectedRows ? sourceRowIndex(forDisplayRow: sortedSelected[0]) : 0
        let rowB = hasTwoSelectedRows
            ? sourceRowIndex(forDisplayRow: sortedSelected[1])
            : min(1, max(0, currentResult.rows.count - 1))

        let initialMode: ResultDiffMode = (hasTwoSelectedRows || sources.count < 2) ? .twoRows : .resultSets
        let leftID: String
        let rightID: String
        if let lastPin = tab.pinnedResults.last, sources.count >= 2 {
            leftID = "pin::\(lastPin.id.uuidString)"
            rightID = sources.first?.id ?? leftID
        } else {
            leftID = sources.first?.id ?? "active"
            rightID = sources.count >= 2 ? sources[1].id : leftID
        }

        resultDiffRequest = ResultDiffRequest(
            sources: sources,
            initialMode: initialMode,
            initialLeftID: leftID,
            initialRightID: rightID,
            initialRowA: rowA,
            initialRowB: rowB,
            engine: appState.engine(for: tab.connectionID)
        )
    }

}

private struct SQLResultStatusLabel: View {
    let appState: AppState
    let tabHasError: Bool

    var body: some View {
        HStack(spacing: 8) {
            if appState.isBusy {
                ProgressView()
                    .controlSize(.small)
            }
            let hasError = tabHasError || (appState.errorMessage?.isEmpty == false)
            Text(appState.statusMessage)
                .font(.caption.monospacedDigit().weight(hasError ? .semibold : .regular))
                .foregroundStyle(hasError ? Color.red : Color.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

struct SelectionStatsSummary: Equatable {
    let rowCount: Int
    let columnIndex: Int?
    let columnName: String?
    let nonNullCount: Int
    let nullCount: Int
    let distinctCount: Int
    let numericCount: Int
    let sum: Double?
    let avg: Double?
    let median: Double?
    let min: Double?
    let max: Double?

    static func format(_ v: Double) -> String {
        if v.truncatingRemainder(dividingBy: 1) == 0 && abs(v) < 1e12 {
            return String(format: "%.0f", v)
        }
        return String(format: "%.2f", v)
    }

    var compactText: String {
        guard let columnName else {
            return "已选 \(rowCount) 行"
        }
        if let sum, let avg, let min, let max {
            return "已选 \(rowCount) 行 · \(columnName): 非空 \(nonNullCount) · 合计 \(Self.format(sum)) · 均值 \(Self.format(avg)) · [\(Self.format(min)), \(Self.format(max))]"
        }
        return "已选 \(rowCount) 行 · \(columnName): 非空 \(nonNullCount) · 去重 \(distinctCount) · NULL \(nullCount)"
    }
}

private struct SelectionStatsDetailPopover: View {
    let stats: SelectionStatsSummary
    let result: QueryResultSet
    let selectedRows: [Int]
    let onSelectColumn: (Int) -> Void
    let onCopy: (String, String) -> Void

    private var userColumns: [(index: Int, name: String)] {
        result.columns.enumerated().compactMap { idx, name in
            name == "__dbx_ctid" ? nil : (idx, name)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("选中统计", systemImage: "sum")
                    .font(.callout.weight(.semibold))
                Spacer()
                if !userColumns.isEmpty {
                    Picker("", selection: Binding(
                        get: { stats.columnIndex ?? userColumns[0].index },
                        set: { onSelectColumn($0) }
                    )) {
                        ForEach(userColumns, id: \.index) { col in
                            Text(col.name).tag(col.index)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(maxWidth: 140)
                }
            }

            Divider()

            VStack(spacing: 6) {
                statRow("选中行数 (Count)", value: "\(stats.rowCount)")
                if stats.columnName != nil {
                    statRow("非空数 (Non-Null)", value: "\(stats.nonNullCount)")
                    statRow("空值数 (NULL)", value: "\(stats.nullCount)")
                    statRow("唯一值 (Distinct)", value: "\(stats.distinctCount)")
                }
                if let sum = stats.sum, let avg = stats.avg, let min = stats.min, let max = stats.max {
                    Divider()
                    statRow("合计 (Sum)", value: SelectionStatsSummary.format(sum))
                    statRow("均值 (Avg)", value: SelectionStatsSummary.format(avg))
                    if let median = stats.median {
                        statRow("中位数 (Median)", value: SelectionStatsSummary.format(median))
                    }
                    statRow("最小值 (Min)", value: SelectionStatsSummary.format(min))
                    statRow("最大值 (Max)", value: SelectionStatsSummary.format(max))
                }
            }

            Divider()

            HStack {
                Spacer()
                Button {
                    onCopy(stats.compactText, "统计摘要")
                } label: {
                    Label("复制全部摘要", systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(width: 280)
    }

    private func statRow(_ label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.caption.monospacedDigit().weight(.medium))
            Button {
                onCopy(value, label)
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help("复制 \(label)")
        }
    }
}
