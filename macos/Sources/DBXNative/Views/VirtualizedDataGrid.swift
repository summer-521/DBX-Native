import AppKit
import SwiftUI

/// High-performance virtualized dynamic-column `NSTableView` with `#` row numbers,
/// multi-row selection, column header sorting, inline cell editing, and separated cell/row context menus.
struct VirtualizedDataGrid: NSViewRepresentable {
    let result: QueryResultSet
    let pendingEdits: [CellCoordinate: String?]
    var pendingInserts: [[String?]] = []
    let isEditable: Bool
    var isPostgreSQL: Bool = false
    let tableName: String?
    let sortColumn: String?
    let sortAscending: Bool
    var searchQuery: String = ""
    var searchCaseSensitive: Bool = false
    var activeSearchMatch: CellCoordinate? = nil
    var hiddenColumns: Set<String> = []
    var pinnedColumns: [String] = []
    @Binding var selectedRowIndex: Int?
    var onCellEdited: (Int, Int, String?) -> Void
    var onDeleteRows: ([Int]) -> Void
    var onGenerateSQL: (GeneratedSQLKind, [Int]) -> Void
    var onSortColumn: ((String) -> Void)?
    var onInspectCell: ((Int, Int, String, String, String?) -> Void)? = nil
    var onSelectionChanged: (([Int], Int?) -> Void)? = nil
    var onTogglePinColumn: ((String) -> Void)? = nil
    var onHideColumn: ((String) -> Void)? = nil
    var onDuplicateRowsAsDraft: (([Int]) -> Void)? = nil
    var onRemoveDraftRows: (([Int]) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        let tableView = NSTableView()
        tableView.style = .plain
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.usesAutomaticRowHeights = false
        tableView.gridStyleMask = [.solidVerticalGridLineMask, .solidHorizontalGridLineMask]
        tableView.rowHeight = 24
        tableView.intercellSpacing = NSSize(width: 8, height: 2)
        tableView.allowsColumnReordering = true
        tableView.allowsColumnResizing = true
        tableView.allowsMultipleSelection = true
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.delegate = context.coordinator
        tableView.dataSource = context.coordinator
        tableView.target = context.coordinator
        tableView.doubleAction = #selector(Coordinator.handleDoubleClick(_:))

        let menu = NSMenu()
        menu.delegate = context.coordinator
        tableView.menu = menu
        context.coordinator.tableView = tableView

        scrollView.documentView = tableView
        context.coordinator.rebuildColumns(for: tableView, result: result)
        context.coordinator.syncSortIndicators(on: tableView)
        context.coordinator.lastResultID = result.id
        context.coordinator.lastPendingEdits = pendingEdits
        context.coordinator.lastPendingInserts = pendingInserts
        context.coordinator.lastSearchQuery = searchQuery
        context.coordinator.lastSearchCaseSensitive = searchCaseSensitive
        context.coordinator.lastActiveSearchMatch = activeSearchMatch
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let tableView = scrollView.documentView as? NSTableView else { return }
        let coordinator = context.coordinator
        coordinator.parent = self

        let totalRows = result.rows.count + pendingInserts.count
        let resultChanged = coordinator.lastResultID != result.id
        let editsChanged = coordinator.lastPendingEdits != pendingEdits
        let insertsChanged = coordinator.lastPendingInserts != pendingInserts
        let columnLayoutChanged = coordinator.lastHiddenColumns != hiddenColumns
            || coordinator.lastPinnedColumns != pinnedColumns
        let searchChanged = coordinator.lastSearchQuery != searchQuery
            || coordinator.lastSearchCaseSensitive != searchCaseSensitive
            || coordinator.lastActiveSearchMatch != activeSearchMatch

        if resultChanged || columnLayoutChanged {
            if coordinator.lastColumns != result.columns
                || coordinator.lastColumnTypes != result.columnTypes
                || columnLayoutChanged
            {
                coordinator.rebuildColumns(for: tableView, result: result)
            } else {
                coordinator.updateRowNumberColumnWidth(for: tableView, rowCount: totalRows)
            }
            coordinator.lastResultID = result.id
            coordinator.lastPendingEdits = pendingEdits
            coordinator.lastPendingInserts = pendingInserts
            coordinator.lastSearchQuery = searchQuery
            coordinator.lastSearchCaseSensitive = searchCaseSensitive
            coordinator.lastActiveSearchMatch = activeSearchMatch
            tableView.reloadData()
        } else if insertsChanged && (tableView.editedRow == -1 || pendingInserts.count != coordinator.lastPendingInserts.count) {
            let prevInsertCount = coordinator.lastPendingInserts.count
            coordinator.lastPendingInserts = pendingInserts
            coordinator.lastPendingEdits = pendingEdits
            coordinator.updateRowNumberColumnWidth(for: tableView, rowCount: totalRows)
            tableView.reloadData()
            if pendingInserts.count > prevInsertCount && totalRows > 0 {
                let targetRow = totalRows - 1
                tableView.layoutSubtreeIfNeeded()
                tableView.scrollRowToVisible(targetRow)
                DispatchQueue.main.async {
                    guard targetRow < tableView.numberOfRows else { return }
                    tableView.scrollRowToVisible(targetRow)
                }
            }
        } else if editsChanged && tableView.editedRow == -1 {
            let changedCoords = Set(coordinator.lastPendingEdits.keys).symmetricDifference(pendingEdits.keys)
                .union(pendingEdits.keys.filter { coordinator.lastPendingEdits[$0] != pendingEdits[$0] })
            coordinator.lastPendingEdits = pendingEdits

            if !changedCoords.isEmpty && changedCoords.count <= 20 {
                let rows = IndexSet(changedCoords.map(\.row))
                let cols = IndexSet(changedCoords.compactMap { coordinator.tableColumnIndex(forDataCol: $0.col, in: tableView) })
                if !cols.isEmpty {
                    tableView.reloadData(forRowIndexes: rows, columnIndexes: cols)
                }
            } else {
                tableView.reloadData()
            }
        } else if searchChanged && tableView.editedRow == -1 {
            coordinator.lastSearchQuery = searchQuery
            coordinator.lastSearchCaseSensitive = searchCaseSensitive
            let prevMatch = coordinator.lastActiveSearchMatch
            coordinator.lastActiveSearchMatch = activeSearchMatch
            tableView.reloadData()
            if let match = activeSearchMatch, match != prevMatch,
               match.row >= 0, match.row < result.rows.count
            {
                tableView.scrollRowToVisible(match.row)
                if let visualCol = coordinator.tableColumnIndex(forDataCol: match.col, in: tableView) {
                    tableView.scrollColumnToVisible(visualCol)
                }
            }
        }

        coordinator.syncSortIndicatorsIfNeeded(on: tableView)

        if let row = selectedRowIndex, row >= 0, row < totalRows {
            if tableView.selectedRowIndexes.count <= 1 && tableView.selectedRow != row {
                tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
        } else if selectedRowIndex == nil && !tableView.selectedRowIndexes.isEmpty {
            tableView.deselectAll(nil)
        }
    }

    private final class EditableGridTextField: NSTextField {
        var rowIndex: Int = -1
        var colIndex: Int = -1
        var wasNullBeforeEdit: Bool = false
    }

    /// Zero-Auto-Layout cell view for 120fps scrolling on wide tables (50+ columns).
    private final class FastGridCellView: NSTableCellView {
        var leadingInset: CGFloat = 4
        var trailingInset: CGFloat = 4

        override func layout() {
            super.layout()
            guard let tf = textField else { return }
            let h: CGFloat = 17
            let y = floor((bounds.height - h) / 2.0)
            let w = max(0, bounds.width - leadingInset - trailingInset)
            tf.frame = NSRect(x: leadingInset, y: y, width: w, height: h)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSMenuDelegate {
        private static let regularFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        private static let semiboldFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .semibold)
        private static let rowNumberFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        private static let nullFont: NSFont = {
            let descriptor = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
                .fontDescriptor
                .withSymbolicTraits(.italic)
            return NSFont(descriptor: descriptor, size: 12) ?? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        }()
        private static let dirtyBgColor = NSColor.systemOrange.withAlphaComponent(0.16)
        private static let draftInsertBgColor = NSColor.systemGreen.withAlphaComponent(0.14)
        private static let searchMatchBgColor = NSColor.systemYellow.withAlphaComponent(0.24)
        private static let activeSearchMatchBgColor = NSColor.systemOrange.withAlphaComponent(0.42)
        private static let internalCTIDColumn = "__dbx_ctid"
        private static let cellIdentifier = NSUserInterfaceItemIdentifier("DataGridCell")
        private static let rowNumberCellIdentifier = NSUserInterfaceItemIdentifier("RowNumberCell")
        private static let rowNumberColumnID = NSUserInterfaceItemIdentifier("row_number")
        private static let sortAscImage = NSImage(systemSymbolName: "chevron.up", accessibilityDescription: "Ascending")
        private static let sortDescImage = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "Descending")

        var parent: VirtualizedDataGrid
        var lastColumns: [String] = []
        var lastColumnTypes: [String] = []
        var lastHiddenColumns: Set<String> = []
        var lastPinnedColumns: [String] = []
        var lastResultID: UUID?
        var lastPendingEdits: [CellCoordinate: String?] = [:]
        var lastPendingInserts: [[String?]] = []
        var lastSearchQuery: String = ""
        var lastSearchCaseSensitive: Bool = false
        var lastActiveSearchMatch: CellCoordinate? = nil
        var lastSortColumn: String? = nil
        var lastSortAscending: Bool = true
        weak var tableView: NSTableView?

        init(_ parent: VirtualizedDataGrid) {
            self.parent = parent
        }

        private func dataColIndex(for tableColumn: NSTableColumn) -> Int? {
            let raw = tableColumn.identifier.rawValue
            guard raw.hasPrefix("col_") else { return nil }
            return Int(raw.dropFirst(4))
        }

        func tableColumnIndex(forDataCol dataCol: Int, in tableView: NSTableView) -> Int? {
            let targetID = "col_\(dataCol)"
            return tableView.tableColumns.firstIndex { $0.identifier.rawValue == targetID }
        }

        private func visibleDataColumnIndices() -> [Int] {
            guard let tableView else {
                return parent.result.columns.indices.filter { idx in
                    let name = parent.result.columns[idx]
                    return name != Self.internalCTIDColumn && !parent.hiddenColumns.contains(name)
                }
            }
            return tableView.tableColumns.compactMap { dataColIndex(for: $0) }
                .filter { $0 >= 0 && $0 < parent.result.columns.count && parent.result.columns[$0] != Self.internalCTIDColumn }
        }

        private func rowNumberWidth(for rowCount: Int) -> CGFloat {
            max(44, CGFloat(String(max(1, rowCount)).count * 9 + 24))
        }

        func updateRowNumberColumnWidth(for tableView: NSTableView, rowCount: Int) {
            guard let numCol = tableView.tableColumns.first(where: { $0.identifier == Self.rowNumberColumnID }) else { return }
            numCol.width = rowNumberWidth(for: rowCount)
        }

        func rebuildColumns(for tableView: NSTableView, result: QueryResultSet) {
            for col in tableView.tableColumns {
                tableView.removeTableColumn(col)
            }

            let numCol = NSTableColumn(identifier: Self.rowNumberColumnID)
            numCol.title = "#"
            numCol.headerCell.alignment = .right
            numCol.width = rowNumberWidth(for: result.rows.count)
            numCol.minWidth = 40
            numCol.maxWidth = 100
            numCol.resizingMask = [.userResizingMask]
            tableView.addTableColumn(numCol)

            let pinnedSet = Set(parent.pinnedColumns)
            var orderedIndices: [Int] = []
            // 1. 固定列优先排在序号列右侧
            for pinnedName in parent.pinnedColumns {
                if pinnedName != Self.internalCTIDColumn,
                   !parent.hiddenColumns.contains(pinnedName),
                   let idx = result.columns.firstIndex(of: pinnedName)
                {
                    orderedIndices.append(idx)
                }
            }
            // 2. 其余可见列按原始顺序排列
            for (idx, name) in result.columns.enumerated() {
                if name == Self.internalCTIDColumn || parent.hiddenColumns.contains(name) || pinnedSet.contains(name) {
                    continue
                }
                orderedIndices.append(idx)
            }

            for idx in orderedIndices {
                let name = result.columns[idx]
                let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("col_\(idx)"))
                let typeLabel = idx < result.columnTypes.count ? " (\(result.columnTypes[idx]))" : ""
                let pinPrefix = pinnedSet.contains(name) ? "📌 " : ""
                col.title = pinPrefix + name + typeLabel
                col.width = max(120, min(260, CGFloat(name.count * 10 + 70)))
                col.minWidth = 70
                col.resizingMask = [.userResizingMask]
                tableView.addTableColumn(col)
            }
            lastColumns = result.columns
            lastColumnTypes = result.columnTypes
            lastHiddenColumns = parent.hiddenColumns
            lastPinnedColumns = parent.pinnedColumns
            lastSortColumn = nil
        }

        func syncSortIndicatorsIfNeeded(on tableView: NSTableView) {
            if lastSortColumn == parent.sortColumn && lastSortAscending == parent.sortAscending {
                return
            }
            syncSortIndicators(on: tableView)
        }

        func syncSortIndicators(on tableView: NSTableView) {
            lastSortColumn = parent.sortColumn
            lastSortAscending = parent.sortAscending
            for tableColumn in tableView.tableColumns {
                if let idx = dataColIndex(for: tableColumn),
                   let sortCol = parent.sortColumn,
                   idx < parent.result.columns.count,
                   parent.result.columns[idx] == sortCol {
                    let img = parent.sortAscending ? Self.sortAscImage : Self.sortDescImage
                    tableView.setIndicatorImage(img, in: tableColumn)
                } else {
                    tableView.setIndicatorImage(nil, in: tableColumn)
                }
            }
        }

        func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
            guard let onSort = parent.onSortColumn,
                  let idx = dataColIndex(for: tableColumn),
                  idx < parent.result.columns.count
            else { return }
            onSort(parent.result.columns[idx])
        }

