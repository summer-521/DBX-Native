import AppKit
import SwiftUI

struct ForeignKeyJumpTarget: Equatable, Sendable {
    let referencedSchema: String?
    let referencedTable: String
    let referencedColumn: String
}

/// High-performance virtualized dynamic-column `NSTableView` with `#` row numbers,
/// multi-row selection, column header sorting, inline cell editing, and separated cell/row context menus.
struct VirtualizedDataGrid: NSViewRepresentable {
    let result: QueryResultSet
    let pendingEdits: [CellCoordinate: String?]
    var pendingInserts: [[String?]] = []
    var pendingDeletes: Set<Int> = []
    var pendingExpressionCells: Set<CellCoordinate> = []
    var rowHeight: CGFloat = 25
    let isEditable: Bool
    var editableColumnNames: Set<String>? = nil
    var singleClickToEdit: Bool = true
    var isPostgreSQL: Bool = false
    var columnTypeOverrides: [String: String] = [:]
    var columnComments: [String: String] = [:]
    var foreignKeyTargets: [String: ForeignKeyJumpTarget] = [:]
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
    var onStageDeleteRows: (([Int]) -> Void)? = nil
    var onRevertCellEdit: ((Int, Int) -> Void)? = nil
    var onRevertRowEdits: ((Int) -> Void)? = nil
    var onSetCellExpression: ((Int, Int, String) -> Void)? = nil
    var onBatchSetColumnValue: (([Int], Int, String?) -> Void)? = nil
    var onFillDownColumn: (([Int], Int) -> Void)? = nil
    var onPasteTSV: ((Int, Int, String) -> Void)? = nil
    var onUndoGridEdit: (() -> Void)? = nil
    var onRedoGridEdit: (() -> Void)? = nil
    var onQuickFilter: ((String, TableFilterOperator, String) -> Void)? = nil
    var onGenerateSQL: (GeneratedSQLKind, [Int]) -> Void
    var onSortColumn: ((String) -> Void)?
    var onSetSortColumn: ((String?, Bool) -> Void)? = nil
    var onShiftSortColumn: ((String, Bool) -> Void)? = nil
    var onFilterByColumn: ((String) -> Void)? = nil
    var onInspectCell: ((Int, Int, String, String, String?) -> Void)? = nil
    var onSelectionChanged: (([Int], Int?) -> Void)? = nil
    var onTogglePinColumn: ((String) -> Void)? = nil
    var onHideColumn: ((String) -> Void)? = nil
    var onShowAllColumns: (() -> Void)? = nil
    var onDuplicateRowsAsDraft: (([Int]) -> Void)? = nil
    var onRemoveDraftRows: (([Int]) -> Void)? = nil
    var onForeignKeyJump: ((ForeignKeyJumpTarget, String) -> Void)? = nil
    var onJumpToTableWithValue: ((String, String) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> FrozenGridContainerView {
        let container = FrozenGridContainerView()

        let makeConfiguredTable: () -> SingleClickGridTableView = {
            let tv = SingleClickGridTableView()
            tv.style = .plain
            tv.usesAlternatingRowBackgroundColors = true
            tv.usesAutomaticRowHeights = false
            tv.gridStyleMask = [.solidVerticalGridLineMask, .solidHorizontalGridLineMask]
            tv.rowHeight = rowHeight
            tv.intercellSpacing = NSSize(width: 8, height: 2)
            tv.allowsColumnReordering = true
            tv.allowsColumnResizing = true
            tv.allowsMultipleSelection = true
            tv.columnAutoresizingStyle = .noColumnAutoresizing
            tv.delegate = context.coordinator
            tv.dataSource = context.coordinator
            tv.target = context.coordinator
            tv.doubleAction = #selector(Coordinator.handleDoubleClick(_:))
            tv.onSingleClickCell = { [weak coordinator = context.coordinator, weak tv] row, visualCol in
                guard let tv else { return }
                coordinator?.handleDirectSingleClick(in: tv, row: row, visualCol: visualCol)
            }
            tv.onCommandClickCell = { [weak coordinator = context.coordinator, weak tv] row, visualCol in
                guard let tv else { return false }
                return coordinator?.handleCommandClick(in: tv, row: row, visualCol: visualCol) ?? false
            }
            tv.onCopySelection = { [weak coordinator = context.coordinator, weak tv] in
                guard let tv else { return }
                coordinator?.copyCurrentSelectionAsTSV(in: tv, forceFullRows: false)
            }
            tv.onCopyRowSelection = { [weak coordinator = context.coordinator, weak tv] in
                guard let tv else { return }
                coordinator?.copyCurrentSelectionAsTSV(in: tv, forceFullRows: true)
            }
            tv.onKeyNavigate = { [weak coordinator = context.coordinator, weak tv] event in
                guard let tv else { return false }
                return coordinator?.handleGridKeyDown(event, in: tv) ?? false
            }
            tv.onPasteSelection = { [weak coordinator = context.coordinator, weak tv] in
                guard let tv else { return }
                coordinator?.pasteFromPasteboard(in: tv)
            }
            tv.onUndo = { [weak coordinator = context.coordinator] in
                coordinator?.parent.onUndoGridEdit?()
            }
            tv.onRedo = { [weak coordinator = context.coordinator] in
                coordinator?.parent.onRedoGridEdit?()
            }
            let menu = NSMenu()
            menu.delegate = context.coordinator
            tv.menu = menu
            let headerMenu = NSMenu()
            headerMenu.delegate = context.coordinator
            tv.headerView?.menu = headerMenu
            return tv
        }

        let pinnedTableView = makeConfiguredTable()
        let mainTableView = makeConfiguredTable()

        container.attach(pinnedTableView: pinnedTableView, mainTableView: mainTableView)
        context.coordinator.containerView = container
        context.coordinator.pinnedTableView = pinnedTableView
        context.coordinator.tableView = mainTableView

        context.coordinator.rebuildColumns(result: result)
        context.coordinator.syncSortIndicators()
        context.coordinator.lastResultID = result.id
        context.coordinator.lastPendingEdits = pendingEdits
        context.coordinator.lastPendingInserts = pendingInserts
        context.coordinator.lastPendingDeletes = pendingDeletes
        context.coordinator.lastPendingExpressionCells = pendingExpressionCells
        context.coordinator.lastRowHeight = rowHeight
        context.coordinator.lastSearchQuery = searchQuery
        context.coordinator.lastSearchCaseSensitive = searchCaseSensitive
        context.coordinator.lastActiveSearchMatch = activeSearchMatch
        return container
    }

    static func dismantleNSView(_ container: FrozenGridContainerView, coordinator: Coordinator) {
        coordinator.clearCellUndoHistory(in: container.window)
    }

    func updateNSView(_ container: FrozenGridContainerView, context: Context) {
        guard let tableView = container.mainTableView else { return }
        let pinnedTableView = container.pinnedTableView
        let coordinator = context.coordinator
        coordinator.parent = self

        let totalRows = result.rows.count + pendingInserts.count
        let resultChanged = coordinator.lastResultID != result.id
        let editsChanged = coordinator.lastPendingEdits != pendingEdits
            || coordinator.lastPendingDeletes != pendingDeletes
            || coordinator.lastPendingExpressionCells != pendingExpressionCells
        let insertsChanged = coordinator.lastPendingInserts != pendingInserts
        let rowHeightChanged = abs(coordinator.lastRowHeight - rowHeight) > 0.5
        let columnLayoutChanged = coordinator.lastHiddenColumns != hiddenColumns
            || coordinator.lastPinnedColumns != pinnedColumns
        let searchChanged = coordinator.lastSearchQuery != searchQuery
            || coordinator.lastSearchCaseSensitive != searchCaseSensitive
            || coordinator.lastActiveSearchMatch != activeSearchMatch
            || coordinator.lastForeignKeyTargets != foreignKeyTargets
        let isEditingAny = tableView.editedRow != -1 || (pinnedTableView?.editedRow ?? -1) != -1

        if rowHeightChanged {
            coordinator.lastRowHeight = rowHeight
            for tv in coordinator.activeTableViews {
                tv.rowHeight = rowHeight
            }
            if !isEditingAny {
                coordinator.reloadAllTables()
            }
        }

        if resultChanged || columnLayoutChanged {
            if resultChanged {
                coordinator.lastReportedSelectedRow = nil
                coordinator.selectedDataColumnIndex = nil
            }
            coordinator.clearCellUndoHistory(in: container.window)
            if coordinator.lastColumns != result.columns
                || coordinator.lastColumnTypes != result.columnTypes
                || columnLayoutChanged
            {
                coordinator.rebuildColumns(result: result)
            } else {
                coordinator.updateRowNumberColumnWidth(rowCount: totalRows)
            }
            coordinator.lastResultID = result.id
            coordinator.lastPendingEdits = pendingEdits
            coordinator.lastPendingInserts = pendingInserts
            coordinator.lastPendingDeletes = pendingDeletes
            coordinator.lastPendingExpressionCells = pendingExpressionCells
            coordinator.lastSearchQuery = searchQuery
            coordinator.lastSearchCaseSensitive = searchCaseSensitive
            coordinator.lastActiveSearchMatch = activeSearchMatch
            coordinator.lastForeignKeyTargets = foreignKeyTargets
            coordinator.reloadAllTables()
        } else if insertsChanged && (!isEditingAny || pendingInserts.count != coordinator.lastPendingInserts.count) {
            coordinator.clearCellUndoHistory(in: container.window)
            let prevInsertCount = coordinator.lastPendingInserts.count
            coordinator.lastPendingInserts = pendingInserts
            coordinator.lastPendingEdits = pendingEdits
            coordinator.lastPendingDeletes = pendingDeletes
            coordinator.lastPendingExpressionCells = pendingExpressionCells
            coordinator.updateRowNumberColumnWidth(rowCount: totalRows)
            coordinator.reloadAllTables()
            if pendingInserts.count > prevInsertCount && totalRows > 0 {
                let targetRow = totalRows - 1
                tableView.layoutSubtreeIfNeeded()
                tableView.scrollRowToVisible(targetRow)
                DispatchQueue.main.async {
                    guard targetRow < tableView.numberOfRows else { return }
                    tableView.scrollRowToVisible(targetRow)
                }
            }
        } else if editsChanged && !isEditingAny {
            let deletesChanged = coordinator.lastPendingDeletes != pendingDeletes
            let exprChanged = coordinator.lastPendingExpressionCells != pendingExpressionCells
            let changedCoords = Set(coordinator.lastPendingEdits.keys).symmetricDifference(pendingEdits.keys)
                .union(pendingEdits.keys.filter { coordinator.lastPendingEdits[$0] != pendingEdits[$0] })
            coordinator.lastPendingEdits = pendingEdits
            coordinator.lastPendingDeletes = pendingDeletes
            coordinator.lastPendingExpressionCells = pendingExpressionCells

            if !deletesChanged && !exprChanged && !changedCoords.isEmpty && changedCoords.count <= 20 {
                let rows = IndexSet(changedCoords.map(\.row))
                for tv in coordinator.activeTableViews {
                    let cols = IndexSet(changedCoords.compactMap { coordinator.tableColumnIndex(forDataCol: $0.col, in: tv) })
                    if !cols.isEmpty {
                        tv.reloadData(forRowIndexes: rows, columnIndexes: cols)
                    }
                }
            } else {
                coordinator.reloadAllTables()
            }
        } else if searchChanged && !isEditingAny {
            let queryOrCaseChanged = coordinator.lastSearchQuery != searchQuery
                || coordinator.lastSearchCaseSensitive != searchCaseSensitive
                || coordinator.lastForeignKeyTargets != foreignKeyTargets
            coordinator.lastSearchQuery = searchQuery
            coordinator.lastSearchCaseSensitive = searchCaseSensitive
            coordinator.lastForeignKeyTargets = foreignKeyTargets
            let prevMatch = coordinator.lastActiveSearchMatch
            coordinator.lastActiveSearchMatch = activeSearchMatch
            if queryOrCaseChanged {
                coordinator.reloadAllTables()
            } else {
                var rowsToReload = IndexSet()
                for m in [prevMatch, activeSearchMatch].compactMap({ $0 }) where m.row >= 0 && m.row < totalRows {
                    rowsToReload.insert(m.row)
                }
                if !rowsToReload.isEmpty {
                    for tv in coordinator.activeTableViews {
                        var colsToReload = IndexSet()
                        for m in [prevMatch, activeSearchMatch].compactMap({ $0 }) {
                            if let visualCol = coordinator.tableColumnIndex(forDataCol: m.col, in: tv) {
                                colsToReload.insert(visualCol)
                            }
                        }
                        if !colsToReload.isEmpty {
                            tv.reloadData(forRowIndexes: rowsToReload, columnIndexes: colsToReload)
                        }
                    }
                }
            }
            if let match = activeSearchMatch, match != prevMatch,
               match.row >= 0, match.row < result.rows.count
            {
                tableView.scrollRowToVisible(match.row)
                if let visualCol = coordinator.tableColumnIndex(forDataCol: match.col, in: tableView) {
                    tableView.scrollColumnToVisible(visualCol)
                }
            }
        }

        coordinator.syncSortIndicatorsIfNeeded()
        coordinator.syncColumnHeaderToolTipsIfNeeded()

        if let row = selectedRowIndex, row >= 0, row < totalRows {
            let externalChange = (coordinator.lastReportedSelectedRow != row)
            if externalChange {
                // 外部（如行详情上一行/下一行、结果搜索跳转）改变了目标行：取消多选、单选目标行并滚动至可见
                coordinator.lastReportedSelectedRow = row
                coordinator.selectRowIndexesAcrossTables(IndexSet(integer: row))
                tableView.scrollRowToVisible(row)
                coordinator.pinnedTableView?.scrollRowToVisible(row)
                if row < result.rows.count {
                    let callback = onSelectionChanged
                    DispatchQueue.main.async {
                        callback?([row], nil)
                    }
                }
            } else if tableView.selectedRowIndexes.count <= 1 && tableView.selectedRow != row {
                coordinator.selectRowIndexesAcrossTables(IndexSet(integer: row))
            }
        } else if selectedRowIndex == nil && !tableView.selectedRowIndexes.isEmpty {
            coordinator.lastReportedSelectedRow = nil
            coordinator.deselectAllAcrossTables()
        }
    }

    /// 承载左侧冻结列（`pinnedScrollView`）与右侧横向滚动列（`mainScrollView`）的容器，实现真正不随横向滚动的列固定
    final class FrozenGridContainerView: NSView {
        let pinnedScrollView = NSScrollView()
        let mainScrollView = NSScrollView()
        private let separatorView = NSView()

        weak var pinnedTableView: NSTableView?
        weak var mainTableView: NSTableView?
        private var hasFrozenColumns: Bool = false
        private var isSyncingVerticalScroll: Bool = false

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            setupViews()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            setupViews()
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        private func setupViews() {
            pinnedScrollView.hasVerticalScroller = false
            pinnedScrollView.hasHorizontalScroller = false
            pinnedScrollView.autohidesScrollers = true
            pinnedScrollView.borderType = .noBorder
            pinnedScrollView.isHidden = true

            mainScrollView.hasVerticalScroller = true
            mainScrollView.hasHorizontalScroller = true
            mainScrollView.autohidesScrollers = true
            mainScrollView.borderType = .noBorder

            separatorView.wantsLayer = true
            separatorView.layer?.backgroundColor = NSColor.separatorColor.cgColor
            separatorView.isHidden = true

            addSubview(mainScrollView)
            addSubview(pinnedScrollView)
            addSubview(separatorView)
        }

        func attach(pinnedTableView: NSTableView, mainTableView: NSTableView) {
            self.pinnedTableView = pinnedTableView
            self.mainTableView = mainTableView
            pinnedScrollView.documentView = pinnedTableView
            mainScrollView.documentView = mainTableView

            pinnedScrollView.contentView.postsBoundsChangedNotifications = true
            mainScrollView.contentView.postsBoundsChangedNotifications = true

            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleMainScrollBoundsChanged(_:)),
                name: NSView.boundsDidChangeNotification,
                object: mainScrollView.contentView
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handlePinnedScrollBoundsChanged(_:)),
                name: NSView.boundsDidChangeNotification,
                object: pinnedScrollView.contentView
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handlePinnedColumnResized(_:)),
                name: NSTableView.columnDidResizeNotification,
                object: pinnedTableView
            )
        }

        func setHasFrozenColumns(_ frozen: Bool) {
            hasFrozenColumns = frozen
            pinnedScrollView.isHidden = !frozen
            separatorView.isHidden = !frozen
            needsLayout = true
            layoutSubtreeIfNeeded()
        }

        override func layout() {
            super.layout()
            let totalW = bounds.width
            let totalH = bounds.height
            guard totalW > 0, totalH > 0 else { return }

            if hasFrozenColumns, let pinnedTV = pinnedTableView, !pinnedTV.tableColumns.isEmpty {
                let rawPinnedW = pinnedTV.tableColumns.reduce(CGFloat(0)) { acc, col in
                    acc + col.width + pinnedTV.intercellSpacing.width
                }
                let maxPinnedW = max(120, floor(totalW * 0.62))
                let pinnedW = min(ceil(rawPinnedW), maxPinnedW)
                let sepW: CGFloat = 1

                pinnedScrollView.frame = NSRect(x: 0, y: 0, width: pinnedW, height: totalH)
                separatorView.frame = NSRect(x: pinnedW, y: 0, width: sepW, height: totalH)
                mainScrollView.frame = NSRect(x: pinnedW + sepW, y: 0, width: max(0, totalW - pinnedW - sepW), height: totalH)
            } else {
                pinnedScrollView.frame = .zero
                separatorView.frame = .zero
                mainScrollView.frame = bounds
            }
        }

        @objc private func handleMainScrollBoundsChanged(_ note: Notification) {
            guard hasFrozenColumns, !isSyncingVerticalScroll else { return }
            isSyncingVerticalScroll = true
            let y = mainScrollView.contentView.bounds.origin.y
            let pinnedOrigin = NSPoint(x: pinnedScrollView.contentView.bounds.origin.x, y: y)
            if pinnedScrollView.contentView.bounds.origin.y != y {
                pinnedScrollView.contentView.scroll(to: pinnedOrigin)
                pinnedScrollView.reflectScrolledClipView(pinnedScrollView.contentView)
            }
            isSyncingVerticalScroll = false
        }

        @objc private func handlePinnedScrollBoundsChanged(_ note: Notification) {
            guard hasFrozenColumns, !isSyncingVerticalScroll else { return }
            isSyncingVerticalScroll = true
            let y = pinnedScrollView.contentView.bounds.origin.y
            let mainOrigin = NSPoint(x: mainScrollView.contentView.bounds.origin.x, y: y)
            if mainScrollView.contentView.bounds.origin.y != y {
                mainScrollView.contentView.scroll(to: mainOrigin)
                mainScrollView.reflectScrolledClipView(mainScrollView.contentView)
            }
            isSyncingVerticalScroll = false
        }

        @objc private func handlePinnedColumnResized(_ note: Notification) {
            guard hasFrozenColumns else { return }
            needsLayout = true
            layoutSubtreeIfNeeded()
        }
    }

    private final class SingleClickGridTableView: NSTableView {
        var onSingleClickCell: ((Int, Int) -> Void)?
        var onCommandClickCell: ((Int, Int) -> Bool)?
        var onCopySelection: (() -> Void)?
        var onCopyRowSelection: (() -> Void)?
        var onKeyNavigate: ((NSEvent) -> Bool)?
        var onPasteSelection: (() -> Void)?
        var onUndo: (() -> Void)?
        var onRedo: (() -> Void)?

        @objc func copy(_ sender: Any?) {
            onCopySelection?()
        }

        @objc func paste(_ sender: Any?) {
            onPasteSelection?()
        }

        override func keyDown(with event: NSEvent) {
            if onKeyNavigate?(event) == true {
                return
            }
            super.keyDown(with: event)
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if window?.firstResponder === self {
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
                if flags == .command && chars == "z" {
                    onUndo?()
                    return true
                }
                if flags == [.shift, .command] && chars == "z" {
                    onRedo?()
                    return true
                }
                if flags == [.shift, .command] && chars == "c" {
                    onCopyRowSelection?()
                    return true
                }
                if flags == .command && chars == "c" {
                    onCopySelection?()
                    return true
                }
                if flags == .command && chars == "v" {
                    onPasteSelection?()
                    return true
                }
            }
            return super.performKeyEquivalent(with: event)
        }

        override func mouseDown(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            let hitRow = row(at: point)
            let hitCol = column(at: point)
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

            if event.clickCount == 1,
               mods.contains(.command),
               !mods.contains(.shift),
               hitRow >= 0,
               hitCol >= 0,
               onCommandClickCell?(hitRow, hitCol) == true
            {
                return
            }

            super.mouseDown(with: event)

            if event.clickCount == 1,
               !mods.contains(.command),
               !mods.contains(.shift),
               hitRow >= 0,
               hitCol >= 0 {
                onSingleClickCell?(hitRow, hitCol)
            }
        }
    }

    private final class EditableGridTextField: NSTextField {
        var rowIndex: Int = -1
        var colIndex: Int = -1
        var wasNullBeforeEdit: Bool = false
        var didMutateTextDuringEdit: Bool = false
        var forceNullOnCommit: Bool = false
        var onCancelInlineEdit: ((EditableGridTextField) -> Void)?

        override func cancelOperation(_ sender: Any?) {
            if currentEditor() != nil {
                onCancelInlineEdit?(self)
                return
            }
            super.cancelOperation(sender)
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if event.keyCode == 53, currentEditor() != nil {
                onCancelInlineEdit?(self)
                return true
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags == .option && event.keyCode == 51, currentEditor() != nil {
                forceNullOnCommit = true
                window?.makeFirstResponder(superview?.enclosingScrollView?.documentView)
                return true
            }
            return super.performKeyEquivalent(with: event)
        }
    }

    /// Zero-Auto-Layout cell view for 120fps scrolling on wide tables (50+ columns).
    private enum TemporalPickerKind {
        case date
        case time
        case dateTime

        static func detect(from rawType: String) -> TemporalPickerKind? {
            let lower = rawType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !lower.isEmpty else { return nil }
            if lower.contains("datetime") || lower.contains("timestamp") {
                return .dateTime
            }
            if lower == "date" || lower.hasPrefix("date(") || lower.hasSuffix("_date") {
                return .date
            }
            if lower == "time" || lower == "timetz" || lower.hasPrefix("time(") || lower.hasPrefix("time ") || lower.hasSuffix("_time") {
                return .time
            }
            return nil
        }

        var pickerElements: NSDatePicker.ElementFlags {
            switch self {
            case .date: return .yearMonthDay
            case .time: return .hourMinuteSecond
            case .dateTime: return [.yearMonthDay, .hourMinuteSecond]
            }
        }

        @MainActor
        private static let dateFormatter: DateFormatter = {
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.dateFormat = "yyyy-MM-dd"
            return df
        }()

        @MainActor
        private static let timeFormatter: DateFormatter = {
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.dateFormat = "HH:mm:ss"
            return df
        }()

        @MainActor
        private static let dateTimeFormatter: DateFormatter = {
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return df
        }()

        @MainActor
        private static let parseFormatter: DateFormatter = {
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            return df
        }()

        @MainActor
        func format(_ date: Date) -> String {
            switch self {
            case .date: return Self.dateFormatter.string(from: date)
            case .time: return Self.timeFormatter.string(from: date)
            case .dateTime: return Self.dateTimeFormatter.string(from: date)
            }
        }

        @MainActor
        func parse(_ text: String?) -> Date {
            guard let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return Date()
            }
            let formats: [String]
            switch self {
            case .date:
                formats = ["yyyy-MM-dd", "yyyy/MM/dd", "yyyy-MM-dd HH:mm:ss"]
            case .time:
                formats = ["HH:mm:ss.SSS", "HH:mm:ss", "HH:mm"]
            case .dateTime:
                formats = [
                    "yyyy-MM-dd HH:mm:ss.SSSSSS",
                    "yyyy-MM-dd HH:mm:ss.SSS",
                    "yyyy-MM-dd HH:mm:ss",
                    "yyyy-MM-dd'T'HH:mm:ss.SSSZ",
                    "yyyy-MM-dd'T'HH:mm:ssZ",
                    "yyyy-MM-dd'T'HH:mm:ss",
                    "yyyy/MM/dd HH:mm:ss",
                    "yyyy-MM-dd"
                ]
            }
            let df = Self.parseFormatter
            for fmt in formats {
                df.dateFormat = fmt
                if let parsed = df.date(from: raw) {
                    return parsed
                }
            }
            return Date()
        }
    }

    @MainActor
    private final class DateTimePickerPopoverViewController: NSViewController {
        private let kind: TemporalPickerKind
        private let initialDate: Date
        private let onConfirm: (String?) -> Void
        private let onCancel: () -> Void

        private let graphicalPicker = NSDatePicker()
        private let textualPicker = NSDatePicker()

        init(
            kind: TemporalPickerKind,
            initialDate: Date,
            onConfirm: @escaping (String?) -> Void,
            onCancel: @escaping () -> Void
        ) {
            self.kind = kind
            self.initialDate = initialDate
            self.onConfirm = onConfirm
            self.onCancel = onCancel
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func loadView() {
            let root = NSView()
            root.translatesAutoresizingMaskIntoConstraints = false

            graphicalPicker.datePickerStyle = .clockAndCalendar
            graphicalPicker.datePickerMode = .single
            graphicalPicker.datePickerElements = kind.pickerElements
            graphicalPicker.dateValue = initialDate
            graphicalPicker.target = self
            graphicalPicker.action = #selector(graphicalChanged(_:))
            graphicalPicker.translatesAutoresizingMaskIntoConstraints = false

            textualPicker.datePickerStyle = .textFieldAndStepper
            textualPicker.datePickerMode = .single
            textualPicker.datePickerElements = kind.pickerElements
            textualPicker.dateValue = initialDate
            textualPicker.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
            textualPicker.target = self
            textualPicker.action = #selector(textualChanged(_:))
            textualPicker.translatesAutoresizingMaskIntoConstraints = false

            let nowBtn = NSButton(title: "此刻", target: self, action: #selector(selectNow))
            nowBtn.bezelStyle = .rounded
            nowBtn.controlSize = .small

            let nullBtn = NSButton(title: "NULL", target: self, action: #selector(selectNull))
            nullBtn.bezelStyle = .rounded
            nullBtn.controlSize = .small

            let cancelBtn = NSButton(title: "取消", target: self, action: #selector(cancelClicked))
            cancelBtn.bezelStyle = .rounded
            cancelBtn.controlSize = .small
            cancelBtn.keyEquivalent = "\u{1b}"

            let okBtn = NSButton(title: "好", target: self, action: #selector(confirmClicked))
            okBtn.bezelStyle = .rounded
            okBtn.controlSize = .small
            okBtn.keyEquivalent = "\r"

            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

            let buttonRow = NSStackView(views: [nowBtn, nullBtn, spacer, cancelBtn, okBtn])
            buttonRow.orientation = .horizontal
            buttonRow.spacing = 6
            buttonRow.alignment = .centerY
            buttonRow.translatesAutoresizingMaskIntoConstraints = false

            let stack = NSStackView(views: [graphicalPicker, textualPicker, buttonRow])
            stack.orientation = .vertical
            stack.alignment = .centerX
            stack.spacing = 10
            stack.translatesAutoresizingMaskIntoConstraints = false

            root.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
                stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
                stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
                stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
                buttonRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            ])

            self.view = root
        }

        @objc private func graphicalChanged(_ sender: NSDatePicker) {
            textualPicker.dateValue = sender.dateValue
        }

        @objc private func textualChanged(_ sender: NSDatePicker) {
            graphicalPicker.dateValue = sender.dateValue
        }

        @objc private func selectNow() {
            let now = Date()
            graphicalPicker.dateValue = now
            textualPicker.dateValue = now
        }

        @objc private func selectNull() {
            onConfirm(nil)
        }

        @objc private func cancelClicked() {
            onCancel()
        }

        @objc private func confirmClicked() {
            onConfirm(kind.format(textualPicker.dateValue))
        }
    }

    private final class FastGridCellView: NSTableCellView {
        var leadingInset: CGFloat = 4
        var trailingInset: CGFloat = 4
        var normalBackgroundColor: NSColor? = nil
        var normalTextColor: NSColor = .labelColor
        var isPlaceholderText: Bool = false
        var accessoryButton: NSButton?
        var onAccessoryTap: (() -> Void)?

        override var backgroundStyle: NSView.BackgroundStyle {
            didSet {
                applySelectionAppearance()
            }
        }

        func setAccessoryVisible(_ visible: Bool, onTap: (() -> Void)? = nil) {
            onAccessoryTap = visible ? onTap : nil
            if visible {
                if accessoryButton == nil {
                    let btn = NSButton(title: "···", target: self, action: #selector(handleAccessoryTap))
                    btn.bezelStyle = .inline
                    btn.isBordered = false
                    btn.wantsLayer = true
                    btn.layer?.cornerRadius = 3
                    btn.layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.45).cgColor
                    btn.font = NSFont.systemFont(ofSize: 11, weight: .bold)
                    btn.contentTintColor = .labelColor
                    btn.toolTip = "选择日期 / 时间"
                    btn.refusesFirstResponder = true
                    addSubview(btn)
                    accessoryButton = btn
                }
                accessoryButton?.isHidden = false
            } else {
                accessoryButton?.isHidden = true
            }
            needsLayout = true
            layoutSubtreeIfNeeded()
        }

        @objc private func handleAccessoryTap() {
            onAccessoryTap?()
        }

        func applySelectionAppearance() {
            guard let tf = textField, !tf.isEditable else { return }
            if backgroundStyle == .emphasized {
                if let bg = normalBackgroundColor {
                    tf.drawsBackground = true
                    tf.backgroundColor = bg.withAlphaComponent(max(bg.alphaComponent, 0.38))
                } else if tf.drawsBackground {
                    tf.drawsBackground = false
                }
                tf.textColor = isPlaceholderText
                    ? NSColor.white.withAlphaComponent(0.72)
                    : NSColor.white
            } else {
                if let bg = normalBackgroundColor {
                    tf.drawsBackground = true
                    tf.backgroundColor = bg
                } else if tf.drawsBackground {
                    tf.drawsBackground = false
                }
                tf.textColor = normalTextColor
            }
        }

        override func layout() {
            super.layout()
            guard let tf = textField else { return }
            let h: CGFloat = 17
            let y = floor((bounds.height - h) / 2.0)
            let showAccessory = (accessoryButton?.isHidden == false)
            let btnWidth: CGFloat = 22
            let extraTrailing: CGFloat = showAccessory ? (btnWidth + 4) : 0
            let w = max(0, bounds.width - leadingInset - trailingInset - extraTrailing)
            tf.frame = NSRect(x: leadingInset, y: y, width: w, height: h)
            if showAccessory, let btn = accessoryButton {
                let btnH: CGFloat = min(19, bounds.height - 4)
                let btnY = floor((bounds.height - btnH) / 2.0)
                btn.frame = NSRect(x: bounds.width - btnWidth - 2, y: btnY, width: btnWidth, height: btnH)
            }
        }

        func setFocusedCell(_ isFocused: Bool) {
            wantsLayer = true
            layer?.cornerRadius = 3
            if isFocused {
                layer?.borderWidth = 1.5
                layer?.borderColor = NSColor.controlAccentColor.cgColor
            } else {
                layer?.borderWidth = 0
                layer?.borderColor = nil
            }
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
        private static let stagedDeleteBgColor = NSColor.systemRed.withAlphaComponent(0.16)
        private static let expressionBgColor = NSColor.systemPurple.withAlphaComponent(0.14)
        private static let searchMatchBgColor = NSColor.systemYellow.withAlphaComponent(0.24)
        private static let activeSearchMatchBgColor = NSColor.systemOrange.withAlphaComponent(0.42)
        private static let selectedColumnBgColor = NSColor.controlAccentColor.withAlphaComponent(0.14)
        private static let internalCTIDColumn = "__dbx_ctid"
        private static let internalRowIDColumn = "__dbx_rowid"
        private static func isInternalRowColumn(_ name: String) -> Bool {
            name == internalCTIDColumn || name == internalRowIDColumn
        }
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
        var lastColumnComments: [String: String] = [:]
        var lastColumnTypeOverrides: [String: String] = [:]
        var lastForeignKeyTargets: [String: ForeignKeyJumpTarget] = [:]
        var selectedDataColumnIndex: Int? = nil
        var focusedDataColumnIndex: Int? = nil
        var focusedCellRow: Int? = nil
        var lastResultID: UUID?
        var lastPendingEdits: [CellCoordinate: String?] = [:]
        var lastPendingInserts: [[String?]] = []
        var lastPendingDeletes: Set<Int> = []
        var lastPendingExpressionCells: Set<CellCoordinate> = []
        var lastRowHeight: CGFloat = 25
        var lastSearchQuery: String = ""
        var lastSearchCaseSensitive: Bool = false
        var lastActiveSearchMatch: CellCoordinate? = nil
        var lastSortColumn: String? = nil
        var lastSortAscending: Bool = true
        var lastReportedSelectedRow: Int? = nil
        weak var containerView: FrozenGridContainerView?
        weak var pinnedTableView: NSTableView?
        weak var tableView: NSTableView?
        private var isSyncingSelection = false
        private var datePickerPopover: NSPopover?
        private weak var activeAccessoryCell: FastGridCellView?
        private var isCommittingDatePicker = false

        var activeTableViews: [NSTableView] {
            var list: [NSTableView] = []
            if let pinned = pinnedTableView, !pinned.tableColumns.isEmpty {
                list.append(pinned)
            }
            if let main = tableView {
                list.append(main)
            }
            return list
        }

        func reloadAllTables() {
            for tv in activeTableViews {
                tv.reloadData()
            }
        }

        func selectRowIndexesAcrossTables(_ indexes: IndexSet) {
            isSyncingSelection = true
            for tv in activeTableViews {
                tv.selectRowIndexes(indexes, byExtendingSelection: false)
            }
            isSyncingSelection = false
        }

        func deselectAllAcrossTables() {
            isSyncingSelection = true
            for tv in activeTableViews {
                tv.deselectAll(nil)
            }
            isSyncingSelection = false
        }

        private func tableAndVisualCol(forDataCol dataCol: Int) -> (NSTableView, Int)? {
            for tv in activeTableViews {
                if let visual = tableColumnIndex(forDataCol: dataCol, in: tv) {
                    return (tv, visual)
                }
            }
            return nil
        }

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
            let tables = activeTableViews
            guard !tables.isEmpty else {
                return parent.result.columns.indices.filter { idx in
                    let name = parent.result.columns[idx]
                    return !Self.isInternalRowColumn(name) && !parent.hiddenColumns.contains(name)
                }
            }
            return tables.flatMap { tv in
                tv.tableColumns.compactMap { dataColIndex(for: $0) }
            }
            .filter { $0 >= 0 && $0 < parent.result.columns.count && !Self.isInternalRowColumn(parent.result.columns[$0]) }
        }

        private func rowNumberWidth(for rowCount: Int) -> CGFloat {
            max(44, CGFloat(String(max(1, rowCount)).count * 9 + 24))
        }

        func updateRowNumberColumnWidth(rowCount: Int) {
            let w = rowNumberWidth(for: rowCount)
            for tv in activeTableViews {
                if let numCol = tv.tableColumns.first(where: { $0.identifier == Self.rowNumberColumnID }) {
                    numCol.width = w
                }
            }
            containerView?.needsLayout = true
        }

        func rebuildColumns(result: QueryResultSet) {
            guard let mainTable = tableView else { return }
            let pinnedTable = pinnedTableView

            // 保留用户在两张表中手动拖宽过的列宽
            var preservedWidths: [String: CGFloat] = [:]
            for tv in [pinnedTable, mainTable].compactMap({ $0 }) {
                for existingCol in tv.tableColumns {
                    if let oldIdx = dataColIndex(for: existingCol), oldIdx < lastColumns.count {
                        preservedWidths[lastColumns[oldIdx]] = existingCol.width
                    }
                }
                for col in tv.tableColumns {
                    tv.removeTableColumn(col)
                }
            }

            var pinnedIndices: [Int] = []
            var pinnedIndexSet = Set<Int>()
            for pinnedName in parent.pinnedColumns {
                if !Self.isInternalRowColumn(pinnedName),
                   !parent.hiddenColumns.contains(pinnedName),
                   let idx = result.columns.indices.first(where: { result.columns[$0] == pinnedName && !pinnedIndexSet.contains($0) })
                {
                    pinnedIndices.append(idx)
                    pinnedIndexSet.insert(idx)
                }
            }
            var normalIndices: [Int] = []
            for (idx, name) in result.columns.enumerated() {
                if Self.isInternalRowColumn(name) || parent.hiddenColumns.contains(name) || pinnedIndexSet.contains(idx) {
                    continue
                }
                normalIndices.append(idx)
            }

            let makeRowNumberCol: () -> NSTableColumn = {
                let numCol = NSTableColumn(identifier: Self.rowNumberColumnID)
                numCol.title = "#"
                numCol.headerCell.alignment = .right
                numCol.width = self.rowNumberWidth(for: result.rows.count)
                numCol.minWidth = 40
                numCol.maxWidth = 100
                numCol.resizingMask = [.userResizingMask]
                return numCol
            }

            let makeDataCol: (Int, Bool) -> NSTableColumn = { idx, isPinned in
                let name = result.columns[idx]
                let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("col_\(idx)"))
                let typeLabel = idx < result.columnTypes.count ? " (\(result.columnTypes[idx]))" : ""
                let pinPrefix = isPinned ? "📌 " : ""
                col.title = pinPrefix + name + typeLabel
                col.headerToolTip = self.headerToolTipText(forDataCol: idx)
                col.width = preservedWidths[name] ?? max(120, min(260, CGFloat(name.count * 10 + 70)))
                col.minWidth = 70
                col.resizingMask = [.userResizingMask]
                return col
            }

            let useFrozenPane = !pinnedIndices.isEmpty && pinnedTable != nil
            if useFrozenPane, let pinnedTable {
                // 左侧冻结区：# 序号列 + 固定列（不随横向滚动移动）
                pinnedTable.addTableColumn(makeRowNumberCol())
                for idx in pinnedIndices {
                    pinnedTable.addTableColumn(makeDataCol(idx, true))
                }
                // 右侧滚动区：未固定列
                for idx in normalIndices {
                    mainTable.addTableColumn(makeDataCol(idx, false))
                }
                containerView?.setHasFrozenColumns(true)
            } else {
                mainTable.addTableColumn(makeRowNumberCol())
                for idx in normalIndices {
                    mainTable.addTableColumn(makeDataCol(idx, false))
                }
                containerView?.setHasFrozenColumns(false)
            }

            lastColumns = result.columns
            lastColumnTypes = result.columnTypes
            lastHiddenColumns = parent.hiddenColumns
            lastPinnedColumns = parent.pinnedColumns
            lastColumnComments = parent.columnComments
            lastColumnTypeOverrides = parent.columnTypeOverrides
            lastSortColumn = nil
        }

        private func headerToolTipText(forDataCol idx: Int) -> String? {
            guard idx >= 0, idx < parent.result.columns.count else { return nil }
            let name = parent.result.columns[idx]
            let key = name.lowercased()
            let resolvedType = parent.columnTypeOverrides[key]
                ?? (idx < parent.result.columnTypes.count ? parent.result.columnTypes[idx] : "")
            let headerLine = resolvedType.isEmpty ? name : "\(name) (\(resolvedType))"
            if let comment = parent.columnComments[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !comment.isEmpty
            {
                return "\(headerLine)\n\(comment)"
            }
            return headerLine
        }

        func syncColumnHeaderToolTipsIfNeeded() {
            if lastColumnComments == parent.columnComments
                && lastColumnTypeOverrides == parent.columnTypeOverrides
            {
                return
            }
            lastColumnComments = parent.columnComments
            lastColumnTypeOverrides = parent.columnTypeOverrides
            for tv in activeTableViews {
                for tableColumn in tv.tableColumns {
                    if let idx = dataColIndex(for: tableColumn) {
                        tableColumn.headerToolTip = headerToolTipText(forDataCol: idx)
                    }
                }
            }
        }

        func syncSortIndicatorsIfNeeded() {
            if lastSortColumn == parent.sortColumn && lastSortAscending == parent.sortAscending {
                return
            }
            syncSortIndicators()
        }

        func syncSortIndicators() {
            lastSortColumn = parent.sortColumn
            lastSortAscending = parent.sortAscending
            for tv in activeTableViews {
                for tableColumn in tv.tableColumns {
                    if let idx = dataColIndex(for: tableColumn),
                       let sortCol = parent.sortColumn,
                       idx < parent.result.columns.count,
                       parent.result.columns[idx] == sortCol {
                        let img = parent.sortAscending ? Self.sortAscImage : Self.sortDescImage
                        tv.setIndicatorImage(img, in: tableColumn)
                    } else {
                        tv.setIndicatorImage(nil, in: tableColumn)
                    }
                }
            }
        }

        func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
            guard let idx = dataColIndex(for: tableColumn),
                  idx < parent.result.columns.count
            else { return }
            if NSApp.currentEvent?.modifierFlags.contains(.option) == true {
                let next: Int? = (selectedDataColumnIndex == idx) ? nil : idx
                selectDataColumn(next)
                return
            }
            guard let onSort = parent.onSortColumn else { return }
            onSort(parent.result.columns[idx])
        }

        func selectDataColumn(_ dataCol: Int?) {
            let prev = selectedDataColumnIndex
            selectedDataColumnIndex = dataCol
            var colsToReload = Set<Int>()
            if let prev { colsToReload.insert(prev) }
            if let dataCol { colsToReload.insert(dataCol) }

            if let dataCol, dataCol >= 0, dataCol < parent.result.columns.count {
                isSyncingSelection = true
                for tv in activeTableViews {
                    tv.deselectAll(nil)
                }
                isSyncingSelection = false
                if let focusTV = activeTableViews.first(where: { tableColumnIndex(forDataCol: dataCol, in: $0) != nil }) {
                    focusTV.window?.makeFirstResponder(focusTV)
                }
                lastReportedSelectedRow = nil
                if parent.selectedRowIndex != nil {
                    parent.selectedRowIndex = nil
                }
                let allRows = Array(0..<parent.result.rows.count)
                parent.onSelectionChanged?(allRows, dataCol)
            } else if prev != nil {
                parent.onSelectionChanged?([], nil)
            }

            if !colsToReload.isEmpty, totalRowCount > 0 {
                let allRowIndexes = IndexSet(integersIn: 0..<totalRowCount)
                for tv in activeTableViews {
                    let visualCols = IndexSet(colsToReload.compactMap { tableColumnIndex(forDataCol: $0, in: tv) })
                    if !visualCols.isEmpty {
                        tv.reloadData(forRowIndexes: allRowIndexes, columnIndexes: visualCols)
                    }
                }
            }
        }

        private func clearSelectedColumnIfNeeded() {
            guard let prev = selectedDataColumnIndex else { return }
            selectedDataColumnIndex = nil
            guard totalRowCount > 0 else { return }
            let allRowIndexes = IndexSet(integersIn: 0..<totalRowCount)
            for tv in activeTableViews {
                if let visualCol = tableColumnIndex(forDataCol: prev, in: tv) {
                    tv.reloadData(forRowIndexes: allRowIndexes, columnIndexes: IndexSet(integer: visualCol))
                }
            }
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
                    cell.normalTextColor = .systemGreen
                } else {
                    label.stringValue = "\(row + 1)"
                    label.font = Self.rowNumberFont
                    cell.normalTextColor = .secondaryLabelColor
                }
                cell.normalBackgroundColor = nil
                cell.isPlaceholderText = false
                cell.applySelectionAppearance()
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
                tf.onCancelInlineEdit = { [weak self] field in
                    self?.cancelInlineEdit(for: field)
                }
                cell.addSubview(tf)
                cell.textField = tf
                textField = tf
            }

            textField.rowIndex = row
            textField.colIndex = colIndex

            let coord = CellCoordinate(row: row, col: colIndex)
            let isStagedDelete = !draft && parent.pendingDeletes.contains(row)
            let isDirty = !draft && !parent.pendingEdits.isEmpty && parent.pendingEdits.keys.contains(coord)
            let isExpr = isDirty && parent.pendingExpressionCells.contains(coord)
            let displayValue: String?
            if draft {
                displayValue = effectiveValue(row: row, col: colIndex)
            } else if isDirty {
                displayValue = parent.pendingEdits[coord] ?? nil
            } else {
                displayValue = colIndex < parent.result.rows[row].count ? parent.result.rows[row][colIndex] : nil
            }

            let colName = parent.result.columns[colIndex]
            let colType = effectiveColumnType(forDataCol: colIndex)
            let lowerType = colType.lowercased()
            let isNumericCol = lowerType.contains("int") || lowerType.contains("decimal")
                || lowerType.contains("numeric") || lowerType.contains("float")
                || lowerType.contains("double") || lowerType.contains("real")
                || lowerType.contains("money") || lowerType.contains("number")
            textField.alignment = (isNumericCol && !isExpr && displayValue != nil) ? .right : .left

            let searchQ = parent.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            let isActiveMatch = !draft && !searchQ.isEmpty && parent.activeSearchMatch == coord
            let isSearchMatch: Bool = {
                guard !draft, !searchQ.isEmpty else { return false }
                let text = displayValue ?? "NULL"
                let opts: String.CompareOptions = parent.searchCaseSensitive ? [] : [.caseInsensitive]
                return text.range(of: searchQ, options: opts) != nil
            }()

            if isStagedDelete {
                cell.normalBackgroundColor = Self.stagedDeleteBgColor
            } else if draft {
                cell.normalBackgroundColor = Self.draftInsertBgColor
            } else if isActiveMatch {
                cell.normalBackgroundColor = Self.activeSearchMatchBgColor
            } else if isExpr {
                cell.normalBackgroundColor = Self.expressionBgColor
            } else if isDirty {
                cell.normalBackgroundColor = Self.dirtyBgColor
            } else if isSearchMatch {
                cell.normalBackgroundColor = Self.searchMatchBgColor
            } else if selectedDataColumnIndex == coord.col {
                cell.normalBackgroundColor = Self.selectedColumnBgColor
            } else {
                cell.normalBackgroundColor = nil
            }

            if let value = displayValue {
                if value.isEmpty && !isExpr {
                    textField.stringValue = "EMPTY"
                    textField.font = Self.nullFont
                    cell.normalTextColor = isStagedDelete
                        ? .systemRed.withAlphaComponent(0.7)
                        : (isDirty ? .systemOrange.withAlphaComponent(0.85) : .quaternaryLabelColor)
                    cell.isPlaceholderText = true
                    cell.toolTip = isStagedDelete ? "已标记待删除（空字符串 \"\"）" : "空字符串 \"\""
                } else {
                    // 超长单元格仅渲染前 200 字符并折叠换行，避免 O(N) count 扫描和 CoreText 排版大段 JSON/文本拖慢滚动
                    let formattedStr: String
                    if let cutoff = value.index(value.startIndex, offsetBy: 200, limitedBy: value.endIndex), cutoff < value.endIndex {
                        formattedStr = (String(value[..<cutoff]) + "…")
                            .replacingOccurrences(of: "\n", with: " ")
                            .replacingOccurrences(of: "\r", with: "")
                    } else if value.utf8.contains(10) || value.utf8.contains(13) {
                        formattedStr = value
                            .replacingOccurrences(of: "\n", with: " ")
                            .replacingOccurrences(of: "\r", with: "")
                    } else {
                        formattedStr = value
                    }
                    let fkTarget = (!draft && !isStagedDelete) ? parent.foreignKeyTargets[colName.lowercased()] : nil
                    var rendered = isExpr ? "ƒ \(formattedStr)" : formattedStr
                    if fkTarget != nil {
                        rendered += " ↗"
                    }

                    let cellFont = (isDirty || draft) ? Self.semiboldFont : Self.regularFont
                    textField.font = cellFont
                    let baseColor: NSColor = isStagedDelete
                        ? .systemRed
                        : (isExpr ? .systemPurple : (isDirty ? .systemOrange : (draft ? .systemGreen : (fkTarget != nil ? .linkColor : .labelColor))))
                    cell.normalTextColor = baseColor
                    cell.isPlaceholderText = false

                    if isStagedDelete {
                        textField.attributedStringValue = NSAttributedString(
                            string: rendered,
                            attributes: [
                                .font: cellFont,
                                .foregroundColor: baseColor,
                                .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                            ]
                        )
                    } else {
                        textField.stringValue = rendered
                    }

                    var tipParts: [String] = []
                    if isStagedDelete {
                        tipParts.append("已标记待删除（点击底部「提交修改」时统一执行 DELETE）")
                    }
                    if isExpr {
                        tipParts.append("SQL 表达式模式（提交时将原样写入 SQL，不加引号）")
                    }
                    if let fk = fkTarget {
                        tipParts.append("外键关联 → \(fk.referencedTable).\(fk.referencedColumn)\n按住 ⌘+点击 立即跳转筛选")
                    }
                    if let tsInfo = SmartValueInspector.detectUnixTimestamp(value, columnType: colType, columnName: colName) {
                        tipParts.append(tsInfo.tooltipText)
                    }
                    cell.toolTip = tipParts.isEmpty ? nil : tipParts.joined(separator: "\n\n")
                }
            } else {
                textField.stringValue = draft ? "DEFAULT / NULL" : "NULL"
                textField.font = Self.nullFont
                cell.normalTextColor = isStagedDelete ? .systemRed.withAlphaComponent(0.7) : .tertiaryLabelColor
                cell.isPlaceholderText = true
                cell.toolTip = isStagedDelete ? "已标记待删除" : nil
            }
            if cell !== activeAccessoryCell {
                cell.setAccessoryVisible(false)
            }
            cell.setFocusedCell(row == focusedCellRow && dataCol == focusedDataColumnIndex)
            cell.applySelectionAppearance()
            return cell
        }

        private func effectiveColumnType(forDataCol dataCol: Int) -> String {
            guard dataCol >= 0, dataCol < parent.result.columns.count else { return "" }
            let colName = parent.result.columns[dataCol].lowercased()
            if let override = parent.columnTypeOverrides[colName], !override.isEmpty {
                return override
            }
            return dataCol < parent.result.columnTypes.count ? parent.result.columnTypes[dataCol] : ""
        }

        // MARK: - 双击稳定进入单元格内联编辑

        private func temporalKind(forDataCol dataCol: Int) -> TemporalPickerKind? {
            guard dataCol >= 0, dataCol < parent.result.columnTypes.count else { return nil }
            return TemporalPickerKind.detect(from: parent.result.columnTypes[dataCol])
        }

        func clearCellUndoHistory(for textView: NSText? = nil, in window: NSWindow? = nil) {
            if let tv = textView as? NSTextView {
                tv.undoManager?.removeAllActions()
            }
            if let win = window ?? tableView?.window {
                if let editor = win.fieldEditor(false, for: nil) as? NSTextView {
                    editor.undoManager?.removeAllActions()
                }
            }
        }

        private func dismissDatePickerPopover() {
            datePickerPopover?.performClose(nil)
            datePickerPopover = nil
        }

        private func showDatePickerPopover(
            row: Int,
            dataCol: Int,
            kind: TemporalPickerKind,
            anchorView: NSView,
            cell: FastGridCellView,
            currentText: String?
        ) {
            dismissDatePickerPopover()
            let initialDate = kind.parse(currentText)
            let popover = NSPopover()
            popover.behavior = .transient
            popover.animates = true
            let vc = DateTimePickerPopoverViewController(
                kind: kind,
                initialDate: initialDate,
                onConfirm: { [weak self, weak cell] formatted in
                    guard let self else { return }
                    self.isCommittingDatePicker = true
                    self.dismissDatePickerPopover()
                    if let tf = cell?.textField as? EditableGridTextField {
                        tf.isEditable = false
                        tf.isSelectable = false
                        if let window = tf.window, window.firstResponder === tf.currentEditor() {
                            window.makeFirstResponder(self.tableView)
                        }
                    }
                    cell?.setAccessoryVisible(false)
                    if self.activeAccessoryCell === cell {
                        self.activeAccessoryCell = nil
                    }
                    self.parent.onCellEdited(row, dataCol, formatted)
                    cell?.applySelectionAppearance()
                    self.isCommittingDatePicker = false
                },
                onCancel: { [weak self] in
                    self?.dismissDatePickerPopover()
                }
            )
            popover.contentViewController = vc
            self.datePickerPopover = popover
            popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .maxY)
        }

        private final class DropdownChoicePayload: NSObject {
            let row: Int
            let dataCol: Int
            let value: String?
            init(row: Int, dataCol: Int, value: String?) {
                self.row = row
                self.dataCol = dataCol
                self.value = value
            }
        }

        private func showDropdownMenu(
            row: Int,
            dataCol: Int,
            options: [String],
            currentValue: String?,
            anchorCell: NSView
        ) {
            let menu = NSMenu()
            for opt in options {
                let item = NSMenuItem(title: opt, action: #selector(handleDropdownChoice(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = DropdownChoicePayload(row: row, dataCol: dataCol, value: opt)
                if let cur = currentValue, cur.caseInsensitiveCompare(opt) == .orderedSame {
                    item.state = .on
                }
                menu.addItem(item)
            }
            menu.addItem(.separator())
            let nullItem = NSMenuItem(title: "设为 NULL", action: #selector(handleDropdownChoice(_:)), keyEquivalent: "")
            nullItem.target = self
            nullItem.representedObject = DropdownChoicePayload(row: row, dataCol: dataCol, value: nil)
            if currentValue == nil {
                nullItem.state = .on
            }
            menu.addItem(nullItem)
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchorCell.bounds.height), in: anchorCell)
        }

        @objc private func handleDropdownChoice(_ sender: NSMenuItem) {
            guard let payload = sender.representedObject as? DropdownChoicePayload else { return }
            parent.onCellEdited(payload.row, payload.dataCol, payload.value)
        }

        private func isColumnEditable(_ dataCol: Int) -> Bool {
            guard parent.isEditable,
                  dataCol >= 0,
                  dataCol < parent.result.columns.count
            else { return false }
            let colName = parent.result.columns[dataCol]
            if Self.isInternalRowColumn(colName) { return false }
            if let allowed = parent.editableColumnNames {
                return allowed.contains(colName.lowercased())
            }
            return true
        }

        private func beginEditing(row: Int, dataCol: Int, isSingleClick: Bool = false) {
            guard isColumnEditable(dataCol),
                  row >= 0, dataCol >= 0,
                  row < totalRowCount,
                  dataCol < parent.result.columns.count,
                  let (targetTV, visualCol) = tableAndVisualCol(forDataCol: dataCol),
                  let cell = targetTV.view(atColumn: visualCol, row: row, makeIfNecessary: true) as? FastGridCellView,
                  let tf = cell.textField as? EditableGridTextField
            else {
                return
            }

            if activeAccessoryCell !== cell {
                activeAccessoryCell?.setAccessoryVisible(false)
                activeAccessoryCell = nil
            }

            let currentVal = effectiveValue(row: row, col: dataCol)
            let colName = parent.result.columns[dataCol]
            let colType = effectiveColumnType(forDataCol: dataCol)

            // ENUM / BOOLEAN 列仅在双击或键盘确认时弹出原生下拉菜单，避免单击选中行时阻塞交互
            if let options = SmartValueInspector.dropdownOptions(forColumnType: colType, isPostgreSQL: parent.isPostgreSQL) {
                if !isSingleClick {
                    showDropdownMenu(
                        row: row,
                        dataCol: dataCol,
                        options: options,
                        currentValue: currentVal,
                        anchorCell: cell
                    )
                }
                return
            }

            // 二进制 (BLOB/BYTEA) 与 MySQL SET(...) 列（含 NULL 值）不进入普通行内文本编辑，双击直接弹出智能详情编辑器
            if SmartValueInspector.isBinaryColumnType(colType)
                || SmartValueInspector.setOptions(forColumnType: colType) != nil
            {
                if !isSingleClick, let inspect = parent.onInspectCell {
                    inspect(row, dataCol, colName, colType, currentVal)
                }
                return
            }

            // 超长、多行内容双击时打开智能详情编辑器（单击仅选中行，避免误弹大窗）
            if let val = currentVal,
               (val.count > 200 || val.contains("\n") || val.contains("\r"))
            {
                if !isSingleClick, let inspect = parent.onInspectCell {
                    inspect(row, dataCol, colName, colType, val)
                }
                return
            }
            tf.wasNullBeforeEdit = (currentVal == nil)
            tf.didMutateTextDuringEdit = false
            tf.forceNullOnCommit = false
            if let val = currentVal {
                tf.stringValue = val
            } else {
                tf.stringValue = ""
            }
            tf.font = Self.regularFont
            tf.textColor = .labelColor
            tf.drawsBackground = true
            tf.backgroundColor = .textBackgroundColor

            if let kind = temporalKind(forDataCol: dataCol) {
                activeAccessoryCell = cell
                cell.setAccessoryVisible(true) { [weak self, weak cell, weak tf] in
                    guard let self, let cell else { return }
                    let text = tf?.stringValue.isEmpty == false ? tf?.stringValue : self.effectiveValue(row: row, col: dataCol)
                    let anchor: NSView = cell.accessoryButton ?? cell
                    self.showDatePickerPopover(
                        row: row,
                        dataCol: dataCol,
                        kind: kind,
                        anchorView: anchor,
                        cell: cell,
                        currentText: text
                    )
                }
            }

            tf.isEditable = true
            tf.isSelectable = true
            targetTV.window?.makeFirstResponder(tf)
            clearCellUndoHistory(for: tf.currentEditor(), in: targetTV.window)
            tf.currentEditor()?.selectAll(nil)
            installEscapeMonitor(for: tf)
        }

        func updateFocusedCell(row: Int?, dataCol: Int?) {
            let oldRow = focusedCellRow
            let oldCol = focusedDataColumnIndex
            if oldRow == row && oldCol == dataCol { return }
            focusedCellRow = row
            focusedDataColumnIndex = dataCol

            if let r = oldRow, let c = oldCol,
               let (tv, vCol) = tableAndVisualCol(forDataCol: c),
               let oldCell = tv.view(atColumn: vCol, row: r, makeIfNecessary: false) as? FastGridCellView
            {
                oldCell.setFocusedCell(false)
            }
            if let r = row, let c = dataCol,
               let (tv, vCol) = tableAndVisualCol(forDataCol: c)
            {
                tv.scrollColumnToVisible(vCol)
                tv.scrollRowToVisible(r)
                if let newCell = tv.view(atColumn: vCol, row: r, makeIfNecessary: false) as? FastGridCellView {
                    newCell.setFocusedCell(true)
                }
            }
        }

        func handleDirectSingleClick(in sourceTable: NSTableView, row: Int, visualCol: Int) {
            clearSelectedColumnIfNeeded()
            guard row >= 0, row < totalRowCount,
                  visualCol >= 0, visualCol < sourceTable.tableColumns.count
            else { return }
            guard let dataCol = dataColIndex(for: sourceTable.tableColumns[visualCol]) else {
                // Clicked the `#` row-number column: clear focused cell so Cmd+C copies full row(s)
                updateFocusedCell(row: nil, dataCol: nil)
                return
            }
            updateFocusedCell(row: row, dataCol: dataCol)
            guard parent.isEditable, parent.singleClickToEdit else { return }
            beginEditing(row: row, dataCol: dataCol, isSingleClick: true)
        }

        func handleGridKeyDown(_ event: NSEvent, in sourceTable: NSTableView) -> Bool {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let visibleCols = visibleDataColumnIndices()
            guard !visibleCols.isEmpty, totalRowCount > 0 else { return false }

            let currentRow: Int = {
                if let r = focusedCellRow, r >= 0, r < totalRowCount { return r }
                if sourceTable.selectedRow >= 0 && sourceTable.selectedRow < totalRowCount { return sourceTable.selectedRow }
                return 0
            }()

            // Left / Right Arrow -> move 2D focused cell across visible data columns
            if (event.keyCode == 123 || event.keyCode == 124) && flags.isDisjoint(with: [.command, .control, .option]) {
                let delta = event.keyCode == 124 ? 1 : -1
                let nextDataCol: Int
                if let curCol = focusedDataColumnIndex, let curIdx = visibleCols.firstIndex(of: curCol) {
                    let nextIdx = max(0, min(visibleCols.count - 1, curIdx + delta))
                    nextDataCol = visibleCols[nextIdx]
                } else {
                    nextDataCol = delta > 0 ? visibleCols[0] : visibleCols[visibleCols.count - 1]
                }
                if sourceTable.selectedRow != currentRow {
                    sourceTable.selectRowIndexes(IndexSet(integer: currentRow), byExtendingSelection: false)
                }
                updateFocusedCell(row: currentRow, dataCol: nextDataCol)
                return true
            }

            // Up / Down Arrow -> keep focused column synced when stepping rows
            if (event.keyCode == 125 || event.keyCode == 126) && flags.isDisjoint(with: [.command, .control, .option]) {
                let delta = event.keyCode == 125 ? 1 : -1
                let nextRow = max(0, min(totalRowCount - 1, currentRow + delta))
                if nextRow != currentRow {
                    sourceTable.selectRowIndexes(IndexSet(integer: nextRow), byExtendingSelection: false)
                    let col = focusedDataColumnIndex ?? visibleCols.first
                    updateFocusedCell(row: nextRow, dataCol: col)
                }
                return true
            }

            // Return / Enter -> begin inline edit on focused cell
            if (event.keyCode == 36 || event.keyCode == 76) && flags.isDisjoint(with: [.command, .control, .option]) {
                let targetCol = focusedDataColumnIndex ?? visibleCols.first
                if let col = targetCol, parent.isEditable {
                    updateFocusedCell(row: currentRow, dataCol: col)
                    beginEditing(row: currentRow, dataCol: col, isSingleClick: false)
                    return true
                }
            }

            // Space -> Quick Look (open CellDetailEditorSheet) for focused cell
            if event.keyCode == 49 && flags.isDisjoint(with: [.command, .control, .option, .shift]) {
                if let col = focusedDataColumnIndex ?? visibleCols.first,
                   col >= 0, col < parent.result.columns.count,
                   let inspect = parent.onInspectCell
                {
                    let colName = parent.result.columns[col]
                    let colType = effectiveColumnType(forDataCol: col)
                    let currentVal = effectiveValue(row: currentRow, col: col)
                    inspect(currentRow, col, colName, colType, currentVal)
                    return true
                }
            }

            // Option + Delete -> set focused cell to NULL
            if event.keyCode == 51 && flags == .option {
                if let col = focusedDataColumnIndex,
                   parent.isEditable,
                   isColumnEditable(col)
                {
                    parent.onCellEdited(currentRow, col, nil)
                    return true
                }
            }

            return false
        }

        func handleCommandClick(in sourceTable: NSTableView, row: Int, visualCol: Int) -> Bool {
            guard row >= 0, row < parent.result.rows.count,
                  visualCol >= 0, visualCol < sourceTable.tableColumns.count,
                  let dataCol = dataColIndex(for: sourceTable.tableColumns[visualCol]),
                  dataCol >= 0, dataCol < parent.result.columns.count,
                  let onJump = parent.onForeignKeyJump
            else { return false }
            let colName = parent.result.columns[dataCol]
            guard let fkTarget = parent.foreignKeyTargets[colName.lowercased()],
                  let rawValue = effectiveValue(row: row, col: dataCol)
            else { return false }
            onJump(fkTarget, rawValue)
            return true
        }

        @objc func handleDoubleClick(_ sender: Any?) {
            guard let sourceTable = (sender as? NSTableView) ?? tableView else { return }
            let clickedRow = sourceTable.clickedRow
            let clickedCol = sourceTable.clickedColumn
            guard clickedRow >= 0,
                  clickedCol >= 0,
                  clickedCol < sourceTable.tableColumns.count,
                  let dataCol = dataColIndex(for: sourceTable.tableColumns[clickedCol])
            else { return }
            beginEditing(row: clickedRow, dataCol: dataCol)
        }

        private var isCancelingInlineEdit: Bool = false
        private weak var activeEditingField: EditableGridTextField?
        private var escapeKeyMonitor: Any?

        private func installEscapeMonitor(for tf: EditableGridTextField) {
            removeEscapeMonitor()
            activeEditingField = tf
            escapeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == 53,
                      let self,
                      let field = self.activeEditingField,
                      field.currentEditor() != nil
                else {
                    return event
                }
                self.cancelInlineEdit(for: field)
                return nil
            }
        }

        private func removeEscapeMonitor() {
            if let monitor = escapeKeyMonitor {
                NSEvent.removeMonitor(monitor)
                escapeKeyMonitor = nil
            }
            activeEditingField = nil
        }

        private func cancelInlineEdit(for tf: EditableGridTextField) {
            removeEscapeMonitor()
            guard tf.rowIndex >= 0, tf.colIndex >= 0 else { return }
            isCancelingInlineEdit = true
            let originalVal = effectiveValue(row: tf.rowIndex, col: tf.colIndex)
            let restoredDisplay = originalVal ?? (isDraftRow(tf.rowIndex) ? "DEFAULT / NULL" : "NULL")
            if let editor = tf.currentEditor() {
                editor.string = restoredDisplay
            }
            tf.abortEditing()
            tf.isEditable = false
            tf.isSelectable = false
            tf.stringValue = restoredDisplay
            tf.font = originalVal != nil ? Self.regularFont : Self.nullFont
            if let cell = tf.superview as? FastGridCellView {
                cell.normalTextColor = originalVal != nil ? .labelColor : .tertiaryLabelColor
                cell.isPlaceholderText = (originalVal == nil)
                cell.setAccessoryVisible(false)
                if activeAccessoryCell === cell {
                    activeAccessoryCell = nil
                }
                cell.applySelectionAppearance()
            }
            dismissDatePickerPopover()
            tf.window?.makeFirstResponder(tableView)
            DispatchQueue.main.async { [weak self] in
                self?.isCancelingInlineEdit = false
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard let tf = control as? EditableGridTextField,
                  tf.rowIndex >= 0,
                  tf.colIndex >= 0
            else {
                return false
            }

            let isEscapeCommand = commandSelector == #selector(NSResponder.cancelOperation(_:))
                || (commandSelector == #selector(NSResponder.complete(_:)) && NSApp.currentEvent?.keyCode == 53)
                || (NSApp.currentEvent?.type == .keyDown && NSApp.currentEvent?.keyCode == 53)
            if isEscapeCommand {
                cancelInlineEdit(for: tf)
                return true
            }

            let step: Int
            if commandSelector == #selector(NSResponder.insertTab(_:)) {
                step = 1
            } else if commandSelector == #selector(NSResponder.insertBacktab(_:)) {
                step = -1
            } else {
                return false
            }

            // 跨冻结列与滚动列统一按视觉顺序 Tab 跳转
            let dataVisualCols: [(table: NSTableView, visual: Int, data: Int)] = activeTableViews.flatMap { tv in
                tv.tableColumns.enumerated().compactMap { idx, col in
                    guard let dataCol = dataColIndex(for: col) else { return nil }
                    return (tv, idx, dataCol)
                }
            }
            guard let currentPos = dataVisualCols.firstIndex(where: { $0.data == tf.colIndex }) else {
                return false
            }

            var targetRow = tf.rowIndex
            var targetPos = currentPos + step
            if targetPos >= dataVisualCols.count {
                if targetRow + 1 < totalRowCount {
                    targetRow += 1
                    targetPos = 0
                } else {
                    tf.window?.makeFirstResponder(tableView)
                    return true
                }
            } else if targetPos < 0 {
                if targetRow > 0 {
                    targetRow -= 1
                    targetPos = dataVisualCols.count - 1
                } else {
                    tf.window?.makeFirstResponder(tableView)
                    return true
                }
            }

            let targetEntry = dataVisualCols[targetPos]
            dismissDatePickerPopover()
            tf.window?.makeFirstResponder(targetEntry.table)
            DispatchQueue.main.async { [weak self, weak targetTV = targetEntry.table] in
                guard let self, let targetTV,
                      targetRow >= 0, targetRow < self.totalRowCount,
                      targetEntry.visual < targetTV.tableColumns.count
                else { return }
                self.selectRowIndexesAcrossTables(IndexSet(integer: targetRow))
                targetTV.scrollRowToVisible(targetRow)
                targetTV.scrollColumnToVisible(targetEntry.visual)
                self.beginEditing(row: targetRow, dataCol: targetEntry.data)
            }
            return true
        }

        func controlTextDidChange(_ obj: Notification) {
            if let tf = obj.object as? EditableGridTextField {
                tf.didMutateTextDuringEdit = true
            }
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            removeEscapeMonitor()
            guard let tf = obj.object as? EditableGridTextField else { return }
            clearCellUndoHistory(
                for: obj.userInfo?["NSFieldEditor"] as? NSText ?? tf.currentEditor(),
                in: tf.window
            )
            tf.isEditable = false
            tf.isSelectable = false

            if isCommittingDatePicker {
                return
            }
            let movement = obj.userInfo?["NSTextMovement"] as? Int
            let isEscEvent = NSApp.currentEvent?.type == .keyDown && NSApp.currentEvent?.keyCode == 53
            if isCancelingInlineEdit || movement == NSTextMovement.cancel.rawValue || isEscEvent {
                isCancelingInlineEdit = false
                if tf.rowIndex >= 0, tf.colIndex >= 0 {
                    let originalVal = effectiveValue(row: tf.rowIndex, col: tf.colIndex)
                    let restoredDisplay = originalVal ?? (isDraftRow(tf.rowIndex) ? "DEFAULT / NULL" : "NULL")
                    tf.stringValue = restoredDisplay
                    tf.font = originalVal != nil ? Self.regularFont : Self.nullFont
                    if let cell = tf.superview as? FastGridCellView {
                        cell.normalTextColor = originalVal != nil ? .labelColor : .tertiaryLabelColor
                        cell.isPlaceholderText = (originalVal == nil)
                        cell.setAccessoryVisible(false)
                        if activeAccessoryCell === cell {
                            activeAccessoryCell = nil
                        }
                        cell.applySelectionAppearance()
                    }
                }
                dismissDatePickerPopover()
                return
            }

            if let cell = tf.superview as? FastGridCellView {
                if datePickerPopover?.isShown != true {
                    cell.setAccessoryVisible(false)
                    if activeAccessoryCell === cell {
                        activeAccessoryCell = nil
                    }
                }
                cell.applySelectionAppearance()
            }

            guard tf.rowIndex >= 0, tf.colIndex >= 0 else { return }
            let raw = tf.stringValue
            let shouldWriteNull = tf.forceNullOnCommit || (tf.wasNullBeforeEdit && raw.isEmpty && !tf.didMutateTextDuringEdit)
            tf.forceNullOnCommit = false
            if shouldWriteNull {
                tf.stringValue = isDraftRow(tf.rowIndex) ? "DEFAULT / NULL" : "NULL"
                tf.font = Self.nullFont
                if let cell = tf.superview as? FastGridCellView {
                    cell.normalTextColor = .tertiaryLabelColor
                    cell.isPlaceholderText = true
                    cell.applySelectionAppearance()
                } else {
                    tf.textColor = .tertiaryLabelColor
                }
                parent.onCellEdited(tf.rowIndex, tf.colIndex, nil)
                return
            }
            parent.onCellEdited(tf.rowIndex, tf.colIndex, raw)
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncingSelection,
                  let sourceTable = notification.object as? NSTableView
            else { return }
            clearSelectedColumnIfNeeded()
            let indexes = sourceTable.selectedRowIndexes
            isSyncingSelection = true
            for tv in activeTableViews where tv !== sourceTable {
                if tv.selectedRowIndexes != indexes {
                    tv.selectRowIndexes(indexes, byExtendingSelection: false)
                }
            }
            isSyncingSelection = false

            let row = sourceTable.selectedRow
            let next: Int? = row >= 0 ? row : nil
            lastReportedSelectedRow = next
            if parent.selectedRowIndex != next {
                parent.selectedRowIndex = next
            }
            let selectedRows = indexes
                .filter { $0 >= 0 && $0 < parent.result.rows.count }
                .sorted()
            let clickedCol = sourceTable.clickedColumn
            let dataCol: Int? = (clickedCol >= 0 && clickedCol < sourceTable.tableColumns.count)
                ? dataColIndex(for: sourceTable.tableColumns[clickedCol])
                : nil
            parent.onSelectionChanged?(selectedRows, dataCol)
        }

        // MARK: - 分离式右键菜单（行菜单 / 单元格菜单）

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            if let pinnedHeader = pinnedTableView?.headerView, menu === pinnedHeader.menu {
                populateHeaderMenu(menu, for: pinnedHeader)
                return
            }
            if let mainHeader = tableView?.headerView, menu === mainHeader.menu {
                populateHeaderMenu(menu, for: mainHeader)
                return
            }
            let sourceTable: NSTableView? = (menu === pinnedTableView?.menu) ? pinnedTableView : tableView
            guard let tableView = sourceTable else { return }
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
                if !clickedIsDraft,
                   dataCol >= 0, dataCol < parent.result.columns.count,
                   let cellValue = effectiveValue(row: clickedRow, col: dataCol)
                {
                    let colName = parent.result.columns[dataCol]
                    let shortVal = cellValue.count > 20 ? String(cellValue.prefix(18)) + "…" : cellValue
                    var addedJumpSection = false

                    if let fkTarget = parent.foreignKeyTargets[colName.lowercased()], parent.onForeignKeyJump != nil {
                        let fkItem = NSMenuItem(
                            title: "↗ 跳转到外键表 \(fkTarget.referencedTable)（\(fkTarget.referencedColumn) = \(shortVal)）",
                            action: #selector(jumpForeignKeyClickedCell(_:)),
                            keyEquivalent: ""
                        )
                        fkItem.target = self
                        fkItem.representedObject = ForeignKeyJumpPayload(target: fkTarget, value: cellValue)
                        menu.addItem(fkItem)
                        addedJumpSection = true
                    }

                    if parent.onJumpToTableWithValue != nil {
                        let jumpOtherItem = NSMenuItem(
                            title: "按值「\(shortVal)」跳转筛选其他表…",
                            action: #selector(jumpToTableClickedCell(_:)),
                            keyEquivalent: ""
                        )
                        jumpOtherItem.target = self
                        jumpOtherItem.representedObject = JumpToTablePayload(columnName: colName, value: cellValue)
                        menu.addItem(jumpOtherItem)
                        addedJumpSection = true
                    }

                    if addedJumpSection {
                        menu.addItem(.separator())
                    }
                }

                let colEditable = isColumnEditable(dataCol)
                let inspectTitle = colEditable ? "查看 / 编辑单元格详情…" : "查看单元格详情 (JSON/文本)…"
                let inspectItem = NSMenuItem(title: inspectTitle, action: #selector(inspectClickedCell(_:)), keyEquivalent: "")
                inspectItem.target = self
                inspectItem.representedObject = (clickedRow, dataCol)
                menu.addItem(inspectItem)

                if colEditable {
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

                if parent.isEditable, clickedRow >= 0, clickedRow < parent.result.rows.count {
                    menu.addItem(.separator())

                    let coord = CellCoordinate(row: clickedRow, col: dataCol)
                    let cellIsDirty = parent.pendingEdits.keys.contains(coord)
                    let rowHasEdits = parent.pendingEdits.keys.contains(where: { $0.row == clickedRow })
                        || parent.pendingDeletes.contains(clickedRow)

                    if cellIsDirty, parent.onRevertCellEdit != nil {
                        let revCell = NSMenuItem(title: "还原此单元格修改", action: #selector(revertClickedCellEdit(_:)), keyEquivalent: "")
                        revCell.target = self
                        revCell.representedObject = coord
                        menu.addItem(revCell)
                    }
                    if rowHasEdits, parent.onRevertRowEdits != nil {
                        let revRow = NSMenuItem(title: "还原整行所有修改", action: #selector(revertClickedRowEdits(_:)), keyEquivalent: "")
                        revRow.target = self
                        revRow.representedObject = clickedRow
                        menu.addItem(revRow)
                    }

                    if parent.onSetCellExpression != nil {
                        let exprSubItem = NSMenuItem(title: "设为 SQL 表达式", action: nil, keyEquivalent: "")
                        let exprMenu = NSMenu(title: "设为 SQL 表达式")
                        for expr in ["NOW()", "CURRENT_TIMESTAMP", "DEFAULT", "UUID()"] {
                            let item = NSMenuItem(title: expr, action: #selector(applyCellExpressionPreset(_:)), keyEquivalent: "")
                            item.target = self
                            item.representedObject = (coord, expr)
                            exprMenu.addItem(item)
                        }
                        exprMenu.addItem(.separator())
                        let customExpr = NSMenuItem(title: "自定义 SQL 表达式…", action: #selector(promptCustomCellExpression(_:)), keyEquivalent: "")
                        customExpr.target = self
                        customExpr.representedObject = coord
                        exprMenu.addItem(customExpr)
                        exprSubItem.submenu = exprMenu
                        menu.addItem(exprSubItem)
                    }

                    if targetRows.count > 1, parent.onBatchSetColumnValue != nil || parent.onFillDownColumn != nil {
                        let batchSubItem = NSMenuItem(title: "批量编辑选中 \(targetRows.count) 行此列", action: nil, keyEquivalent: "")
                        let batchMenu = NSMenu(title: "批量编辑")
                        if parent.onFillDownColumn != nil {
                            let fillDown = NSMenuItem(title: "向下填充首行值", action: #selector(fillDownClickedColumn(_:)), keyEquivalent: "")
                            fillDown.target = self
                            fillDown.representedObject = ColumnInPayload(col: dataCol, rows: targetRows)
                            batchMenu.addItem(fillDown)
                        }
                        if parent.onBatchSetColumnValue != nil {
                            let setNull = NSMenuItem(title: "批量设为 NULL", action: #selector(batchSetColumnNull(_:)), keyEquivalent: "")
                            setNull.target = self
                            setNull.representedObject = ColumnInPayload(col: dataCol, rows: targetRows)
                            batchMenu.addItem(setNull)

                            let setVal = NSMenuItem(title: "批量设为指定值…", action: #selector(batchSetColumnCustomValue(_:)), keyEquivalent: "")
                            setVal.target = self
                            setVal.representedObject = ColumnInPayload(col: dataCol, rows: targetRows)
                            batchMenu.addItem(setVal)
                        }
                        batchSubItem.submenu = batchMenu
                        menu.addItem(batchSubItem)
                    }

                    if parent.onStageDeleteRows != nil {
                        let allStaged = targetRows.allSatisfy { parent.pendingDeletes.contains($0) }
                        let stageTitle = allStaged
                            ? (targetRows.count > 1 ? "取消暂存删除 (\(targetRows.count) 行)" : "取消暂存删除")
                            : (targetRows.count > 1 ? "标记暂存删除 (\(targetRows.count) 行)" : "标记暂存删除（随提交统一删除）")
                        let stageDelItem = NSMenuItem(title: stageTitle, action: #selector(stageDeleteClickedRows(_:)), keyEquivalent: "")
                        stageDelItem.target = self
                        stageDelItem.representedObject = targetRows
                        menu.addItem(stageDelItem)
                    }
                }

                if dataCol >= 0, dataCol < parent.result.columns.count, parent.onQuickFilter != nil {
                    let colName = parent.result.columns[dataCol]
                    let cellVal = clickedRow >= 0 ? effectiveValue(row: clickedRow, col: dataCol) : nil
                    menu.addItem(.separator())
                    let filterSubItem = NSMenuItem(title: "按此列快速筛选", action: nil, keyEquivalent: "")
                    let filterMenu = NSMenu(title: "快速筛选")
                    if let val = cellVal {
                        let shortVal = val.count > 24 ? String(val.prefix(24)) + "…" : val
                        let eqItem = NSMenuItem(title: "\(colName) = '\(shortVal)'", action: #selector(applyQuickFilterAction(_:)), keyEquivalent: "")
                        eqItem.target = self
                        eqItem.representedObject = (colName, TableFilterOperator.equals, val)
                        filterMenu.addItem(eqItem)

                        let neqItem = NSMenuItem(title: "\(colName) != '\(shortVal)'", action: #selector(applyQuickFilterAction(_:)), keyEquivalent: "")
                        neqItem.target = self
                        neqItem.representedObject = (colName, TableFilterOperator.notEquals, val)
                        filterMenu.addItem(neqItem)
                    }
                    let isNullItem = NSMenuItem(title: "\(colName) IS NULL", action: #selector(applyQuickFilterAction(_:)), keyEquivalent: "")
                    isNullItem.target = self
                    isNullItem.representedObject = (colName, TableFilterOperator.isNull, "")
                    filterMenu.addItem(isNullItem)

                    let isNotNullItem = NSMenuItem(title: "\(colName) IS NOT NULL", action: #selector(applyQuickFilterAction(_:)), keyEquivalent: "")
                    isNotNullItem.target = self
                    isNotNullItem.representedObject = (colName, TableFilterOperator.isNotNull, "")
                    filterMenu.addItem(isNotNullItem)

                    filterSubItem.submenu = filterMenu
                    menu.addItem(filterSubItem)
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
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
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

        func copyCurrentSelectionAsTSV(in sourceTable: NSTableView, forceFullRows: Bool = false) {
            if let selCol = selectedDataColumnIndex,
               selCol >= 0, selCol < parent.result.columns.count
            {
                let lines = (0..<parent.result.rows.count).map { rowIdx in
                    effectiveValue(row: rowIdx, col: selCol) ?? "NULL"
                }
                guard !lines.isEmpty else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
                return
            }
            let selected = sourceTable.selectedRowIndexes
            let rowIndices = Array(selected).filter { $0 >= 0 && $0 < totalRowCount }
            guard !rowIndices.isEmpty else { return }
            if !forceFullRows,
               rowIndices.count == 1,
               let focusedCol = focusedDataColumnIndex,
               focusedCol >= 0, focusedCol < parent.result.columns.count
            {
                let val = effectiveValue(row: rowIndices[0], col: focusedCol) ?? "NULL"
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(val, forType: .string)
                return
            }
            let visibleCols = visibleDataColumnIndices()
            let lines: [String] = rowIndices.map { rowIdx in
                visibleCols.map { colIdx in
                    effectiveValue(row: rowIdx, col: colIdx) ?? "NULL"
                }.joined(separator: "\t")
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        }

        // MARK: - 表头右键菜单（排序、选列、复制列值、筛选、自适应列宽、固定/隐藏）

        private func populateHeaderMenu(_ menu: NSMenu, for headerView: NSTableHeaderView) {
            guard let tv = headerView.tableView else { return }
            let screenPoint = NSEvent.mouseLocation
            let windowPoint = headerView.window?.convertPoint(fromScreen: screenPoint) ?? .zero
            let localPoint = headerView.convert(windowPoint, from: nil)
            let visualCol = headerView.column(at: localPoint)

            if visualCol < 0 || visualCol >= tv.tableColumns.count
                || tv.tableColumns[visualCol].identifier == Self.rowNumberColumnID
            {
                let fitAll = NSMenuItem(title: "自动调整所有列宽", action: #selector(headerAutoFitAllColumns(_:)), keyEquivalent: "")
                fitAll.target = self
                menu.addItem(fitAll)
                if !parent.hiddenColumns.isEmpty, parent.onShowAllColumns != nil {
                    let showAll = NSMenuItem(title: "显示全部隐藏列 (\(parent.hiddenColumns.count))", action: #selector(headerShowAllColumns(_:)), keyEquivalent: "")
                    showAll.target = self
                    menu.addItem(showAll)
                }
                return
            }

            let tableColumn = tv.tableColumns[visualCol]
            guard let dataCol = dataColIndex(for: tableColumn),
                  dataCol < parent.result.columns.count
            else { return }
            let colName = parent.result.columns[dataCol]
            let isCurrentSortCol = (parent.sortColumn == colName)

            // 1. 排序
            let ascItem = NSMenuItem(title: "升序排列", action: #selector(headerSortAscending(_:)), keyEquivalent: "")
            ascItem.target = self
            ascItem.representedObject = colName
            ascItem.state = (isCurrentSortCol && parent.sortAscending) ? .on : .off
            menu.addItem(ascItem)

            let descItem = NSMenuItem(title: "降序排列", action: #selector(headerSortDescending(_:)), keyEquivalent: "")
            descItem.target = self
            descItem.representedObject = colName
            descItem.state = (isCurrentSortCol && !parent.sortAscending) ? .on : .off
            menu.addItem(descItem)

            let clearSortItem = NSMenuItem(title: "不排序", action: #selector(headerClearSort(_:)), keyEquivalent: "")
            clearSortItem.target = self
            clearSortItem.isEnabled = (parent.sortColumn != nil)
            menu.addItem(clearSortItem)

            menu.addItem(.separator())

            // 2. 选择列与复制
            let isSelectedCol = (selectedDataColumnIndex == dataCol)
            let selectColTitle = isSelectedCol ? "取消选择此列" : "选择此列 (⌥+点击表头)"
            let selectColItem = NSMenuItem(title: selectColTitle, action: #selector(headerToggleSelectColumn(_:)), keyEquivalent: "")
            selectColItem.target = self
            selectColItem.representedObject = dataCol
            selectColItem.state = isSelectedCol ? .on : .off
            menu.addItem(selectColItem)

            let copyColNameItem = NSMenuItem(title: "复制列名", action: #selector(copyClickedColumnName(_:)), keyEquivalent: "")
            copyColNameItem.target = self
            copyColNameItem.representedObject = dataCol
            menu.addItem(copyColNameItem)

            let copyColValuesItem = NSMenuItem(title: "复制列值", action: #selector(headerCopyColumnValues(_:)), keyEquivalent: "")
            copyColValuesItem.target = self
            copyColValuesItem.representedObject = dataCol
            copyColValuesItem.isEnabled = !parent.result.rows.isEmpty
            menu.addItem(copyColValuesItem)

            let copyDistinctItem = NSMenuItem(title: "复制列值（去重）", action: #selector(headerCopyDistinctColumnValues(_:)), keyEquivalent: "")
            copyDistinctItem.target = self
            copyDistinctItem.representedObject = dataCol
            copyDistinctItem.isEnabled = !parent.result.rows.isEmpty
            menu.addItem(copyDistinctItem)

            let copySQLInItem = NSMenuItem(title: "复制为 SQL IN 列表", action: #selector(headerCopyColumnValuesSQLIn(_:)), keyEquivalent: "")
            copySQLInItem.target = self
            copySQLInItem.representedObject = dataCol
            copySQLInItem.isEnabled = !parent.result.rows.isEmpty
            menu.addItem(copySQLInItem)

            // 3. 按列筛选
            if parent.onFilterByColumn != nil {
                menu.addItem(.separator())
                let filterItem = NSMenuItem(title: "按此列筛选…", action: #selector(headerFilterByColumn(_:)), keyEquivalent: "")
                filterItem.target = self
                filterItem.representedObject = colName
                menu.addItem(filterItem)
            }

            // 4. 列宽、固定、隐藏
            menu.addItem(.separator())

            let fitOne = NSMenuItem(title: "自适应当前列宽", action: #selector(headerAutoFitColumn(_:)), keyEquivalent: "")
            fitOne.target = self
            fitOne.representedObject = dataCol
            menu.addItem(fitOne)

            let fitAll = NSMenuItem(title: "自适应所有列宽", action: #selector(headerAutoFitAllColumns(_:)), keyEquivalent: "")
            fitAll.target = self
            menu.addItem(fitAll)

            if parent.onTogglePinColumn != nil {
                let isPinned = parent.pinnedColumns.contains(colName)
                let pinItem = NSMenuItem(
                    title: isPinned ? "取消固定此列" : "固定（冻结）此列",
                    action: #selector(headerTogglePinColumn(_:)),
                    keyEquivalent: ""
                )
                pinItem.target = self
                pinItem.representedObject = colName
                menu.addItem(pinItem)
            }

            if parent.onHideColumn != nil {
                let hideItem = NSMenuItem(title: "隐藏此列", action: #selector(headerHideColumn(_:)), keyEquivalent: "")
                hideItem.target = self
                hideItem.representedObject = colName
                menu.addItem(hideItem)
            }

            if !parent.hiddenColumns.isEmpty, parent.onShowAllColumns != nil {
                let showAll = NSMenuItem(title: "显示全部隐藏列 (\(parent.hiddenColumns.count))", action: #selector(headerShowAllColumns(_:)), keyEquivalent: "")
                showAll.target = self
                menu.addItem(showAll)
            }
        }

        @objc private func headerSortAscending(_ sender: NSMenuItem) {
            guard let colName = sender.representedObject as? String else { return }
            if let setSort = parent.onSetSortColumn {
                setSort(colName, true)
            } else {
                parent.onSortColumn?(colName)
            }
        }

        @objc private func headerSortDescending(_ sender: NSMenuItem) {
            guard let colName = sender.representedObject as? String else { return }
            if let setSort = parent.onSetSortColumn {
                setSort(colName, false)
            } else {
                parent.onSortColumn?(colName)
            }
        }

        @objc private func headerClearSort(_ sender: NSMenuItem) {
            parent.onSetSortColumn?(nil, true)
        }

        @objc private func headerToggleSelectColumn(_ sender: NSMenuItem) {
            guard let dataCol = sender.representedObject as? Int else { return }
            let next: Int? = (selectedDataColumnIndex == dataCol) ? nil : dataCol
            selectDataColumn(next)
        }

        @objc private func headerCopyColumnValues(_ sender: NSMenuItem) {
            guard let dataCol = sender.representedObject as? Int,
                  dataCol >= 0, dataCol < parent.result.columns.count
            else { return }
            let lines = (0..<parent.result.rows.count).map { rowIdx in
                effectiveValue(row: rowIdx, col: dataCol) ?? "NULL"
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        }

        @objc private func headerCopyDistinctColumnValues(_ sender: NSMenuItem) {
            guard let dataCol = sender.representedObject as? Int,
                  dataCol >= 0, dataCol < parent.result.columns.count
            else { return }
            var seen = Set<String>()
            var uniqueLines: [String] = []
            for rowIdx in 0..<parent.result.rows.count {
                let val = effectiveValue(row: rowIdx, col: dataCol) ?? "NULL"
                if seen.insert(val).inserted {
                    uniqueLines.append(val)
                }
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(uniqueLines.joined(separator: "\n"), forType: .string)
        }

        @objc private func headerCopyColumnValuesSQLIn(_ sender: NSMenuItem) {
            guard let dataCol = sender.representedObject as? Int,
                  dataCol >= 0, dataCol < parent.result.columns.count
            else { return }
            let colType = effectiveColumnType(forDataCol: dataCol).lowercased()
            let isNumericType = colType.contains("int") || colType.contains("decimal")
                || colType.contains("numeric") || colType.contains("float")
                || colType.contains("double") || colType.contains("real")
            var seen = Set<String>()
            var items: [String] = []
            for rowIdx in 0..<parent.result.rows.count {
                guard let val = effectiveValue(row: rowIdx, col: dataCol) else { continue }
                guard seen.insert(val).inserted else { continue }
                if isNumericType && Decimal(string: val) != nil {
                    items.append(val)
                } else {
                    let escaped = val.replacingOccurrences(of: "'", with: "''")
                    items.append("'\(escaped)'")
                }
            }
            guard !items.isEmpty else { return }
            let sqlIn = "(\(items.joined(separator: ", ")))"
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(sqlIn, forType: .string)
        }

        @objc private func headerFilterByColumn(_ sender: NSMenuItem) {
            guard let colName = sender.representedObject as? String else { return }
            parent.onFilterByColumn?(colName)
        }

        private func autoFitWidth(for tableColumn: NSTableColumn, dataCol: Int) {
            let headerFont = NSFont.systemFont(ofSize: 12, weight: .medium)
            let headerWidth = (tableColumn.title as NSString).size(withAttributes: [.font: headerFont]).width + 36
            var maxWidth = headerWidth
            let sampleLimit = min(parent.result.rows.count, 200)
            let cellAttrs: [NSAttributedString.Key: Any] = [.font: Self.regularFont]
            for rowIdx in 0..<sampleLimit {
                let raw = effectiveValue(row: rowIdx, col: dataCol) ?? "NULL"
                let snippet = raw.count > 120 ? String(raw.prefix(120)) + "…" : raw
                let singleLine = snippet.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: "")
                let w = (singleLine as NSString).size(withAttributes: cellAttrs).width + 24
                if w > maxWidth {
                    maxWidth = w
                }
            }
            tableColumn.width = min(480, max(70, ceil(maxWidth)))
        }

        @objc private func headerAutoFitColumn(_ sender: NSMenuItem) {
            guard let dataCol = sender.representedObject as? Int else { return }
            for tv in activeTableViews {
                if let visualCol = tableColumnIndex(forDataCol: dataCol, in: tv),
                   visualCol < tv.tableColumns.count
                {
                    autoFitWidth(for: tv.tableColumns[visualCol], dataCol: dataCol)
                }
            }
        }

        @objc private func headerAutoFitAllColumns(_ sender: NSMenuItem) {
            for tv in activeTableViews {
                for tableColumn in tv.tableColumns {
                    if let dataCol = dataColIndex(for: tableColumn) {
                        autoFitWidth(for: tableColumn, dataCol: dataCol)
                    }
                }
            }
        }

        @objc private func headerTogglePinColumn(_ sender: NSMenuItem) {
            guard let colName = sender.representedObject as? String else { return }
            parent.onTogglePinColumn?(colName)
        }

        @objc private func headerHideColumn(_ sender: NSMenuItem) {
            guard let colName = sender.representedObject as? String else { return }
            if let selCol = selectedDataColumnIndex,
               selCol < parent.result.columns.count,
               parent.result.columns[selCol] == colName
            {
                selectedDataColumnIndex = nil
            }
            parent.onHideColumn?(colName)
        }

        @objc private func headerShowAllColumns(_ sender: NSMenuItem) {
            parent.onShowAllColumns?()
        }

        func pasteFromPasteboard(in sourceTable: NSTableView) {
            guard parent.isEditable,
                  let tsv = NSPasteboard.general.string(forType: .string),
                  !tsv.isEmpty
            else { return }
            let startRow = sourceTable.selectedRow >= 0 ? sourceTable.selectedRow : 0
            let clickedVisualCol = sourceTable.clickedColumn >= 0 ? sourceTable.clickedColumn : 0
            let startCol: Int = {
                if clickedVisualCol >= 0, clickedVisualCol < sourceTable.tableColumns.count {
                    let colID = sourceTable.tableColumns[clickedVisualCol].identifier.rawValue
                    if colID.hasPrefix("col_"), let idx = Int(colID.dropFirst(4)) {
                        return idx
                    }
                }
                return visibleDataColumnIndices().first ?? 0
            }()
            parent.onPasteTSV?(startRow, startCol, tsv)
        }

        @objc private func revertClickedCellEdit(_ sender: NSMenuItem) {
            guard let coord = sender.representedObject as? CellCoordinate else { return }
            parent.onRevertCellEdit?(coord.row, coord.col)
        }

        @objc private func revertClickedRowEdits(_ sender: NSMenuItem) {
            guard let row = sender.representedObject as? Int else { return }
            parent.onRevertRowEdits?(row)
        }

        @objc private func applyCellExpressionPreset(_ sender: NSMenuItem) {
            guard let pair = sender.representedObject as? (CellCoordinate, String) else { return }
            parent.onSetCellExpression?(pair.0.row, pair.0.col, pair.1)
        }

        @objc private func promptCustomCellExpression(_ sender: NSMenuItem) {
            guard let coord = sender.representedObject as? CellCoordinate else { return }
            let alert = NSAlert()
            alert.messageText = "设置 SQL 表达式"
            alert.informativeText = "输入将原样写入 UPDATE 语句的 SQL 表达式（不加引号），例如 NOW()、CURRENT_TIMESTAMP、UUID() 或 col + 1："
            alert.addButton(withTitle: "确定")
            alert.addButton(withTitle: "取消")
            let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
            tf.placeholderString = "NOW()"
            tf.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            alert.accessoryView = tf
            if alert.runModal() == .alertFirstButtonReturn {
                let expr = tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !expr.isEmpty {
                    parent.onSetCellExpression?(coord.row, coord.col, expr)
                }
            }
        }

        @objc private func fillDownClickedColumn(_ sender: NSMenuItem) {
            guard let payload = sender.representedObject as? ColumnInPayload else { return }
            parent.onFillDownColumn?(payload.rows, payload.col)
        }

        @objc private func batchSetColumnNull(_ sender: NSMenuItem) {
            guard let payload = sender.representedObject as? ColumnInPayload else { return }
            parent.onBatchSetColumnValue?(payload.rows, payload.col, nil)
        }

        @objc private func batchSetColumnCustomValue(_ sender: NSMenuItem) {
            guard let payload = sender.representedObject as? ColumnInPayload else { return }
            let alert = NSAlert()
            alert.messageText = "批量设置列值（共 \(payload.rows.count) 行）"
            alert.informativeText = "输入要批量写入的字面量值："
            alert.addButton(withTitle: "应用到暂存区")
            alert.addButton(withTitle: "取消")
            let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
            tf.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            alert.accessoryView = tf
            if alert.runModal() == .alertFirstButtonReturn {
                parent.onBatchSetColumnValue?(payload.rows, payload.col, tf.stringValue)
            }
        }

        @objc private func stageDeleteClickedRows(_ sender: NSMenuItem) {
            guard let rowIndices = sender.representedObject as? [Int], !rowIndices.isEmpty else { return }
            parent.onStageDeleteRows?(rowIndices)
        }

        @objc private func applyQuickFilterAction(_ sender: NSMenuItem) {
            guard let payload = sender.representedObject as? (String, TableFilterOperator, String) else { return }
            parent.onQuickFilter?(payload.0, payload.1, payload.2)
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

        @objc private func jumpForeignKeyClickedCell(_ sender: NSMenuItem) {
            guard let payload = sender.representedObject as? ForeignKeyJumpPayload else { return }
            parent.onForeignKeyJump?(payload.target, payload.value)
        }

        @objc private func jumpToTableClickedCell(_ sender: NSMenuItem) {
            guard let payload = sender.representedObject as? JumpToTablePayload else { return }
            parent.onJumpToTableWithValue?(payload.columnName, payload.value)
        }
    }
}

@MainActor
private final class ForeignKeyJumpPayload: NSObject {
    let target: ForeignKeyJumpTarget
    let value: String

    init(target: ForeignKeyJumpTarget, value: String) {
        self.target = target
        self.value = value
    }
}

@MainActor
private final class JumpToTablePayload: NSObject {
    let columnName: String
    let value: String

    init(columnName: String, value: String) {
        self.columnName = columnName
        self.value = value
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
