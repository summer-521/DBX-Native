import AppKit
import SwiftUI

/// High-performance virtualized dynamic-column `NSTableView` with `#` row numbers,
/// multi-row selection, column header sorting, inline cell editing, and separated cell/row context menus.
struct VirtualizedDataGrid: NSViewRepresentable {
    let result: QueryResultSet
    let pendingEdits: [CellCoordinate: String?]
    let isEditable: Bool
    var isPostgreSQL: Bool = false
    let tableName: String?
    let sortColumn: String?
    let sortAscending: Bool
    @Binding var selectedRowIndex: Int?
    var onCellEdited: (Int, Int, String?) -> Void
    var onDeleteRows: ([Int]) -> Void
    var onGenerateSQL: (GeneratedSQLKind, [Int]) -> Void
    var onSortColumn: ((String) -> Void)?
    var onInspectCell: ((Int, Int, String, String, String?) -> Void)? = nil
    var onSelectionChanged: (([Int], Int?) -> Void)? = nil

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
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let tableView = scrollView.documentView as? NSTableView else { return }
        let coordinator = context.coordinator
        coordinator.parent = self

        let resultChanged = coordinator.lastResultID != result.id
        let editsChanged = coordinator.lastPendingEdits != pendingEdits

        if resultChanged {
            if coordinator.lastColumns != result.columns || coordinator.lastColumnTypes != result.columnTypes {
                coordinator.rebuildColumns(for: tableView, result: result)
            } else {
                coordinator.updateRowNumberColumnWidth(for: tableView, rowCount: result.rows.count)
            }
            coordinator.lastResultID = result.id
            coordinator.lastPendingEdits = pendingEdits
            tableView.reloadData()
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
        }

        coordinator.syncSortIndicatorsIfNeeded(on: tableView)

        if let row = selectedRowIndex, row >= 0, row < result.rows.count {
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
        private static let cellIdentifier = NSUserInterfaceItemIdentifier("DataGridCell")
        private static let rowNumberCellIdentifier = NSUserInterfaceItemIdentifier("RowNumberCell")
        private static let rowNumberColumnID = NSUserInterfaceItemIdentifier("row_number")
        private static let sortAscImage = NSImage(systemSymbolName: "chevron.up", accessibilityDescription: "Ascending")
        private static let sortDescImage = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "Descending")

        var parent: VirtualizedDataGrid
        var lastColumns: [String] = []
        var lastColumnTypes: [String] = []
        var lastResultID: UUID?
        var lastPendingEdits: [CellCoordinate: String?] = [:]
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

            for (idx, name) in result.columns.enumerated() {
                let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("col_\(idx)"))
                let typeLabel = idx < result.columnTypes.count ? " (\(result.columnTypes[idx]))" : ""
                col.title = name + typeLabel
                col.width = max(120, min(260, CGFloat(name.count * 10 + 70)))
                col.minWidth = 70
                col.resizingMask = [.userResizingMask]
                tableView.addTableColumn(col)
            }
            lastColumns = result.columns
            lastColumnTypes = result.columnTypes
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

        func numberOfRows(in tableView: NSTableView) -> Int {
            parent.result.rows.count
        }

        private func effectiveValue(row: Int, col: Int) -> String? {
            let coord = CellCoordinate(row: row, col: col)
            if parent.pendingEdits.keys.contains(coord) {
                return parent.pendingEdits[coord] ?? nil
            }
            guard row < parent.result.rows.count, col < parent.result.rows[row].count else { return nil }
            return parent.result.rows[row][col]
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, row < parent.result.rows.count else {
                return nil
            }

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
                label.stringValue = "\(row + 1)"
                return cell
            }

            guard let colIndex = dataColIndex(for: tableColumn),
                  colIndex < parent.result.rows[row].count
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

            let isDirty = !parent.pendingEdits.isEmpty && parent.pendingEdits.keys.contains(CellCoordinate(row: row, col: colIndex))
            let displayValue = isDirty
                ? (parent.pendingEdits[CellCoordinate(row: row, col: colIndex)] ?? nil)
                : parent.result.rows[row][colIndex]

            if isDirty {
                textField.drawsBackground = true
                textField.backgroundColor = Self.dirtyBgColor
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
                textField.font = isDirty ? Self.semiboldFont : Self.regularFont
                textField.textColor = isDirty ? .systemOrange : .labelColor
            } else {
                textField.stringValue = "NULL"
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
                  row < parent.result.rows.count,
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
                tf.stringValue = "NULL"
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
                  clickedRow < parent.result.rows.count,
                  clickedCol >= 0,
                  clickedCol < tableView.tableColumns.count
            else { return }

            let clickedColumn = tableView.tableColumns[clickedCol]

            if clickedColumn.identifier == Self.rowNumberColumnID {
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

                    let setNull = NSMenuItem(title: "设为 NULL", action: #selector(setCellNull(_:)), keyEquivalent: "")
                    setNull.target = self
                    setNull.representedObject = (clickedRow, dataCol)
                    menu.addItem(setNull)
                }

                menu.addItem(.separator())

                let copyCell = NSMenuItem(title: "复制单元格内容", action: #selector(copyClickedCell(_:)), keyEquivalent: "")
                copyCell.target = self
                copyCell.representedObject = (clickedRow, dataCol)
                menu.addItem(copyCell)

                let targetRows: [Int]
                if tableView.selectedRowIndexes.contains(clickedRow) {
                    targetRows = tableView.selectedRowIndexes
                        .filter { $0 >= 0 && $0 < parent.result.rows.count }
                        .sorted()
                } else {
                    targetRows = [clickedRow]
                }
                let copyInTitle = targetRows.count > 1
                    ? "复制选中 \(targetRows.count) 行该列为 SQL IN (…)"
                    : "复制为 SQL IN (…)"
                let copyInItem = NSMenuItem(title: copyInTitle, action: #selector(copyColumnValuesAsSQLIn(_:)), keyEquivalent: "")
                copyInItem.target = self
                copyInItem.representedObject = ColumnInPayload(col: dataCol, rows: targetRows)
                menu.addItem(copyInItem)

                let copyColName = NSMenuItem(title: "复制列名", action: #selector(copyClickedColumnName(_:)), keyEquivalent: "")
                copyColName.target = self
                copyColName.representedObject = dataCol
                menu.addItem(copyColName)
            }
        }

        @objc private func inspectClickedCell(_ sender: NSMenuItem) {
            guard let (row, dataCol) = sender.representedObject as? (Int, Int),
                  row < parent.result.rows.count,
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
                  row < parent.result.rows.count,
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
            let objects: [[String: Any]] = rowIndices.compactMap { rowIdx in
                guard rowIdx >= 0, rowIdx < parent.result.rows.count else { return nil }
                var dict: [String: Any] = [:]
                for (i, col) in parent.result.columns.enumerated() {
                    if let val = effectiveValue(row: rowIdx, col: i) {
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

        @objc private func copySelectedRowsTSV(_ sender: NSMenuItem) {
            guard let rowIndices = sender.representedObject as? [Int], !rowIndices.isEmpty else { return }
            let lines: [String] = rowIndices.compactMap { rowIdx in
                guard rowIdx >= 0, rowIdx < parent.result.rows.count else { return nil }
                return (0..<parent.result.columns.count).map { colIdx in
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