        private var totalRowCount: Int {
            parent.result.rows.count + parent.pendingInserts.count
        }

        private func isDraftRow(_ row: Int) -> Bool {
            row >= parent.result.rows.count && row < totalRowCount
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            totalRowCount
        }

        private func effectiveValue(row: Int, col: Int) -> String? {
            if isDraftRow(row) {
                let draftIdx = row - parent.result.rows.count
                guard draftIdx >= 0, draftIdx < parent.pendingInserts.count,
                      col >= 0, col < parent.pendingInserts[draftIdx].count
                else { return nil }
                return parent.pendingInserts[draftIdx][col]
            }
            let coord = CellCoordinate(row: row, col: col)
            if parent.pendingEdits.keys.contains(coord) {
                return parent.pendingEdits[coord] ?? nil
            }
            guard row >= 0, row < parent.result.rows.count, col >= 0, col < parent.result.rows[row].count else { return nil }
            return parent.result.rows[row][col]
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, row >= 0, row < totalRowCount else {
                return nil
            }

            let draft = isDraftRow(row)

            if tableColumn.identifier == Self.rowNumberColumnID {
                let cell: FastGridCellView
                let label: NSTextField
                if let reused = tableView.makeView(withIdentifier: Self.rowNumberCellIdentifier, owner: self) as? FastGridCellView,
                   let tf = reused.textField {
                    cell = reused
                    label = tf
                } else {
                    cell = FastGridCellView()
                    cell.identifier = Self.rowNumberCellIdentifier
                    cell.leadingInset = 4
                    cell.trailingInset = 6
                    let tf = NSTextField(labelWithString: "")
                    tf.font = Self.rowNumberFont
                    tf.textColor = .secondaryLabelColor
                    tf.alignment = .right
                    tf.lineBreakMode = .byTruncatingTail
                    tf.maximumNumberOfLines = 1
                    cell.addSubview(tf)
                    cell.textField = tf
                    label = tf
                }
                if draft {
                    label.stringValue = "+"
                    label.font = Self.semiboldFont
                    label.textColor = .systemGreen
                } else {
                    label.stringValue = "\(row + 1)"
                    label.font = Self.rowNumberFont
                    label.textColor = .secondaryLabelColor
                }
                return cell
            }

            guard let colIndex = dataColIndex(for: tableColumn),
                  colIndex >= 0, colIndex < parent.result.columns.count
            else {
                return nil
            }

            let cell: FastGridCellView
            let textField: EditableGridTextField

            if let reused = tableView.makeView(withIdentifier: Self.cellIdentifier, owner: self) as? FastGridCellView,
               let tf = reused.textField as? EditableGridTextField {
                cell = reused
                textField = tf
            } else {
                cell = FastGridCellView()
                cell.identifier = Self.cellIdentifier
                cell.leadingInset = 4
                cell.trailingInset = 4
                let tf = EditableGridTextField()
                tf.isBordered = false
                tf.drawsBackground = false
                tf.focusRingType = .none
                tf.lineBreakMode = .byTruncatingTail
                tf.maximumNumberOfLines = 1
                tf.isEditable = false
                tf.isSelectable = false
                tf.delegate = self
                cell.addSubview(tf)
                cell.textField = tf
                textField = tf
            }

            textField.rowIndex = row
            textField.colIndex = colIndex

            let coord = CellCoordinate(row: row, col: colIndex)
            let isDirty = !draft && !parent.pendingEdits.isEmpty && parent.pendingEdits.keys.contains(coord)
            let displayValue: String?
            if draft {
                displayValue = effectiveValue(row: row, col: colIndex)
            } else if isDirty {
                displayValue = parent.pendingEdits[coord] ?? nil
            } else {
                displayValue = colIndex < parent.result.rows[row].count ? parent.result.rows[row][colIndex] : nil
            }

            let searchQ = parent.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            let isActiveMatch = !draft && !searchQ.isEmpty && parent.activeSearchMatch == coord
            let isSearchMatch: Bool = {
                guard !draft, !searchQ.isEmpty else { return false }
                let text = displayValue ?? "NULL"
                if parent.searchCaseSensitive {
                    return text.contains(searchQ)
                }
                return text.localizedCaseInsensitiveContains(searchQ)
            }()

            if draft {
                textField.drawsBackground = true
                textField.backgroundColor = Self.draftInsertBgColor
            } else if isActiveMatch {
                textField.drawsBackground = true
                textField.backgroundColor = Self.activeSearchMatchBgColor
            } else if isDirty {
                textField.drawsBackground = true
                textField.backgroundColor = Self.dirtyBgColor
            } else if isSearchMatch {
                textField.drawsBackground = true
                textField.backgroundColor = Self.searchMatchBgColor
            } else if textField.drawsBackground {
                textField.drawsBackground = false
            }

            if let value = displayValue {
                // 超长单元格仅渲染前 200 字符并折叠换行，避免 CoreText 排版大段 JSON/文本拖慢滚动
                if value.count > 200 || value.contains("\n") || value.contains("\r") {
                    let prefix = value.count > 200 ? String(value.prefix(200)) + "…" : value
                    textField.stringValue = prefix
                        .replacingOccurrences(of: "\n", with: " ")
                        .replacingOccurrences(of: "\r", with: "")
                } else {
                    textField.stringValue = value
                }
                textField.font = (isDirty || draft) ? Self.semiboldFont : Self.regularFont
                textField.textColor = isDirty ? .systemOrange : (draft ? .systemGreen : .labelColor)
            } else {
                textField.stringValue = draft ? "DEFAULT / NULL" : "NULL"
                textField.font = Self.nullFont
                textField.textColor = .tertiaryLabelColor
            }
            return cell
        }

