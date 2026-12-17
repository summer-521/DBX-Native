import AppKit
import SwiftUI

/// High-performance native AppKit SQL editor (`NSTextView`) with:
/// - Clipped side-by-side line-number gutter
/// - Crisp high-contrast Light/Dark SQL syntax highlighting
/// - Real-time context-aware SQL auto-completion popup (keywords, functions, tables, views, columns, `table.` dot-completion)
/// - Execute selected SQL only when text is selected (`⌘↩`)
struct SQLTextEditor: NSViewRepresentable {
    @Binding var text: String
    var completionItems: [SQLCompletionItem] = []
    var columnsByTable: [String: [ColumnMetadata]] = [:]
    var onRequestTableColumns: ((String) -> Void)? = nil
    var onExecute: (String?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.masksToBounds = true

        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let textView = ExecutableSQLTextView(frame: .zero)
        textView.delegate = context.coordinator
        textView.onExecute = makeExecuteClosure(for: textView)
        textView.isCompletionVisible = { [weak coordinator = context.coordinator] in
            coordinator?.isCompletionVisible ?? false
        }
        textView.onMoveCompletion = { [weak coordinator = context.coordinator] delta in
            coordinator?.moveCompletionSelection(delta: delta)
        }
        textView.onAcceptCompletion = { [weak coordinator = context.coordinator, weak textView] in
            guard let coordinator, let textView else { return false }
            return coordinator.acceptCurrentCompletion(in: textView)
        }
        textView.onDismissCompletion = { [weak coordinator = context.coordinator] in
            coordinator?.dismissCompletion()
        }
        textView.onTriggerCompletion = { [weak coordinator = context.coordinator, weak textView] in
            guard let coordinator, let textView else { return }
            coordinator.updateCompletion(for: textView, force: true)
        }

        textView.isEditable = true
        textView.isSelectable = true
        textView.allowsUndo = true
        textView.isRichText = false
        textView.usesFindBar = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.font = Coordinator.baseFont
        textView.textColor = .labelColor
        textView.typingAttributes = [
            .font: Coordinator.baseFont,
            .foregroundColor: NSColor.labelColor,
        ]
        textView.backgroundColor = .textBackgroundColor
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude)
        textView.postsFrameChangedNotifications = true

        textView.string = text
        context.coordinator.applySQLHighlighting(to: textView)
        scrollView.documentView = textView

        let gutterView = LineNumberGutterView(textView: textView, scrollView: scrollView)
        gutterView.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(gutterView)
        container.addSubview(scrollView)