        // MARK: - 双击稳定进入单元格内联编辑

        private func beginEditing(row: Int, dataCol: Int) {
            guard parent.isEditable,
                  let tableView,
                  row >= 0, dataCol >= 0,
                  row < totalRowCount,
                  dataCol < parent.result.columns.count,
                  let visualCol = tableColumnIndex(forDataCol: dataCol, in: tableView),
                  let cell = tableView.view(atColumn: visualCol, row: row, makeIfNecessary: false) as? NSTableCellView,
                  let tf = cell.textField as? EditableGridTextField
            else {
                return
            }

            let currentVal = effectiveValue(row: row, col: dataCol)
            // 超长或多行内容双击直接打开详情编辑器，避免窄单元格截断误改
            if let val = currentVal, (val.count > 200 || val.contains("\n") || val.contains("\r")),
               let inspect = parent.onInspectCell {
                let colName = parent.result.columns[dataCol]
                let colType = dataCol < parent.result.columnTypes.count ? parent.result.columnTypes[dataCol] : ""
                inspect(row, dataCol, colName, colType, val)
                return
            }
            tf.wasNullBeforeEdit = (currentVal == nil)
            if let val = currentVal {
                tf.stringValue = val
            } else {
                tf.stringValue = ""
                tf.font = Self.regularFont
                tf.textColor = .labelColor
            }

            tf.isEditable = true
            tf.isSelectable = true
            tableView.window?.makeFirstResponder(tf)
            tf.currentEditor()?.selectAll(nil)
        }