        NSLayoutConstraint.activate([
            gutterView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            gutterView.topAnchor.constraint(equalTo: container.topAnchor),
            gutterView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            gutterView.widthAnchor.constraint(equalToConstant: 36),

            scrollView.leadingAnchor.constraint(equalTo: gutterView.trailingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: container.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        context.coordinator.textView = textView
        context.coordinator.gutterView = gutterView

        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.syncGutter(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.syncGutter(_:)),
            name: NSView.frameDidChangeNotification,
            object: textView
        )

        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let textView = context.coordinator.textView else { return }
        context.coordinator.parent = self
        textView.onExecute = makeExecuteClosure(for: textView)

        if textView.string != text {
            let selected = textView.selectedRange()
            textView.string = text
            context.coordinator.applySQLHighlighting(to: textView)
            let clamped = NSRange(
                location: min(selected.location, (text as NSString).length),
                length: 0
            )
            textView.setSelectedRange(clamped)
            context.coordinator.gutterView?.needsDisplay = true
        }

        context.coordinator.refreshCompletionIfPending(for: textView)
    }

    private func makeExecuteClosure(for textView: ExecutableSQLTextView) -> () -> Void {
        { [weak textView] in
            guard let tv = textView else { return }
            let range = tv.selectedRange()
            if range.length > 0 {
                let selected = (tv.string as NSString).substring(with: range)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !selected.isEmpty {
                    onExecute(selected)
                    return
                }
            }
            onExecute(nil)
        }
    }

    final class ExecutableSQLTextView: NSTextView {
        var onExecute: (() -> Void)?
        var isCompletionVisible: (() -> Bool)?
        var onMoveCompletion: ((Int) -> Void)?
        var onAcceptCompletion: (() -> Bool)?
        var onDismissCompletion: (() -> Void)?
        var onTriggerCompletion: (() -> Void)?

        override func keyDown(with event: NSEvent) {
            // Cmd + Return -> Execute SQL (or selected SQL)
            if event.modifierFlags.contains(.command), event.keyCode == 36 {
                onDismissCompletion?()
                onExecute?()
                return
            }

            // Ctrl + Space / Option + Space / Option + Esc -> Force trigger completion popup
            if (event.modifierFlags.contains(.control) && event.keyCode == 49)
                || (event.modifierFlags.contains(.option) && (event.keyCode == 49 || event.keyCode == 53)) {
                onTriggerCompletion?()
                return
            }

            if isCompletionVisible?() == true {
                switch event.keyCode {
                case 125: // Down arrow
                    onMoveCompletion?(1)
                    return
                case 126: // Up arrow
                    onMoveCompletion?(-1)
                    return
                case 36, 48: // Return or Tab
                    if onAcceptCompletion?() == true {
                        return
                    }
                case 53: // Escape
                    onDismissCompletion?()
                    return
                default:
                    break
                }
            }

            super.keyDown(with: event)
        }

        override func mouseDown(with event: NSEvent) {
            onDismissCompletion?()
            super.mouseDown(with: event)
        }

        override func resignFirstResponder() -> Bool {
            onDismissCompletion?()
            return super.resignFirstResponder()
        }
    }

    // MARK: - Clipped Line-Number Gutter

    final class LineNumberGutterView: NSView {
        weak var textView: NSTextView?
        weak var scrollView: NSScrollView?
        private let lineFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)

        override var isFlipped: Bool { true }

        init(textView: NSTextView, scrollView: NSScrollView) {
            self.textView = textView
            self.scrollView = scrollView
            super.init(frame: .zero)
            self.wantsLayer = true
            self.layer?.masksToBounds = true
        }

        @available(*, unavailable)
        required init(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let textView,
                  let scrollView,
                  let layoutManager = textView.layoutManager,
                  let textContainer = textView.textContainer
            else { return }

            NSColor.controlBackgroundColor.withAlphaComponent(0.35).setFill()
            dirtyRect.fill()

            NSColor.separatorColor.withAlphaComponent(0.35).setFill()
            NSRect(x: bounds.width - 0.5, y: dirtyRect.minY, width: 0.5, height: dirtyRect.height).fill()

            let visibleRect = scrollView.contentView.bounds
            let glyphRange = layoutManager.glyphRange(forBoundingRect: visibleRect, in: textContainer)
            let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)

            let nsString = textView.string as NSString
            var lineNumber = 1
            if charRange.location > 0 {
                nsString.enumerateSubstrings(
                    in: NSRange(location: 0, length: min(charRange.location, nsString.length)),
                    options: [.byLines, .substringNotRequired]
                ) { _, _, _, _ in
                    lineNumber += 1
                }
            }

            let attrs: [NSAttributedString.Key: Any] = [
                .font: lineFont,
                .foregroundColor: NSColor.secondaryLabelColor.withAlphaComponent(0.7),
            ]

            let yOffset = textView.textContainerInset.height - visibleRect.origin.y
            var index = charRange.location
            let end = NSMaxRange(charRange)

            if nsString.length == 0 {
                let label = "1" as NSString
                let size = label.size(withAttributes: attrs)
                label.draw(at: NSPoint(x: bounds.width - size.width - 8, y: yOffset), withAttributes: attrs)
                return
            }

            while index <= end && index <= nsString.length {
                if index == nsString.length {
                    if nsString.length > 0 && nsString.character(at: nsString.length - 1) == 10 {
                        let extraRect = layoutManager.extraLineFragmentRect
                        if extraRect.height > 0 {
                            let label = "\(lineNumber)" as NSString
                            let size = label.size(withAttributes: attrs)
                            let y = yOffset + extraRect.minY + (extraRect.height - size.height) / 2
                            label.draw(at: NSPoint(x: bounds.width - size.width - 8, y: y), withAttributes: attrs)
                        }
                    }
                    break
                }

                let lineRange = nsString.lineRange(for: NSRange(location: index, length: 0))
                let lineGlyphRange = layoutManager.glyphRange(forCharacterRange: lineRange, actualCharacterRange: nil)
                if lineGlyphRange.location != NSNotFound && lineGlyphRange.location < layoutManager.numberOfGlyphs {
                    let lineRect = layoutManager.lineFragmentRect(forGlyphAt: lineGlyphRange.location, effectiveRange: nil, withoutAdditionalLayout: true)
                    let label = "\(lineNumber)" as NSString
                    let size = label.size(withAttributes: attrs)
                    let y = yOffset + lineRect.minY + (lineRect.height - size.height) / 2
                    if y + size.height >= 0 && y <= bounds.height {
                        label.draw(at: NSPoint(x: bounds.width - size.width - 8, y: y), withAttributes: attrs)
                    }
                }

                lineNumber += 1
                index = NSMaxRange(lineRange)
            }
        }
    }

    // MARK: - Floating Auto-Completion Popup Panel

    @MainActor
    final class SQLCompletionPopupController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private let panel: NSPanel
        private let tableView: NSTableView
        private let scrollView: NSScrollView
        private var items: [SQLCompletionItem] = []
        var onAccept: ((SQLCompletionItem) -> Void)?

        private static let rowID = NSUserInterfaceItemIdentifier("SQLCompletionRow")
        private static let monoFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        private static let badgeFont = NSFont.systemFont(ofSize: 9.5, weight: .bold)
        private static let detailFont = NSFont.systemFont(ofSize: 10.5, weight: .regular)

        var isVisible: Bool {
            panel.isVisible && !items.isEmpty
        }

        var selectedItem: SQLCompletionItem? {
            let row = tableView.selectedRow
            guard row >= 0, row < items.count else { return items.first }
            return items[row]
        }

        override init() {
            panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: true
            )
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.level = .floating
            panel.collectionBehavior = [.transient, .ignoresCycle]
            panel.hidesOnDeactivate = true

            let effect = NSVisualEffectView()
            effect.material = .popover
            effect.state = .active
            effect.wantsLayer = true
            effect.layer?.cornerRadius = 8
            effect.layer?.masksToBounds = true
            effect.layer?.borderWidth = 1
            effect.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.4).cgColor

            scrollView = NSScrollView()
            scrollView.hasVerticalScroller = true
            scrollView.hasHorizontalScroller = false
            scrollView.autohidesScrollers = true
            scrollView.drawsBackground = false
            scrollView.borderType = .noBorder
            scrollView.translatesAutoresizingMaskIntoConstraints = false

            tableView = NSTableView()
            tableView.style = .plain
            tableView.headerView = nil
            tableView.rowHeight = 26
            tableView.intercellSpacing = NSSize(width: 0, height: 0)
            tableView.backgroundColor = .clear
            tableView.selectionHighlightStyle = .regular
            tableView.allowsMultipleSelection = false
            tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("col"))
            col.width = 330
            col.resizingMask = .autoresizingMask
            tableView.addTableColumn(col)

            scrollView.documentView = tableView
            effect.addSubview(scrollView)
            NSLayoutConstraint.activate([
                scrollView.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
                scrollView.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
                scrollView.topAnchor.constraint(equalTo: effect.topAnchor, constant: 6),
                scrollView.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -6),
            ])
            panel.contentView = effect

            super.init()

            tableView.dataSource = self
            tableView.delegate = self
            tableView.target = self
            tableView.doubleAction = #selector(handleDoubleClick(_:))
        }

        func show(items: [SQLCompletionItem], near caretScreenRect: NSRect, parentWindow: NSWindow?) {
            self.items = items
            guard !items.isEmpty else {
                hide()
                return
            }
            tableView.reloadData()
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            tableView.scrollRowToVisible(0)

            let width: CGFloat = 330
            let height = min(CGFloat(items.count) * 26 + 12, 246)
            let screenFrame = parentWindow?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

            var originX = caretScreenRect.minX
            if originX + width > screenFrame.maxX - 8 {
                originX = max(screenFrame.minX + 8, screenFrame.maxX - width - 8)
            }

            var originY = caretScreenRect.minY - height - 4
            if originY < screenFrame.minY + 8 {
                originY = min(screenFrame.maxY - height - 8, caretScreenRect.maxY + 4)
            }

            panel.setFrame(NSRect(x: originX, y: originY, width: width, height: height), display: true)
            if let parentWindow, panel.parent !== parentWindow {
                parentWindow.addChildWindow(panel, ordered: .above)
            }
            panel.orderFront(nil)
        }

        func hide() {
            items = []
            if let parent = panel.parent {
                parent.removeChildWindow(panel)
            }
            panel.orderOut(nil)
        }

        func moveSelection(delta: Int) {
            guard !items.isEmpty else { return }
            let current = max(0, tableView.selectedRow)
            let next = (current + delta + items.count) % items.count
            tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
            tableView.scrollRowToVisible(next)
        }

        @objc private func handleDoubleClick(_ sender: Any?) {
            let row = tableView.clickedRow
            guard row >= 0, row < items.count else { return }
            onAccept?(items[row])
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            items.count
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard row < items.count else { return nil }
            let item = items[row]

            let cell: CompletionCellView
            if let reused = tableView.makeView(withIdentifier: Self.rowID, owner: self) as? CompletionCellView {
                cell = reused
            } else {
                cell = CompletionCellView()
                cell.identifier = Self.rowID
            }
            cell.configure(with: item, monoFont: Self.monoFont, badgeFont: Self.badgeFont, detailFont: Self.detailFont)
            return cell
        }

        private final class CompletionCellView: NSTableCellView {
            private let badgeLabel = NSTextField(labelWithString: "")
            private let titleLabel = NSTextField(labelWithString: "")
            private let detailLabel = NSTextField(labelWithString: "")
            private var badgeTint: NSColor = .systemBlue

            override var backgroundStyle: NSView.BackgroundStyle {
                didSet {
                    applyHighlightStyle()
                }
            }

            override init(frame frameRect: NSRect) {
                super.init(frame: frameRect)
                badgeLabel.alignment = .center
                badgeLabel.wantsLayer = true
                badgeLabel.layer?.cornerRadius = 4
                badgeLabel.layer?.masksToBounds = true
                badgeLabel.translatesAutoresizingMaskIntoConstraints = false

                titleLabel.lineBreakMode = .byTruncatingTail
                titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                titleLabel.translatesAutoresizingMaskIntoConstraints = false

                detailLabel.alignment = .right
                detailLabel.lineBreakMode = .byTruncatingTail
                detailLabel.setContentHuggingPriority(.required, for: .horizontal)
                detailLabel.translatesAutoresizingMaskIntoConstraints = false

                addSubview(badgeLabel)
                addSubview(titleLabel)
                addSubview(detailLabel)

                NSLayoutConstraint.activate([
                    badgeLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
                    badgeLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
                    badgeLabel.widthAnchor.constraint(equalToConstant: 18),
                    badgeLabel.heightAnchor.constraint(equalToConstant: 16),

                    titleLabel.leadingAnchor.constraint(equalTo: badgeLabel.trailingAnchor, constant: 7),
                    titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

                    detailLabel.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 8),
                    detailLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
                    detailLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
                ])
            }

            @available(*, unavailable)
            required init(coder: NSCoder) {
                fatalError("init(coder:) has not been implemented")
            }

            func configure(with item: SQLCompletionItem, monoFont: NSFont, badgeFont: NSFont, detailFont: NSFont) {
                badgeLabel.stringValue = item.kind.badgeText
                badgeLabel.font = badgeFont
                badgeTint = switch item.kind {
                case .keyword: .systemBlue
                case .function: .systemPurple
                case .table: .systemGreen
                case .view: .systemTeal
                case .column: .systemOrange
                case .database: .systemIndigo
                }

                titleLabel.stringValue = item.text
                titleLabel.font = monoFont

                detailLabel.stringValue = item.detail ?? item.kind.defaultDetail
                detailLabel.font = detailFont

                applyHighlightStyle()
            }

            private func applyHighlightStyle() {
                if backgroundStyle == .emphasized {
                    badgeLabel.textColor = .white
                    badgeLabel.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.22).cgColor
                    titleLabel.textColor = .white
                    detailLabel.textColor = NSColor.white.withAlphaComponent(0.85)
                } else {
                    badgeLabel.textColor = badgeTint
                    badgeLabel.layer?.backgroundColor = badgeTint.withAlphaComponent(0.16).cgColor
                    titleLabel.textColor = .labelColor
                    detailLabel.textColor = .secondaryLabelColor
                }
            }
        }
    }

    // MARK: - Coordinator (Highlighting + Context-Aware Completion)

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: SQLTextEditor
        weak var textView: ExecutableSQLTextView?
        weak var gutterView: LineNumberGutterView?

        private let popup = SQLCompletionPopupController()
        private var currentReplacementRange: NSRange = NSRange(location: NSNotFound, length: 0)
        private var pendingDotQualifier: String?
        private var isProgrammaticEdit = false

        var isCompletionVisible: Bool {
            popup.isVisible
        }

        static let baseFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        static let boldFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold)

        private static func adaptiveColor(light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) -> NSColor {
            NSColor(name: nil) { appearance in
                let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                let c = isDark ? dark : light
                return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1.0)
            }
        }

        private static let keywordColor = adaptiveColor(light: (0.0, 0.20, 0.70), dark: (0.42, 0.71, 1.0))
        private static let identifierColor = adaptiveColor(light: (0.04, 0.33, 0.41), dark: (0.49, 0.88, 0.76))
        private static let stringColor = adaptiveColor(light: (0.02, 0.49, 0.09), dark: (0.52, 0.91, 0.62))
        private static let numberColor = adaptiveColor(light: (0.43, 0.17, 0.62), dark: (0.82, 0.66, 1.0))

        private static let sqlKeywords: [String] = [
            "SELECT", "FROM", "WHERE", "INSERT", "INTO", "VALUES", "UPDATE", "SET",
            "DELETE", "CREATE", "ALTER", "DROP", "TABLE", "INDEX", "VIEW", "JOIN",
            "LEFT", "RIGHT", "INNER", "OUTER", "FULL", "CROSS", "ON", "GROUP", "BY",
            "ORDER", "ASC", "DESC", "LIMIT", "OFFSET", "AND", "OR", "NOT", "NULL",
            "IS", "IN", "AS", "DISTINCT", "HAVING", "UNION", "ALL", "BEGIN", "COMMIT",
            "ROLLBACK", "EXPLAIN", "ANALYZE", "SHOW", "DESCRIBE", "USE", "LIKE",
            "ILIKE", "BETWEEN", "CASE", "WHEN", "THEN", "ELSE", "END", "PRIMARY",
            "KEY", "FOREIGN", "REFERENCES", "DEFAULT", "EXISTS", "TRUNCATE",
            "DATABASE", "SCHEMA", "COMMENT", "WITH", "RETURNING", "ON CONFLICT",
        ]

        private static let sqlFunctions: [String] = [
            "COUNT()", "SUM()", "AVG()", "MIN()", "MAX()", "COALESCE()", "NOW()",
            "CURRENT_TIMESTAMP", "CONCAT()", "SUBSTRING()", "TRIM()", "LOWER()",
            "UPPER()", "LENGTH()", "DATE_FORMAT()", "CAST()", "ROUND()", "IFNULL()",
        ]

        private static let builtInCompletionItems: [SQLCompletionItem] = {
            let kws = sqlKeywords.map { SQLCompletionItem(text: $0, kind: .keyword, detail: "关键字") }
            let fns = sqlFunctions.map { SQLCompletionItem(text: $0, kind: .function, detail: "函数") }
            return kws + fns
        }()

        private static let keywordRegex: NSRegularExpression? = {
            let pattern = "\\b(\(sqlKeywords.filter { !$0.contains(" ") }.joined(separator: "|")))\\b"
            return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        }()

        private static let numberRegex = try? NSRegularExpression(pattern: "\\b\\d+(?:\\.\\d+)?\\b", options: [])
        private static let identifierRegex = try? NSRegularExpression(pattern: "`[^`]*`|\"[^\"]*\"", options: [])
        private static let stringRegex = try? NSRegularExpression(pattern: "'(?:''|[^'])*'", options: [])
        private static let lineCommentRegex = try? NSRegularExpression(pattern: "--[^\\n]*", options: [])
        private static let blockCommentRegex = try? NSRegularExpression(pattern: "/\\*[\\s\\S]*?\\*/", options: [])
        private static let dotRegex = try? NSRegularExpression(pattern: "([A-Za-z0-9_`\"]+)\\.([A-Za-z0-9_]*)$", options: [])
        private static let wordRegex = try? NSRegularExpression(pattern: "([A-Za-z0-9_]+)$", options: [])

        init(_ parent: SQLTextEditor) {
            self.parent = parent
            super.init()
            popup.onAccept = { [weak self] item in
                guard let self, let tv = self.textView else { return }
                self.insertCompletion(item, in: tv)
            }
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        @objc func syncGutter(_ notification: Notification) {
            gutterView?.needsDisplay = true
        }

        func dismissCompletion() {
            pendingDotQualifier = nil
            popup.hide()
        }

        func moveCompletionSelection(delta: Int) {
            popup.moveSelection(delta: delta)
        }

        func acceptCurrentCompletion(in textView: NSTextView) -> Bool {
            guard popup.isVisible, let item = popup.selectedItem else { return false }
            insertCompletion(item, in: textView)
            return true
        }

        private func insertCompletion(_ item: SQLCompletionItem, in textView: NSTextView) {
            let nsString = textView.string as NSString
            guard currentReplacementRange.location != NSNotFound,
                  NSMaxRange(currentReplacementRange) <= nsString.length
            else {
                popup.hide()
                return
            }

            isProgrammaticEdit = true
            let replacement = item.text
            if textView.shouldChangeText(in: currentReplacementRange, replacementString: replacement) {
                textView.replaceCharacters(in: currentReplacementRange, with: replacement)
                textView.didChangeText()
                var newCursor = currentReplacementRange.location + (replacement as NSString).length
                if replacement.hasSuffix("()") {
                    newCursor -= 1
                }
                textView.setSelectedRange(NSRange(location: newCursor, length: 0))
            }
            isProgrammaticEdit = false
            pendingDotQualifier = nil
            popup.hide()
            parent.text = textView.string
            applySQLHighlighting(to: textView)
            gutterView?.needsDisplay = true
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
            applySQLHighlighting(to: textView)
            gutterView?.needsDisplay = true

            if !isProgrammaticEdit {
                updateCompletion(for: textView, force: false)
            }
        }

        func refreshCompletionIfPending(for textView: NSTextView) {
            guard let qualifier = pendingDotQualifier else { return }
            if parent.columnsByTable[qualifier.lowercased()] != nil {
                updateCompletion(for: textView, force: true)
            }
        }

        func updateCompletion(for textView: NSTextView, force: Bool) {
            if textView.hasMarkedText() {
                popup.hide()
                return
            }

            let selected = textView.selectedRange()
            guard selected.length == 0 else {
                popup.hide()
                return
            }

            let nsString = textView.string as NSString
            let cursor = min(selected.location, nsString.length)
            let prefix = nsString.substring(to: cursor)
            let prefixNS = prefix as NSString
            let prefixRange = NSRange(location: 0, length: prefixNS.length)

            var candidates: [SQLCompletionItem] = []
            var partial = ""
            var replaceRange = NSRange(location: cursor, length: 0)

            // 1. Dot-triggered completion (`table.` or `db.`)
            if let dotRegex = Self.dotRegex,
               let match = dotRegex.firstMatch(in: prefix, range: prefixRange),
               match.numberOfRanges >= 3 {
                let rawQualifier = prefixNS.substring(with: match.range(at: 1))
                let qualifier = rawQualifier.trimmingCharacters(in: CharacterSet(charactersIn: "`\""))
                let partialRange = match.range(at: 2)
                partial = prefixNS.substring(with: partialRange)
                replaceRange = partialRange

                if let cols = parent.columnsByTable[qualifier.lowercased()] {
                    pendingDotQualifier = nil
                    candidates = cols.map {
                        SQLCompletionItem(text: $0.name, kind: .column, detail: $0.dataType)
                    }
                } else {
                    pendingDotQualifier = qualifier
                    parent.onRequestTableColumns?(qualifier)
                }

                // Also offer tables/views if qualifier looks like database/schema
                let tableMatches = parent.completionItems.filter { $0.kind == .table || $0.kind == .view }
                candidates.append(contentsOf: tableMatches)
            } else if let wordRegex = Self.wordRegex,
                      let match = wordRegex.firstMatch(in: prefix, range: prefixRange),
                      match.numberOfRanges >= 2 {
                pendingDotQualifier = nil
                let wordRange = match.range(at: 1)
                partial = prefixNS.substring(with: wordRange)
                replaceRange = wordRange
                candidates = rankedContextCandidates(beforeTokenOffset: wordRange.location, in: prefix)
            } else if force {
                pendingDotQualifier = nil
                partial = ""
                replaceRange = NSRange(location: cursor, length: 0)
                candidates = rankedContextCandidates(beforeTokenOffset: cursor, in: prefix)
            } else {
                dismissCompletion()
                return
            }

            let filtered = filterAndDeduplicate(candidates: candidates, partial: partial, force: force)
            if filtered.isEmpty {
                popup.hide()
                return
            }
            if !force && filtered.count == 1 && filtered[0].text.caseInsensitiveCompare(partial) == .orderedSame {
                popup.hide()
                return
            }

            currentReplacementRange = replaceRange
            let anchorLoc = replaceRange.location
            let caretScreenRect = textView.firstRect(forCharacterRange: NSRange(location: anchorLoc, length: 0), actualRange: nil)
            popup.show(items: filtered, near: caretScreenRect, parentWindow: textView.window)
        }

        private func rankedContextCandidates(beforeTokenOffset offset: Int, in prefix: String) -> [SQLCompletionItem] {
            let before = (prefix as NSString).substring(to: max(0, offset))
            let prevWord = before
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",();")))
                .last?
                .uppercased() ?? ""

            let tableContextKeywords: Set<String> = ["FROM", "JOIN", "INTO", "UPDATE", "TABLE", "DESCRIBE", "DESC", "TRUNCATE"]
            let columnContextKeywords: Set<String> = ["SELECT", "WHERE", "AND", "OR", "ON", "SET", "BY", "HAVING", "ORDER", "GROUP"]

            let priorityOrder: [SQLCompletionKind]
            if tableContextKeywords.contains(prevWord) {
                priorityOrder = [.table, .view, .database, .keyword, .column, .function]
            } else if columnContextKeywords.contains(prevWord) {
                priorityOrder = [.column, .function, .table, .view, .keyword, .database]
            } else {
                priorityOrder = [.keyword, .table, .view, .column, .function, .database]
            }

            let all = parent.completionItems + Self.builtInCompletionItems
            return all.sorted { lhs, rhs in
                let lRank = priorityOrder.firstIndex(of: lhs.kind) ?? 99
                let rRank = priorityOrder.firstIndex(of: rhs.kind) ?? 99
                if lRank != rRank { return lRank < rRank }
                return lhs.text.localizedCaseInsensitiveCompare(rhs.text) == .orderedAscending
            }
        }

        private func filterAndDeduplicate(candidates: [SQLCompletionItem], partial: String, force: Bool) -> [SQLCompletionItem] {
            let query = partial.lowercased()
            if query.isEmpty && !force && pendingDotQualifier == nil {
                return []
            }

            var seen = Set<String>()
            var prefixMatches: [SQLCompletionItem] = []
            var containsMatches: [SQLCompletionItem] = []

            for item in candidates {
                guard seen.insert(item.id).inserted else { continue }
                if query.isEmpty {
                    prefixMatches.append(item)
                } else {
                    let lower = item.text.lowercased()
                    if lower.hasPrefix(query) {
                        prefixMatches.append(item)
                    } else if lower.contains(query) {
                        containsMatches.append(item)
                    }
                }
            }

            return Array((prefixMatches + containsMatches).prefix(30))
        }

        func applySQLHighlighting(to textView: NSTextView) {
            guard let storage = textView.textStorage else { return }
            let fullString = textView.string
            let fullRange = NSRange(location: 0, length: (fullString as NSString).length)

            storage.beginEditing()
            storage.setAttributes([
                .font: Self.baseFont,
                .foregroundColor: NSColor.labelColor,
            ], range: fullRange)

            if let regex = Self.keywordRegex {
                for match in regex.matches(in: fullString, range: fullRange) {
                    storage.addAttributes([
                        .font: Self.boldFont,
                        .foregroundColor: Self.keywordColor,
                    ], range: match.range)
                }
            }
            if let regex = Self.numberRegex {
                for match in regex.matches(in: fullString, range: fullRange) {
                    storage.addAttribute(.foregroundColor, value: Self.numberColor, range: match.range)
                }
            }
            if let regex = Self.identifierRegex {
                for match in regex.matches(in: fullString, range: fullRange) {
                    storage.addAttribute(.foregroundColor, value: Self.identifierColor, range: match.range)
                }
            }
            if let regex = Self.stringRegex {
                for match in regex.matches(in: fullString, range: fullRange) {
                    storage.addAttribute(.foregroundColor, value: Self.stringColor, range: match.range)
                }
            }
            if let regex = Self.lineCommentRegex {
                for match in regex.matches(in: fullString, range: fullRange) {
                    storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: match.range)
                }
            }
            if let regex = Self.blockCommentRegex {
                for match in regex.matches(in: fullString, range: fullRange) {
                    storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: match.range)
                }
            }
            storage.endEditing()

            textView.typingAttributes = [
                .font: Self.baseFont,
                .foregroundColor: NSColor.labelColor,
            ]
        }
    }
}

/// 轻量级 SQL 格式化器（用于一键整理常见 SELECT / UPDATE / DELETE / INSERT 语句）
enum SQLFormatter {
    private static let majorClauses = [
        "LEFT OUTER JOIN", "RIGHT OUTER JOIN", "INNER JOIN", "LEFT JOIN", "RIGHT JOIN",
        "ORDER BY", "GROUP BY", "UNION ALL", "INSERT INTO", "DELETE FROM",
        "SELECT", "FROM", "WHERE", "HAVING", "LIMIT", "OFFSET", "VALUES", "SET", "JOIN", "UNION",
    ]

    static func format(_ raw: String) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")

        guard !collapsed.isEmpty else { return raw }
        var result = collapsed

        for clause in majorClauses {
            let pattern = "(?i)\\s+\\b(\(NSRegularExpression.escapedPattern(for: clause)))\\b"
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(location: 0, length: (result as NSString).length)
                result = regex.stringByReplacingMatches(
                    in: result,
                    range: range,
                    withTemplate: "\n\(clause)"
                )
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
    }
}