        @objc func handleDoubleClick(_ sender: Any?) {
            guard let tableView else { return }
            let clickedRow = tableView.clickedRow
            let clickedCol = tableView.clickedColumn
            guard clickedRow >= 0,
                  clickedCol >= 0,
                  clickedCol < tableView.tableColumns.count,
                  let dataCol = dataColIndex(for: tableView.tableColumns[clickedCol])
            else { return }
            beginEditing(row: clickedRow, dataCol: dataCol)
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard let tf = obj.object as? EditableGridTextField else { return }
            tf.isEditable = false
            tf.isSelectable = false

            guard tf.rowIndex >= 0, tf.colIndex >= 0 else { return }
            let raw = tf.stringValue
            if tf.wasNullBeforeEdit && raw.isEmpty {
                tf.stringValue = isDraftRow(tf.rowIndex) ? "DEFAULT / NULL" : "NULL"
                tf.font = Self.nullFont
                tf.textColor = .tertiaryLabelColor
                parent.onCellEdited(tf.rowIndex, tf.colIndex, nil)
                return
            }
            let newValue: String? = (tf.wasNullBeforeEdit && raw.isEmpty) ? nil : raw
            parent.onCellEdited(tf.rowIndex, tf.colIndex, newValue)
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard let tableView = notification.object as? NSTableView else { return }
            let row = tableView.selectedRow
            let next: Int? = row >= 0 ? row : nil
            if parent.selectedRowIndex != next {
                parent.selectedRowIndex = next
            }
            let selectedRows = tableView.selectedRowIndexes
                .filter { $0 >= 0 && $0 < parent.result.rows.count }
                .sorted()
            let clickedCol = tableView.clickedColumn
            let dataCol: Int? = (clickedCol >= 0 && clickedCol < tableView.tableColumns.count)
                ? dataColIndex(for: tableView.tableColumns[clickedCol])
                : nil
            parent.onSelectionChanged?(selectedRows, dataCol)
        }

        // MARK: - 分离式右键菜单（行菜单 / 单元格菜单）

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let tableView else { return }
            let clickedRow = tableView.clickedRow
            let clickedCol = tableView.clickedColumn
            guard clickedRow >= 0,
                  clickedRow < totalRowCount,
                  clickedCol >= 0,
                  clickedCol < tableView.tableColumns.count
            else { return }

            let clickedColumn = tableView.tableColumns[clickedCol]
            let clickedIsDraft = isDraftRow(clickedRow)

            if clickedColumn.identifier == Self.rowNumberColumnID {
                if clickedIsDraft {
                    let draftRows: [Int]
                    if tableView.selectedRowIndexes.contains(clickedRow) {
                        draftRows = tableView.selectedRowIndexes
                            .filter { isDraftRow($0) }
                            .sorted()
                    } else {
                        tableView.selectRowIndexes(IndexSet(integer: clickedRow), byExtendingSelection: false)
                        draftRows = [clickedRow]
                    }
                    guard !draftRows.isEmpty else { return }
                    let removeTitle = draftRows.count > 1 ? "移除选中的 \(draftRows.count) 条草稿行" : "移除此草稿行"
                    let removeItem = NSMenuItem(title: removeTitle, action: #selector(removeDraftRows(_:)), keyEquivalent: "")
                    removeItem.target = self
                    removeItem.representedObject = draftRows
                    menu.addItem(removeItem)
                    return
                }

                // 行右键菜单（点击第一列序号列，支持多选行）
                let targetRows: [Int]
                if tableView.selectedRowIndexes.contains(clickedRow) {
                    targetRows = tableView.selectedRowIndexes
                        .filter { $0 >= 0 && $0 < parent.result.rows.count }
                        .sorted()
                } else {
                    tableView.selectRowIndexes(IndexSet(integer: clickedRow), byExtendingSelection: false)
                    targetRows = [clickedRow]
                }
                guard !targetRows.isEmpty else { return }

                let jsonTitle = targetRows.count > 1 ? "复制选中的 \(targetRows.count) 行 (JSON)" : "复制选中行 (JSON)"
                let copyJSON = NSMenuItem(title: jsonTitle, action: #selector(copySelectedRowsJSON(_:)), keyEquivalent: "")
                copyJSON.target = self
                copyJSON.representedObject = targetRows
                menu.addItem(copyJSON)

                let csvTitle = targetRows.count > 1 ? "复制选中的 \(targetRows.count) 行 (CSV)" : "复制选中行 (CSV)"
                let copyCSV = NSMenuItem(title: csvTitle, action: #selector(copySelectedRowsCSV(_:)), keyEquivalent: "")
                copyCSV.target = self
                copyCSV.representedObject = targetRows
                menu.addItem(copyCSV)

                let mdTitle = targetRows.count > 1 ? "复制选中的 \(targetRows.count) 行 (Markdown)" : "复制选中行 (Markdown)"
                let copyMD = NSMenuItem(title: mdTitle, action: #selector(copySelectedRowsMarkdown(_:)), keyEquivalent: "")
                copyMD.target = self
                copyMD.representedObject = targetRows
                menu.addItem(copyMD)

                let tsvTitle = targetRows.count > 1 ? "复制选中的 \(targetRows.count) 行 (TSV)" : "复制选中行 (TSV)"
                let copyTSV = NSMenuItem(title: tsvTitle, action: #selector(copySelectedRowsTSV(_:)), keyEquivalent: "")
                copyTSV.target = self
                copyTSV.representedObject = targetRows
                menu.addItem(copyTSV)

                if parent.tableName != nil {
                    menu.addItem(.separator())
                    let genSQLItem = NSMenuItem(title: "生成 SQL", action: nil, keyEquivalent: "")
                    let subMenu = NSMenu(title: "生成 SQL")
                    for kind in GeneratedSQLKind.allCases {
                        let subItem = NSMenuItem(
                            title: kind.rawValue,
                            action: #selector(generateSQLForRows(_:)),
                            keyEquivalent: ""
                        )
                        subItem.target = self
                        subItem.representedObject = SQLMenuPayload(kind: kind, rows: targetRows)
                        subMenu.addItem(subItem)
                    }
                    genSQLItem.submenu = subMenu
                    menu.addItem(genSQLItem)
                }

                if parent.isEditable {
                    menu.addItem(.separator())
                    if parent.onDuplicateRowsAsDraft != nil {
                        let dupTitle = targetRows.count > 1
                            ? "复制选中的 \(targetRows.count) 行为新行（克隆到底部）"
                            : "复制为新行（克隆到底部）"
                        let dupItem = NSMenuItem(title: dupTitle, action: #selector(duplicateClickedRowsAsDraft(_:)), keyEquivalent: "")
                        dupItem.target = self
                        dupItem.representedObject = targetRows
                        menu.addItem(dupItem)
                    }

                    let deleteTitle = targetRows.count > 1 ? "删除选中的 \(targetRows.count) 行" : "删除该行"
                    let deleteItem = NSMenuItem(title: deleteTitle, action: #selector(deleteClickedRows(_:)), keyEquivalent: "")
                    deleteItem.target = self
                    deleteItem.representedObject = targetRows
                    menu.addItem(deleteItem)
                }
            } else if let dataCol = dataColIndex(for: clickedColumn) {
                // 单元格右键菜单（点击数据列单元格）
                let inspectTitle = parent.isEditable ? "查看 / 编辑单元格详情…" : "查看单元格详情 (JSON/文本)…"
                let inspectItem = NSMenuItem(title: inspectTitle, action: #selector(inspectClickedCell(_:)), keyEquivalent: "")
                inspectItem.target = self
                inspectItem.representedObject = (clickedRow, dataCol)
                menu.addItem(inspectItem)

                if parent.isEditable {
                    let editCell = NSMenuItem(title: "行内编辑单元格", action: #selector(editClickedCell(_:)), keyEquivalent: "")
                    editCell.target = self
                    editCell.representedObject = (clickedRow, dataCol)
                    menu.addItem(editCell)

                    let setNullTitle = clickedIsDraft ? "设为默认 / NULL" : "设为 NULL"
                    let setNull = NSMenuItem(title: setNullTitle, action: #selector(setCellNull(_:)), keyEquivalent: "")
                    setNull.target = self
                    setNull.representedObject = (clickedRow, dataCol)
                    menu.addItem(setNull)
                }

                menu.addItem(.separator())

                let copyCell = NSMenuItem(title: "复制单元格内容", action: #selector(copyClickedCell(_:)), keyEquivalent: "")
                copyCell.target = self
                copyCell.representedObject = (clickedRow, dataCol)
                menu.addItem(copyCell)

                if clickedIsDraft {
                    let copyColName = NSMenuItem(title: "复制列名", action: #selector(copyClickedColumnName(_:)), keyEquivalent: "")
                    copyColName.target = self
                    copyColName.representedObject = dataCol
                    menu.addItem(copyColName)

                    if parent.onRemoveDraftRows != nil {
                        menu.addItem(.separator())
                        let removeItem = NSMenuItem(title: "移除此草稿行", action: #selector(removeDraftRows(_:)), keyEquivalent: "")
                        removeItem.target = self
                        removeItem.representedObject = [clickedRow]
                        menu.addItem(removeItem)
                    }
                    return
                }

                let targetRows: [Int]
                if tableView.selectedRowIndexes.contains(clickedRow) {
                    targetRows = tableView.selectedRowIndexes
                        .filter { $0 >= 0 && $0 < parent.result.rows.count }
                        .sorted()
                } else {
                    targetRows = [clickedRow]
                }

                if targetRows.count > 1 {
                    let copyColSlice = NSMenuItem(
                        title: "复制选中 \(targetRows.count) 行该列值",
                        action: #selector(copyColumnValuesLines(_:)),
                        keyEquivalent: ""
                    )
                    copyColSlice.target = self
                    copyColSlice.representedObject = ColumnInPayload(col: dataCol, rows: targetRows)
                    menu.addItem(copyColSlice)
                }

                let copyInTitle = targetRows.count > 1
                    ? "复制选中 \(targetRows.count) 行该列为 SQL IN (…)"
                    : "复制为 SQL IN (…)"
                let copyInItem = NSMenuItem(title: copyInTitle, action: #selector(copyColumnValuesAsSQLIn(_:)), keyEquivalent: "")
                copyInItem.target = self
                copyInItem.representedObject = ColumnInPayload(col: dataCol, rows: targetRows)
                menu.addItem(copyInItem)

                let copyRowsSubItem = NSMenuItem(title: "复制选中行", action: nil, keyEquivalent: "")
                let copyRowsSubMenu = NSMenu(title: "复制选中行")
                for (title, sel) in [
                    ("CSV（含表头）", #selector(copySelectedRowsCSV(_:))),
                    ("Markdown 表格", #selector(copySelectedRowsMarkdown(_:))),
                    ("JSON", #selector(copySelectedRowsJSON(_:))),
                    ("TSV", #selector(copySelectedRowsTSV(_:))),
                ] {
                    let item = NSMenuItem(title: title, action: sel, keyEquivalent: "")
                    item.target = self
                    item.representedObject = targetRows
                    copyRowsSubMenu.addItem(item)
                }
                copyRowsSubItem.submenu = copyRowsSubMenu
                menu.addItem(copyRowsSubItem)

                if parent.isEditable, parent.onDuplicateRowsAsDraft != nil {
                    let dupTitle = targetRows.count > 1
                        ? "复制选中的 \(targetRows.count) 行为新行（克隆到底部）"
                        : "复制该行为新行（克隆到底部）"
                    let dupItem = NSMenuItem(title: dupTitle, action: #selector(duplicateClickedRowsAsDraft(_:)), keyEquivalent: "")
                    dupItem.target = self
                    dupItem.representedObject = targetRows
                    menu.addItem(dupItem)
                }

                let copyColName = NSMenuItem(title: "复制列名", action: #selector(copyClickedColumnName(_:)), keyEquivalent: "")
                copyColName.target = self
                copyColName.representedObject = dataCol
                menu.addItem(copyColName)

                if dataCol >= 0, dataCol < parent.result.columns.count {
                    let colName = parent.result.columns[dataCol]
                    if parent.onTogglePinColumn != nil || parent.onHideColumn != nil {
                        menu.addItem(.separator())
                    }
                    if parent.onTogglePinColumn != nil {
                        let isPinned = parent.pinnedColumns.contains(colName)
                        let pinItem = NSMenuItem(
                            title: isPinned ? "取消固定此列" : "固定此列到左侧",
                            action: #selector(togglePinClickedColumn(_:)),
                            keyEquivalent: ""
                        )
                        pinItem.target = self
                        pinItem.representedObject = colName
                        menu.addItem(pinItem)
                    }
                    if parent.onHideColumn != nil {
                        let hideItem = NSMenuItem(
                            title: "隐藏此列",
                            action: #selector(hideClickedColumn(_:)),
                            keyEquivalent: ""
                        )
                        hideItem.target = self
                        hideItem.representedObject = colName
                        menu.addItem(hideItem)
                    }
                }
            }
        }

        @objc private func togglePinClickedColumn(_ sender: NSMenuItem) {
            guard let colName = sender.representedObject as? String else { return }
            parent.onTogglePinColumn?(colName)
        }

        @objc private func hideClickedColumn(_ sender: NSMenuItem) {
            guard let colName = sender.representedObject as? String else { return }
            parent.onHideColumn?(colName)
        }

        @objc private func copyColumnValuesLines(_ sender: NSMenuItem) {
            guard let payload = sender.representedObject as? ColumnInPayload,
                  payload.col >= 0, payload.col < parent.result.columns.count
            else { return }
            let lines = payload.rows.compactMap { row -> String? in
                guard row >= 0, row < parent.result.rows.count else { return nil }
                return effectiveValue(row: row, col: payload.col) ?? "NULL"
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        }

        @objc private func inspectClickedCell(_ sender: NSMenuItem) {
            guard let (row, dataCol) = sender.representedObject as? (Int, Int),
                  row >= 0, row < totalRowCount,
                  dataCol >= 0, dataCol < parent.result.columns.count
            else { return }
            let colName = parent.result.columns[dataCol]
            let colType = dataCol < parent.result.columnTypes.count ? parent.result.columnTypes[dataCol] : ""
            let val = effectiveValue(row: row, col: dataCol)
            parent.onInspectCell?(row, dataCol, colName, colType, val)
        }

        @objc private func copyColumnValuesAsSQLIn(_ sender: NSMenuItem) {
            guard let payload = sender.representedObject as? ColumnInPayload,
                  payload.col >= 0, payload.col < parent.result.columns.count
            else { return }
            let colType = payload.col < parent.result.columnTypes.count
                ? parent.result.columnTypes[payload.col].lowercased()
                : ""
            let isNumericCol = colType.contains("int")
                || colType.contains("decimal")
                || colType.contains("numeric")
                || colType.contains("float")
                || colType.contains("double")
                || colType.contains("real")

            var formatted: [String] = []
            var seen = Set<String>()
            for row in payload.rows where row >= 0 && row < parent.result.rows.count {
                guard let val = effectiveValue(row: row, col: payload.col) else { continue }
                let token: String
                if isNumericCol && Double(val) != nil {
                    token = val
                } else {
                    let escaped: String
                    if parent.isPostgreSQL {
                        escaped = val.replacingOccurrences(of: "\0", with: "")
                            .replacingOccurrences(of: "'", with: "''")
                    } else {
                        escaped = val.replacingOccurrences(of: "\\", with: "\\\\")
                            .replacingOccurrences(of: "\0", with: "\\0")
                            .replacingOccurrences(of: "'", with: "''")
                    }
                    token = "'\(escaped)'"
                }
                if seen.insert(token).inserted {
                    formatted.append(token)
                }
            }
            let result = "IN (\(formatted.joined(separator: ", ")))"
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(result, forType: .string)
        }

        @objc private func editClickedCell(_ sender: NSMenuItem) {
            guard let (row, dataCol) = sender.representedObject as? (Int, Int) else { return }
            beginEditing(row: row, dataCol: dataCol)
        }

        @objc private func setCellNull(_ sender: NSMenuItem) {
            guard let (row, dataCol) = sender.representedObject as? (Int, Int) else { return }
            parent.onCellEdited(row, dataCol, nil)
        }

        @objc private func copyClickedCell(_ sender: NSMenuItem) {
            guard let (row, dataCol) = sender.representedObject as? (Int, Int),
                  row >= 0, row < totalRowCount,
                  dataCol >= 0, dataCol < parent.result.columns.count
            else { return }
            let val = effectiveValue(row: row, col: dataCol) ?? "NULL"
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(val, forType: .string)
        }

        @objc private func copyClickedColumnName(_ sender: NSMenuItem) {
            guard let dataCol = sender.representedObject as? Int,
                  dataCol >= 0, dataCol < parent.result.columns.count
            else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(parent.result.columns[dataCol], forType: .string)
        }

        @objc private func copySelectedRowsJSON(_ sender: NSMenuItem) {
            guard let rowIndices = sender.representedObject as? [Int], !rowIndices.isEmpty else { return }
            let visibleCols = visibleDataColumnIndices()
            let objects: [[String: Any]] = rowIndices.compactMap { rowIdx in
                guard rowIdx >= 0, rowIdx < parent.result.rows.count else { return nil }
                var dict: [String: Any] = [:]
                for colIdx in visibleCols {
                    let col = parent.result.columns[colIdx]
                    if let val = effectiveValue(row: rowIdx, col: colIdx) {
                        dict[col] = val
                    } else {
                        dict[col] = NSNull()
                    }
                }
                return dict
            }
            let payload: Any = objects.count == 1 ? objects[0] : objects
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
               let str = String(data: data, encoding: .utf8) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(str, forType: .string)
            }
        }

        private static func escapeCSVField(_ text: String) -> String {
            if text.contains(",") || text.contains("\"") || text.contains("\n") || text.contains("\r") {
                return "\"\(text.replacingOccurrences(of: "\"", with: "\"\""))\""
            }
            return text
        }

        @objc private func copySelectedRowsCSV(_ sender: NSMenuItem) {
            guard let rowIndices = sender.representedObject as? [Int], !rowIndices.isEmpty else { return }
            let visibleCols = visibleDataColumnIndices()
            var lines: [String] = []
            lines.append(visibleCols.map { Self.escapeCSVField(parent.result.columns[$0]) }.joined(separator: ","))
            for rowIdx in rowIndices where rowIdx >= 0 && rowIdx < parent.result.rows.count {
                let rowStr = visibleCols.map { colIdx in
                    Self.escapeCSVField(effectiveValue(row: rowIdx, col: colIdx) ?? "")
                }.joined(separator: ",")
                lines.append(rowStr)
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        }

        private static func escapeMarkdownCell(_ text: String) -> String {
            text.replacingOccurrences(of: "|", with: "\\|")
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
        }

        @objc private func copySelectedRowsMarkdown(_ sender: NSMenuItem) {
            guard let rowIndices = sender.representedObject as? [Int], !rowIndices.isEmpty else { return }
            let visibleCols = visibleDataColumnIndices()
            guard !visibleCols.isEmpty else { return }
            var lines: [String] = []
            let header = "| " + visibleCols.map { Self.escapeMarkdownCell(parent.result.columns[$0]) }.joined(separator: " | ") + " |"
            let sep = "| " + visibleCols.map { _ in "---" }.joined(separator: " | ") + " |"
            lines.append(header)
            lines.append(sep)
            for rowIdx in rowIndices where rowIdx >= 0 && rowIdx < parent.result.rows.count {
                let rowLine = "| " + visibleCols.map { colIdx in
                    Self.escapeMarkdownCell(effectiveValue(row: rowIdx, col: colIdx) ?? "NULL")
                }.joined(separator: " | ") + " |"
                lines.append(rowLine)
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        }

        @objc private func copySelectedRowsTSV(_ sender: NSMenuItem) {
            guard let rowIndices = sender.representedObject as? [Int], !rowIndices.isEmpty else { return }
            let visibleCols = visibleDataColumnIndices()
            let lines: [String] = rowIndices.compactMap { rowIdx in
                guard rowIdx >= 0, rowIdx < parent.result.rows.count else { return nil }
                return visibleCols.map { colIdx in
                    effectiveValue(row: rowIdx, col: colIdx) ?? "NULL"
                }.joined(separator: "\t")
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        }

        @objc private func generateSQLForRows(_ sender: NSMenuItem) {
            guard let payload = sender.representedObject as? SQLMenuPayload else { return }
            parent.onGenerateSQL(payload.kind, payload.rows)
        }

        @objc private func deleteClickedRows(_ sender: NSMenuItem) {
            guard let rowIndices = sender.representedObject as? [Int], !rowIndices.isEmpty else { return }
            parent.onDeleteRows(rowIndices)
        }

        @objc private func duplicateClickedRowsAsDraft(_ sender: NSMenuItem) {
            guard let rowIndices = sender.representedObject as? [Int], !rowIndices.isEmpty else { return }
            parent.onDuplicateRowsAsDraft?(rowIndices)
        }

        @objc private func removeDraftRows(_ sender: NSMenuItem) {
            guard let rowIndices = sender.representedObject as? [Int], !rowIndices.isEmpty else { return }
            parent.onRemoveDraftRows?(rowIndices)
        }
    }
}

@MainActor
private final class SQLMenuPayload: NSObject {
    let kind: GeneratedSQLKind
    let rows: [Int]

    init(kind: GeneratedSQLKind, rows: [Int]) {
        self.kind = kind
        self.rows = rows
    }
}

@MainActor
private final class ColumnInPayload: NSObject {
    let col: Int
    let rows: [Int]

    init(col: Int, rows: [Int]) {
        self.col = col
        self.rows = rows
    }
}
