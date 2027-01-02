import AppKit
import SwiftUI

/// High-performance native AppKit SQL editor (`NSTextView`) with:
/// - Clipped side-by-side line-number gutter
/// - Crisp high-contrast Light/Dark SQL syntax highlighting
/// - Real-time context-aware SQL auto-completion popup (keywords, functions, tables, views, columns, `table.` dot-completion)
/// - Execute selected SQL only when text is selected (`⌘↩`)
struct SQLTextEditor: NSViewRepresentable {
    @Binding var text: String
    var tabID: UUID? = nil
    var engine: DatabaseEngine = .mysql
    var controller: SQLEditorController? = nil
    var fontSize: CGFloat = 12
    var fontFamily: String = ""
    var onAdjustFontSize: ((Int) -> Void)? = nil
    var wordWrapEnabled: Bool = true
    var autoCompletionEnabled: Bool = true
    var autoClosePairs: Bool = true
    var autoSpaceAfterCompletion: Bool = true
    var functionCompletionWithParams: Bool = true
    var autoAddTableAlias: Bool = false
    var preferredTableAlias: String = ""
    var diagnosticsEnabled: Bool = true
    var snippets: [SQLSnippet] = []
    var completionItems: [SQLCompletionItem] = []
    var columnsByTable: [String: [ColumnMetadata]] = [:]
    var onAnalyzeDiagnostics: (@Sendable (String) -> [SQLDiagnostic])? = nil
    var onRequestTableColumns: ((String) -> Void)? = nil
    var onSelectionChange: ((String) -> Void)? = nil
    var onExecuteAll: (() -> Void)? = nil
    var onExplain: ((String?) -> Void)? = nil
    var onExecute: (String?) -> Void

    static func resolveFont(family: String, size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let trimmed = family.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let traits: NSFontTraitMask = (weight == .semibold || weight == .bold) ? .boldFontMask : []
            if let font = NSFontManager.shared.font(withFamily: trimmed, traits: traits, weight: weight == .semibold ? 7 : 5, size: size) {
                return font
            }
            if let font = NSFont(name: trimmed, size: size) {
                return font
            }
        }
        return NSFont.monospacedSystemFont(ofSize: size, weight: weight)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.masksToBounds = true

        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = !wordWrapEnabled
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor
        scrollView.contentView.drawsBackground = true
        scrollView.contentView.backgroundColor = .textBackgroundColor
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let textView = ExecutableSQLTextView(frame: .zero)
        textView.delegate = context.coordinator
        textView.textStorage?.delegate = context.coordinator
        textView.autoClosePairsEnabled = autoClosePairs
        if let tabID, let controller {
            textView.customUndoManager = controller.undoManager(for: tabID)
        }
        wireCallbacks(for: textView, coordinator: context.coordinator)

        textView.isEditable = true
        textView.isSelectable = true
        textView.allowsUndo = true
        textView.isRichText = false
        textView.usesFindBar = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        let initialFont = Self.resolveFont(family: fontFamily, size: fontSize, weight: .regular)
        textView.font = initialFont
        textView.textColor = .labelColor
        textView.typingAttributes = [
            .font: initialFont,
            .foregroundColor: NSColor.labelColor,
        ]
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.minSize = NSSize(width: 0, height: 120)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        applyWordWrap(wordWrapEnabled, to: textView, scrollView: scrollView)
        textView.postsFrameChangedNotifications = true

        textView.string = text
        scrollView.documentView = textView
        context.coordinator.applySQLHighlighting(to: textView, visibleOnly: true)

        let gutterView = LineNumberGutterView(textView: textView, scrollView: scrollView)
        gutterView.editorFontSize = fontSize
        gutterView.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(gutterView)
        container.addSubview(scrollView)

        let gutterWidthConstraint = gutterView.widthAnchor.constraint(equalToConstant: gutterView.requiredWidth())
        NSLayoutConstraint.activate([
            gutterView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            gutterView.topAnchor.constraint(equalTo: container.topAnchor),
            gutterView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            gutterWidthConstraint,

            scrollView.leadingAnchor.constraint(equalTo: gutterView.trailingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: container.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        context.coordinator.textView = textView
        context.coordinator.gutterView = gutterView
        context.coordinator.gutterWidthConstraint = gutterWidthConstraint
        context.coordinator.activeTabID = tabID
        controller?.textView = textView
        controller?.isPostgreSQL = (engine == .postgresql)
        controller?.wordWrapEnabled = wordWrapEnabled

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

        if let tabID {
            controller?.restoreTabState(for: tabID, into: textView)
        } else {
            controller?.updateSelection(from: textView)
        }
        context.coordinator.scheduleDiagnosticsUpdate(for: textView)

        return container
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let tabID = coordinator.activeTabID, let tv = coordinator.textView {
            coordinator.parent.controller?.saveTabState(for: tabID, from: tv)
        }
        coordinator.cancelPendingWork()
        coordinator.dismissCompletion()
        NotificationCenter.default.removeObserver(coordinator)
        if coordinator.parent.controller?.textView === coordinator.textView {
            coordinator.parent.controller?.textView = nil
        }
    }

    private func applyWordWrap(_ wrap: Bool, to textView: NSTextView, scrollView: NSScrollView) {
        scrollView.hasHorizontalScroller = !wrap
        if wrap {
            textView.isHorizontallyResizable = false
            textView.autoresizingMask = [.width, .height]
            textView.textContainer?.widthTracksTextView = true
            let width = max(200, scrollView.contentSize.width)
            textView.textContainer?.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        } else {
            textView.isHorizontallyResizable = true
            textView.autoresizingMask = [.height]
            textView.textContainer?.widthTracksTextView = false
            textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        }
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let textView = context.coordinator.textView else { return }
        let fontChanged = context.coordinator.parent.fontSize != fontSize
            || context.coordinator.parent.fontFamily != fontFamily
        let wrapChanged = context.coordinator.parent.wordWrapEnabled != wordWrapEnabled
        let engineChanged = context.coordinator.parent.engine != engine
        let diagnosticsEnabledChanged = context.coordinator.parent.diagnosticsEnabled != diagnosticsEnabled
        let previousTabID = context.coordinator.activeTabID
        let tabSwitched = (tabID != nil && tabID != previousTabID)

        if tabSwitched, let oldTabID = previousTabID {
            controller?.saveTabState(for: oldTabID, from: textView)
        }

        context.coordinator.parent = self
        textView.autoClosePairsEnabled = autoClosePairs
        controller?.textView = textView
        controller?.isPostgreSQL = (engine == .postgresql)
        controller?.wordWrapEnabled = wordWrapEnabled
        wireCallbacks(for: textView, coordinator: context.coordinator)

        if wrapChanged, let sv = textView.enclosingScrollView {
            applyWordWrap(wordWrapEnabled, to: textView, scrollView: sv)
            context.coordinator.gutterView?.needsDisplay = true
        }

        if fontChanged {
            let newFont = Self.resolveFont(family: fontFamily, size: fontSize, weight: .regular)
            textView.font = newFont
            textView.typingAttributes = [
                .font: newFont,
                .foregroundColor: NSColor.labelColor,
            ]
            context.coordinator.gutterView?.editorFontSize = fontSize
            context.coordinator.updateGutterWidthIfNeeded()
            context.coordinator.invalidateHighlightRange()
            context.coordinator.applySQLHighlighting(to: textView, visibleOnly: true)
            context.coordinator.gutterView?.needsDisplay = true
        }

        if !autoCompletionEnabled {
            context.coordinator.dismissCompletion()
        }

        if tabSwitched, let newTabID = tabID {
            context.coordinator.activeTabID = newTabID
            context.coordinator.dismissCompletion()
            controller?.clearTabstops()
            if let controller {
                textView.customUndoManager = controller.undoManager(for: newTabID)
            }
            if textView.string != text {
                let um = textView.undoManager
                um?.disableUndoRegistration()
                textView.string = text
                um?.enableUndoRegistration()
            }
            context.coordinator.gutterView?.invalidateLineOffsets()
            context.coordinator.updateGutterWidthIfNeeded()
            context.coordinator.invalidateHighlightRange()
            context.coordinator.applySQLHighlighting(to: textView, visibleOnly: true)
            controller?.restoreTabState(for: newTabID, into: textView)
            context.coordinator.gutterView?.needsDisplay = true
            if controller?.isFindBarVisible == true {
                controller?.recomputeMatches(selectNearest: false)
            }
            context.coordinator.scheduleDiagnosticsUpdate(for: textView)
        } else if !textView.hasMarkedText() && textView.string != text {
            let selected = textView.selectedRange()
            let um = textView.undoManager
            um?.disableUndoRegistration()
            textView.string = text
            um?.enableUndoRegistration()
            context.coordinator.gutterView?.invalidateLineOffsets()
            context.coordinator.updateGutterWidthIfNeeded()
            context.coordinator.invalidateHighlightRange()
            context.coordinator.applySQLHighlighting(to: textView, visibleOnly: true)
            let clamped = NSRange(
                location: min(selected.location, (text as NSString).length),
                length: 0
            )
            textView.setSelectedRange(clamped)
            context.coordinator.gutterView?.needsDisplay = true
            controller?.updateSelection(from: textView)
            if controller?.isFindBarVisible == true {
                controller?.recomputeMatches(selectNearest: false)
            }
            context.coordinator.scheduleDiagnosticsUpdate(for: textView)
        } else if engineChanged || diagnosticsEnabledChanged {
            context.coordinator.scheduleDiagnosticsUpdate(for: textView)
        }

        context.coordinator.refreshCompletionIfPending(for: textView)
    }

    private func wireCallbacks(for textView: ExecutableSQLTextView, coordinator: Coordinator) {
        textView.onExecuteSelectedOrAll = { [weak textView] in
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
            if controller?.runCurrentStatementByDefault == true,
               let stmt = controller?.currentStatementAtCursor()
            {
                onExecute(stmt)
                return
            }
            onExecute(nil)
        }
        textView.onExecuteCurrentStatement = { [weak textView] in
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
            if let stmt = controller?.currentStatementAtCursor() {
                onExecute(stmt)
            } else {
                onExecute(nil)
            }
        }
        textView.onExecuteAll = {
            if let onExecuteAll {
                onExecuteAll()
            } else {
                onExecute(nil)
            }
        }
        textView.onExplain = { [weak textView] in
            guard let tv = textView else { return }
            let range = tv.selectedRange()
            if range.length > 0 {
                let selected = (tv.string as NSString).substring(with: range)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !selected.isEmpty {
                    onExplain?(selected)
                    return
                }
            }
            let stmt = controller?.currentStatementAtCursor()
            onExplain?(stmt)
        }
        textView.onFormatSQL = { [weak controller] in
            controller?.formatSelectionOrAll()
        }
        textView.onToggleComment = { [weak controller] in
            controller?.toggleLineComment()
        }
        textView.onTransformCase = { [weak controller] upper in
            controller?.transformCase(uppercase: upper)
        }
        textView.onOpenFind = { [weak controller] showReplace in
            controller?.openFind(showReplace: showReplace)
        }
        textView.onAdjustFontSize = onAdjustFontSize
        textView.onOpenGoToLine = { [weak controller] in
            controller?.openGoToLine()
        }
        textView.onFindNext = { [weak controller] in
            controller?.findNext()
        }
        textView.onFindPrevious = { [weak controller] in
            controller?.findPrevious()
        }
        textView.onTabIndent = { [weak controller, weak coordinator] outdent in
            if !outdent {
                if controller?.advanceTabstopIfAvailable() == true {
                    return true
                }
                if coordinator?.tryExpandSnippetTriggerAtCursor() == true {
                    return true
                }
            }
            return controller?.indentSelection(outdent: outdent) ?? false
        }
        textView.onEscape = { [weak controller] in
            controller?.clearTabstops()
            if controller?.isGoToLineVisible == true {
                controller?.closeGoToLine()
            } else if controller?.isFindBarVisible == true {
                controller?.closeFind()
            }
        }
        textView.isCompletionVisible = { [weak coordinator] in
            coordinator?.isCompletionVisible ?? false
        }
        textView.onMoveCompletion = { [weak coordinator] delta in
            coordinator?.moveCompletionSelection(delta: delta)
        }
        textView.onAcceptCompletion = { [weak coordinator, weak textView] in
            guard let coordinator, let textView else { return false }
            return coordinator.acceptCurrentCompletion(in: textView)
        }
        textView.onDismissCompletion = { [weak coordinator] in
            coordinator?.dismissCompletion()
        }
        textView.onTriggerCompletion = { [weak coordinator, weak textView] in
            guard let coordinator, let textView else { return }
            coordinator.updateCompletion(for: textView, force: true)
        }
    }

    final class ExecutableSQLTextView: NSTextView {
        var autoClosePairsEnabled: Bool = true
        var customUndoManager: UndoManager?
        var onExecuteSelectedOrAll: (() -> Void)?
        var onExecuteCurrentStatement: (() -> Void)?
        var onExecuteAll: (() -> Void)?
        var onExplain: (() -> Void)?
        var onFormatSQL: (() -> Void)?
        var onToggleComment: (() -> Void)?
        var onTransformCase: ((Bool) -> Void)?
        var onOpenFind: ((Bool) -> Void)?
        var onAdjustFontSize: ((Int) -> Void)?
        var onOpenGoToLine: (() -> Void)?
        var onFindNext: (() -> Void)?
        var onFindPrevious: (() -> Void)?
        var onTabIndent: ((Bool) -> Bool)?
        var onEscape: (() -> Void)?
        var isCompletionVisible: (() -> Bool)?
        var onMoveCompletion: ((Int) -> Void)?
        var onAcceptCompletion: (() -> Bool)?
        var onDismissCompletion: (() -> Void)?
        var onTriggerCompletion: (() -> Void)?

        override var undoManager: UndoManager? {
            customUndoManager ?? super.undoManager
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self else {
                return super.performKeyEquivalent(with: event)
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let rawChars = event.charactersIgnoringModifiers ?? ""
            if flags == .command && (rawChars == "=" || rawChars == "+") {
                onAdjustFontSize?(1)
                return true
            }
            if flags == .command && rawChars == "-" {
                onAdjustFontSize?(-1)
                return true
            }
            if flags == [.option, .command] && rawChars == "0" {
                onAdjustFontSize?(0)
                return true
            }
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

            // Cmd + Z -> Undo
            if flags == .command && chars == "z" {
                onDismissCompletion?()
                undoManager?.undo()
                return true
            }
            // Shift + Cmd + Z -> Redo
            if flags == [.shift, .command] && chars == "z" {
                onDismissCompletion?()
                undoManager?.redo()
                return true
            }
            // Cmd + F -> Inline Find
            if flags == .command && chars == "f" {
                onDismissCompletion?()
                onOpenFind?(false)
                return true
            }
            // Option + Cmd + F -> Inline Find & Replace
            if flags == [.option, .command] && chars == "f" {
                onDismissCompletion?()
                onOpenFind?(true)
                return true
            }
            // Cmd + L -> Go to Line
            if flags == .command && chars == "l" {
                onDismissCompletion?()
                onOpenGoToLine?()
                return true
            }
            // Shift + Option + F -> Format SQL (avoids Shift+Cmd+F conflict with Find in Results)
            if flags == [.shift, .option] && chars == "f" {
                onDismissCompletion?()
                onFormatSQL?()
                return true
            }
            // Cmd + G / Shift + Cmd + G -> Find Next / Previous
            if flags == .command && chars == "g" {
                onFindNext?()
                return true
            }
            if flags == [.shift, .command] && chars == "g" {
                onFindPrevious?()
                return true
            }
            // Cmd + / -> Toggle SQL line comment
            if flags == .command && chars == "/" {
                onDismissCompletion?()
                onToggleComment?()
                return true
            }
            // Cmd + D -> Duplicate current line or selection
            if flags == .command && chars == "d" {
                onDismissCompletion?()
                duplicateCurrentLineOrSelection()
                return true
            }
            // Option + Up / Down -> Move current line up or down
            if flags == .option && (event.keyCode == 126 || event.keyCode == 125) {
                onDismissCompletion?()
                moveCurrentLine(up: event.keyCode == 126)
                return true
            }
            // Cmd + E -> Explain
            if flags == .command && chars == "e" {
                onDismissCompletion?()
                onExplain?()
                return true
            }
            let isReturnKey = event.keyCode == 36 || event.keyCode == 76
            // Shift + Cmd + Return -> Execute ALL SQL
            if flags == [.shift, .command] && isReturnKey {
                onDismissCompletion?()
                onExecuteAll?()
                return true
            }
            // Option + Cmd + Return -> Execute current statement at cursor
            if flags == [.option, .command] && isReturnKey {
                onDismissCompletion?()
                onExecuteCurrentStatement?()
                return true
            }
            // Cmd + Return -> Execute selected SQL (or all if no selection)
            if flags == .command && isReturnKey {
                onDismissCompletion?()
                onExecuteSelectedOrAll?()
                return true
            }

            return super.performKeyEquivalent(with: event)
        }

        override func performFindPanelAction(_ sender: Any?) {
            onDismissCompletion?()
            if let item = sender as? NSMenuItem,
               let action = NSTextFinder.Action(rawValue: item.tag) {
                switch action {
                case .showReplaceInterface:
                    onOpenFind?(true)
                    return
                case .nextMatch:
                    onFindNext?()
                    return
                case .previousMatch:
                    onFindPrevious?()
                    return
                default:
                    break
                }
            }
            onOpenFind?(false)
        }

        override func keyDown(with event: NSEvent) {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isReturnKey = event.keyCode == 36 || event.keyCode == 76

            // Shift + Cmd + Return -> Execute ALL
            if flags == [.shift, .command], isReturnKey {
                onDismissCompletion?()
                onExecuteAll?()
                return
            }
            // Option + Cmd + Return -> Execute current statement
            if flags == [.option, .command], isReturnKey {
                onDismissCompletion?()
                onExecuteCurrentStatement?()
                return
            }
            // Cmd + Return -> Execute SQL (or selected SQL)
            if flags.contains(.command), isReturnKey {
                onDismissCompletion?()
                onExecuteSelectedOrAll?()
                return
            }

            // Ctrl + Space / Option + Space / Option + Esc -> Force trigger completion popup
            if (flags.contains(.control) && event.keyCode == 49)
                || (flags.contains(.option) && (event.keyCode == 49 || event.keyCode == 53)) {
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
                case 36, 76, 48: // Return or Tab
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

            // Escape when completion is closed -> clear tabstops / close inline bars
            if event.keyCode == 53 && flags.isEmpty && !hasMarkedText() {
                onEscape?()
                return
            }

            // Tab / Shift+Tab -> Tabstop jump / Snippet expansion / Block indent & outdent
            if event.keyCode == 48 && !hasMarkedText() {
                let isOutdent = flags.contains(.shift)
                if flags.isEmpty || flags == .shift {
                    if onTabIndent?(isOutdent) == true {
                        return
                    }
                }
            }

            // Plain Return -> Auto-indent matching current line indentation
            if isReturnKey && flags.isEmpty && !hasMarkedText() {
                if handleAutoIndentReturn() {
                    return
                }
            }

            super.keyDown(with: event)
        }

        private func handleAutoIndentReturn() -> Bool {
            let sel = selectedRange()
            let nsString = self.string as NSString
            guard sel.location <= nsString.length else { return false }
            let lineRange = nsString.lineRange(for: NSRange(location: sel.location, length: 0))
            let prefixLen = max(0, sel.location - lineRange.location)
            let beforeCursor = nsString.substring(with: NSRange(location: lineRange.location, length: prefixLen))

            var indent = ""
            for ch in beforeCursor {
                if ch == " " || ch == "\t" {
                    indent.append(ch)
                } else {
                    break
                }
            }
            let trimmedBefore = beforeCursor.trimmingCharacters(in: .whitespaces)
            let upperBefore = trimmedBefore.uppercased()
            let needsExtraIndent = trimmedBefore.hasSuffix("(")
                || upperBefore.hasSuffix("BEGIN")
                || upperBefore.hasSuffix("CASE")
                || upperBefore.hasSuffix("THEN")
            if needsExtraIndent {
                indent += "  "
            }
            guard !indent.isEmpty else { return false }

            let insertion = "\n" + indent
            if shouldChangeText(in: sel, replacementString: insertion) {
                replaceCharacters(in: sel, with: insertion)
                didChangeText()
                setSelectedRange(NSRange(location: sel.location + (insertion as NSString).length, length: 0))
                return true
            }
            return false
        }

        private static let autoPairMap: [Character: Character] = [
            "(": ")",
            "[": "]",
            "{": "}",
            "'": "'",
            "\"": "\"",
            "`": "`",
        ]
        private static let closingPairChars: Set<Character> = [")", "]", "}", "'", "\"", "`"]

        override func insertText(_ string: Any, replacementRange: NSRange) {
            guard autoClosePairsEnabled,
                  !hasMarkedText(),
                  let text = (string as? String) ?? (string as? NSAttributedString)?.string,
                  text.count == 1,
                  let ch = text.first
            else {
                super.insertText(string, replacementRange: replacementRange)
                return
            }

            let nsString = self.string as NSString
            let sel = replacementRange.location != NSNotFound ? replacementRange : selectedRange()
            guard sel.location <= nsString.length, NSMaxRange(sel) <= nsString.length else {
                super.insertText(string, replacementRange: replacementRange)
                return
            }

            // 1. 选中内容时输入左括号/引号：自动包裹选中文本
            if sel.length > 0, let closing = Self.autoPairMap[ch] {
                let selectedText = nsString.substring(with: sel)
                let wrapped = "\(ch)\(selectedText)\(closing)"
                if shouldChangeText(in: sel, replacementString: wrapped) {
                    replaceCharacters(in: sel, with: wrapped)
                    didChangeText()
                    setSelectedRange(NSRange(location: sel.location + 1, length: (selectedText as NSString).length))
                }
                return
            }

            // 2. 无选区时输入右括号/右引号且紧随其后正是相同字符：直接越过（overtype）
            if sel.length == 0, Self.closingPairChars.contains(ch), sel.location < nsString.length {
                let nextChar = Character(UnicodeScalar(nsString.character(at: sel.location)) ?? " ")
                if nextChar == ch {
                    // 对于引号，仅当左侧不是反斜杠转义时越过
                    let escaped = sel.location > 0 && nsString.character(at: sel.location - 1) == 92
                    if !escaped {
                        setSelectedRange(NSRange(location: sel.location + 1, length: 0))
                        return
                    }
                }
            }

            // 3. 无选区时输入左括号/左引号：自动插入成对字符并将光标置于中间
            if sel.length == 0, let closing = Self.autoPairMap[ch] {
                let isQuote = (ch == "'" || ch == "\"" || ch == "`")
                let prevIsWord: Bool = {
                    guard sel.location > 0 else { return false }
                    let u = nsString.character(at: sel.location - 1)
                    return (u >= 48 && u <= 57) || (u >= 65 && u <= 90) || (u >= 97 && u <= 122) || u == 95
                }()
                let nextAllowsPair: Bool = {
                    guard sel.location < nsString.length else { return true }
                    let u = nsString.character(at: sel.location)
                    if u == 32 || u == 9 || u == 10 || u == 13 { return true } // whitespace
                    if u == 41 || u == 93 || u == 125 || u == 44 || u == 59 { return true } // ) ] } , ;
                    return false
                }()
                if (!isQuote || !prevIsWord) && nextAllowsPair {
                    let pair = "\(ch)\(closing)"
                    if shouldChangeText(in: sel, replacementString: pair) {
                        replaceCharacters(in: sel, with: pair)
                        didChangeText()
                        setSelectedRange(NSRange(location: sel.location + 1, length: 0))
                    }
                    return
                }
            }

            super.insertText(string, replacementRange: replacementRange)
        }

        override func deleteBackward(_ sender: Any?) {
            if autoClosePairsEnabled, !hasMarkedText() {
                let sel = selectedRange()
                let nsString = self.string as NSString
                if sel.length == 0, sel.location > 0, sel.location < nsString.length {
                    let prevScalar = UnicodeScalar(nsString.character(at: sel.location - 1))
                    let nextScalar = UnicodeScalar(nsString.character(at: sel.location))
                    if let p = prevScalar, let n = nextScalar,
                       Self.autoPairMap[Character(p)] == Character(n) {
                        let pairRange = NSRange(location: sel.location - 1, length: 2)
                        if shouldChangeText(in: pairRange, replacementString: "") {
                            replaceCharacters(in: pairRange, with: "")
                            didChangeText()
                            setSelectedRange(NSRange(location: pairRange.location, length: 0))
                            return
                        }
                    }
                }
            }
            super.deleteBackward(sender)
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            onDismissCompletion?()

            let menu = NSMenu(title: "SQL 编辑器")
            menu.autoenablesItems = false

            let hasSelection = selectedRange().length > 0
            let hasContent = !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let canUndo = undoManager?.canUndo ?? false
            let canRedo = undoManager?.canRedo ?? false
            let canPaste = NSPasteboard.general.string(forType: .string)?.isEmpty == false

            func makeItem(
                title: String,
                symbol: String,
                action: Selector,
                target: AnyObject? = self,
                keyEquivalent: String = "",
                modifiers: NSEvent.ModifierFlags = [],
                enabled: Bool = true
            ) -> NSMenuItem {
                let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
                item.target = target
                item.keyEquivalentModifierMask = modifiers
                item.isEnabled = enabled
                item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
                return item
            }

            // 1. Execution actions
            if hasSelection {
                menu.addItem(makeItem(
                    title: "执行选中 SQL",
                    symbol: "play.fill",
                    action: #selector(contextExecuteSelectedOrCurrent),
                    keyEquivalent: "\r",
                    modifiers: .command,
                    enabled: true
                ))
            } else {
                menu.addItem(makeItem(
                    title: "执行当前语句",
                    symbol: "play.fill",
                    action: #selector(contextExecuteSelectedOrCurrent),
                    keyEquivalent: "\r",
                    modifiers: [.option, .command],
                    enabled: hasContent
                ))
            }

            menu.addItem(makeItem(
                title: "执行全部 SQL",
                symbol: "forward.end.fill",
                action: #selector(contextExecuteAll),
                keyEquivalent: "\r",
                modifiers: [.shift, .command],
                enabled: hasContent
            ))

            menu.addItem(makeItem(
                title: "执行计划 (EXPLAIN)",
                symbol: "bolt.horizontal",
                action: #selector(contextExplain),
                keyEquivalent: "e",
                modifiers: .command,
                enabled: hasContent
            ))

            menu.addItem(.separator())

            // 2. SQL formatting & editing helpers
            menu.addItem(makeItem(
                title: hasSelection ? "格式化选中 SQL" : "格式化 SQL",
                symbol: "text.alignleft",
                action: #selector(contextFormatSQL),
                keyEquivalent: "f",
                modifiers: [.shift, .option],
                enabled: hasContent
            ))

            menu.addItem(makeItem(
                title: "注释 / 取消注释",
                symbol: "text.bubble",
                action: #selector(contextToggleComment),
                keyEquivalent: "/",
                modifiers: .command,
                enabled: hasContent
            ))

            menu.addItem(makeItem(
                title: "转为大写",
                symbol: "textformat.size.larger",
                action: #selector(contextToUppercase),
                enabled: hasContent
            ))

            menu.addItem(makeItem(
                title: "转为小写",
                symbol: "textformat.size.smaller",
                action: #selector(contextToLowercase),
                enabled: hasContent
            ))

            menu.addItem(.separator())

            // 3. Standard clipboard & undo/redo
            menu.addItem(makeItem(
                title: "撤销",
                symbol: "arrow.uturn.backward",
                action: #selector(contextUndo),
                keyEquivalent: "z",
                modifiers: .command,
                enabled: canUndo
            ))

            menu.addItem(makeItem(
                title: "重做",
                symbol: "arrow.uturn.forward",
                action: #selector(contextRedo),
                keyEquivalent: "z",
                modifiers: [.shift, .command],
                enabled: canRedo
            ))

            menu.addItem(.separator())

            menu.addItem(makeItem(
                title: "剪切",
                symbol: "scissors",
                action: #selector(NSText.cut(_:)),
                keyEquivalent: "x",
                modifiers: .command,
                enabled: hasSelection
            ))

            menu.addItem(makeItem(
                title: "复制",
                symbol: "doc.on.doc",
                action: #selector(NSText.copy(_:)),
                keyEquivalent: "c",
                modifiers: .command,
                enabled: hasSelection
            ))

            menu.addItem(makeItem(
                title: "粘贴",
                symbol: "doc.on.clipboard",
                action: #selector(NSText.paste(_:)),
                keyEquivalent: "v",
                modifiers: .command,
                enabled: canPaste
            ))

            menu.addItem(makeItem(
                title: "全选",
                symbol: "selection.pin.in.out",
                action: #selector(NSText.selectAll(_:)),
                keyEquivalent: "a",
                modifiers: .command,
                enabled: hasContent
            ))

            menu.addItem(.separator())

            // 4. Find / Replace
            menu.addItem(makeItem(
                title: "查找 / 替换",
                symbol: "magnifyingglass",
                action: #selector(contextOpenFindReplace),
                keyEquivalent: "f",
                modifiers: [.option, .command],
                enabled: true
            ))

            return menu
        }

        @objc private func contextExecuteSelectedOrCurrent() {
            onExecuteCurrentStatement?()
        }

        @objc private func contextExecuteAll() {
            onExecuteAll?()
        }

        @objc private func contextExplain() {
            onExplain?()
        }

        @objc private func contextFormatSQL() {
            onFormatSQL?()
        }

        @objc private func contextToggleComment() {
            onToggleComment?()
        }

        @objc private func contextToUppercase() {
            onTransformCase?(true)
        }

        @objc private func contextToLowercase() {
            onTransformCase?(false)
        }

        @objc private func contextUndo() {
            undoManager?.undo()
        }

        @objc private func contextRedo() {
            undoManager?.redo()
        }

        @objc private func contextOpenFindReplace() {
            onOpenFind?(true)
        }

        func duplicateCurrentLineOrSelection() {
            let ns = string as NSString
            let sel = selectedRange()
            if sel.length > 0 {
                let selectedText = ns.substring(with: sel)
                let insertLoc = sel.location + sel.length
                let insertRange = NSRange(location: insertLoc, length: 0)
                if shouldChangeText(in: insertRange, replacementString: selectedText) {
                    replaceCharacters(in: insertRange, with: selectedText)
                    didChangeText()
                    setSelectedRange(NSRange(location: insertLoc, length: (selectedText as NSString).length))
                }
                return
            }
            let lineRange = ns.lineRange(for: sel)
            let lineText = ns.substring(with: lineRange)
            let hasTrailingNewline = lineText.hasSuffix("\n")
            let insertText = hasTrailingNewline ? lineText : "\n" + lineText
            let insertLoc = lineRange.location + lineRange.length
            let insertRange = NSRange(location: insertLoc, length: 0)
            if shouldChangeText(in: insertRange, replacementString: insertText) {
                replaceCharacters(in: insertRange, with: insertText)
                didChangeText()
                let newCursor = sel.location + (insertText as NSString).length
                setSelectedRange(NSRange(location: min(newCursor, (string as NSString).length), length: 0))
            }
        }

        func moveCurrentLine(up: Bool) {
            let ns = string as NSString
            guard ns.length > 0 else { return }
            let sel = selectedRange()
            let curRange = ns.lineRange(for: sel)

            if up {
                guard curRange.location > 0 else { return }
                let prevRange = ns.lineRange(for: NSRange(location: curRange.location - 1, length: 0))
                let curText = ns.substring(with: curRange)
                let prevText = ns.substring(with: prevRange)
                let curHasNL = curText.hasSuffix("\n")
                let prevHasNL = prevText.hasSuffix("\n")
                let curBody = curHasNL ? String(curText.dropLast()) : curText
                let prevBody = prevHasNL ? String(prevText.dropLast()) : prevText
                let combined = curBody + "\n" + prevBody + (curHasNL ? "\n" : "")
                let replaceRange = NSRange(location: prevRange.location, length: prevRange.length + curRange.length)
                if shouldChangeText(in: replaceRange, replacementString: combined) {
                    replaceCharacters(in: replaceRange, with: combined)
                    didChangeText()
                    let offsetInLine = sel.location - curRange.location
                    let nextLoc = prevRange.location + min(offsetInLine, (curBody as NSString).length)
                    setSelectedRange(NSRange(location: nextLoc, length: sel.length))
                }
            } else {
                let nextLineStart = curRange.location + curRange.length
                guard nextLineStart < ns.length else { return }
                let nextRange = ns.lineRange(for: NSRange(location: nextLineStart, length: 0))
                let curText = ns.substring(with: curRange)
                let nextText = ns.substring(with: nextRange)
                let curHasNL = curText.hasSuffix("\n")
                let nextHasNL = nextText.hasSuffix("\n")
                let curBody = curHasNL ? String(curText.dropLast()) : curText
                let nextBody = nextHasNL ? String(nextText.dropLast()) : nextText
                let combined = nextBody + "\n" + curBody + (nextHasNL ? "\n" : "")
                let replaceRange = NSRange(location: curRange.location, length: curRange.length + nextRange.length)
                if shouldChangeText(in: replaceRange, replacementString: combined) {
                    replaceCharacters(in: replaceRange, with: combined)
                    didChangeText()
                    let offsetInLine = sel.location - curRange.location
                    let movedLineStart = curRange.location + (nextBody as NSString).length + 1
                    let nextLoc = movedLineStart + min(offsetInLine, (curBody as NSString).length)
                    setSelectedRange(NSRange(location: nextLoc, length: sel.length))
                }
            }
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
        var editorFontSize: CGFloat = 12 {
            didSet {
                lineFont = NSFont.monospacedDigitSystemFont(ofSize: max(9.5, editorFontSize - 1.5), weight: .regular)
            }
        }
        var diagnosticsByLine: [Int: [SQLDiagnostic]] = [:] {
            didSet {
                updateGutterTooltip()
                needsDisplay = true
            }
        }
        private var lineFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        private var lineStartOffsets: [Int] = [0]
        private var isLineOffsetsDirty = true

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

        func invalidateLineOffsets() {
            isLineOffsetsDirty = true
        }

        func requiredWidth() -> CGFloat {
            if let tv = textView {
                rebuildLineOffsetsIfNeeded(for: tv.string as NSString)
            }
            let totalLines = max(1, lineStartOffsets.count)
            let digits = max(2, String(totalLines).count)
            let sample = String(repeating: "8", count: digits) as NSString
            let width = sample.size(withAttributes: [.font: lineFont]).width
            return max(38, ceil(width) + 22)
        }

        private func updateGutterTooltip() {
            if diagnosticsByLine.isEmpty {
                toolTip = nil
                return
            }
            let summary = diagnosticsByLine
                .sorted { $0.key < $1.key }
                .prefix(8)
                .map { line, diags -> String in
                    let msgs = diags.map { ($0.isError ? "错误" : "警告") + ": " + $0.message }.joined(separator: "; ")
                    return "第 \(line) 行 — \(msgs)"
                }
                .joined(separator: "\n")
            toolTip = summary
        }

        private func rebuildLineOffsetsIfNeeded(for nsString: NSString) {
            guard isLineOffsetsDirty else { return }
            isLineOffsetsDirty = false
            var offsets: [Int] = [0]
            let len = nsString.length
            if len > 0 {
                offsets.reserveCapacity(max(16, len / 40))
                var i = 0
                while i < len {
                    let ch = nsString.character(at: i)
                    if ch == 10 { // \n
                        offsets.append(i + 1)
                    } else if ch == 13 { // \r or \r\n
                        if i + 1 < len && nsString.character(at: i + 1) == 10 {
                            i += 1
                        }
                        offsets.append(i + 1)
                    }
                    i += 1
                }
            }
            lineStartOffsets = offsets
        }

        /// O(log N) binary search for 1-based line number at UTF-16 character offset.
        private func lineNumber(forCharOffset offset: Int) -> Int {
            var low = 0
            var high = lineStartOffsets.count - 1
            while low < high {
                let mid = (low + high + 1) / 2
                if lineStartOffsets[mid] <= offset {
                    low = mid
                } else {
                    high = mid - 1
                }
            }
            return low + 1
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
            rebuildLineOffsetsIfNeeded(for: nsString)
            var lineNumber = charRange.location > 0 ? lineNumber(forCharOffset: min(charRange.location, nsString.length)) : 1
            let activeLine = nsString.length > 0
                ? self.lineNumber(forCharOffset: min(textView.selectedRange().location, nsString.length))
                : 1

            let normalAttrs: [NSAttributedString.Key: Any] = [
                .font: lineFont,
                .foregroundColor: NSColor.secondaryLabelColor.withAlphaComponent(0.68),
            ]
            let activeAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: lineFont.pointSize, weight: .semibold),
                .foregroundColor: NSColor.labelColor.withAlphaComponent(0.88),
            ]

            let yOffset = textView.textContainerInset.height - visibleRect.origin.y
            var index = charRange.location
            let end = NSMaxRange(charRange)

            if nsString.length == 0 {
                let label = "1" as NSString
                let size = label.size(withAttributes: activeAttrs)
                label.draw(at: NSPoint(x: bounds.width - size.width - 8, y: yOffset), withAttributes: activeAttrs)
                return
            }

            func drawLineIndicator(for ln: Int, midY: CGFloat) {
                guard let diags = diagnosticsByLine[ln], !diags.isEmpty else { return }
                let hasError = diags.contains(where: \.isError)
                let dotColor: NSColor = hasError ? .systemRed : .systemOrange
                let dotSize: CGFloat = 6
                let dotRect = NSRect(x: 4, y: midY - dotSize / 2, width: dotSize, height: dotSize)
                dotColor.setFill()
                NSBezierPath(ovalIn: dotRect).fill()
            }

            while index <= end && index <= nsString.length {
                if index == nsString.length {
                    if nsString.length > 0 && nsString.character(at: nsString.length - 1) == 10 {
                        let extraRect = layoutManager.extraLineFragmentRect
                        if extraRect.height > 0 {
                            let attrs = (lineNumber == activeLine) ? activeAttrs : normalAttrs
                            let label = "\(lineNumber)" as NSString
                            let size = label.size(withAttributes: attrs)
                            let y = yOffset + extraRect.minY + (extraRect.height - size.height) / 2
                            label.draw(at: NSPoint(x: bounds.width - size.width - 8, y: y), withAttributes: attrs)
                            drawLineIndicator(for: lineNumber, midY: yOffset + extraRect.midY)
                        }
                    }
                    break
                }

                let lineRange = nsString.lineRange(for: NSRange(location: index, length: 0))
                let lineGlyphRange = layoutManager.glyphRange(forCharacterRange: lineRange, actualCharacterRange: nil)
                if lineGlyphRange.location != NSNotFound && lineGlyphRange.location < layoutManager.numberOfGlyphs {
                    let lineRect = layoutManager.lineFragmentRect(forGlyphAt: lineGlyphRange.location, effectiveRange: nil, withoutAdditionalLayout: true)
                    let attrs = (lineNumber == activeLine) ? activeAttrs : normalAttrs
                    let label = "\(lineNumber)" as NSString
                    let size = label.size(withAttributes: attrs)
                    let y = yOffset + lineRect.minY + (lineRect.height - size.height) / 2
                    if y + size.height >= 0 && y <= bounds.height {
                        label.draw(at: NSPoint(x: bounds.width - size.width - 8, y: y), withAttributes: attrs)
                        drawLineIndicator(for: lineNumber, midY: yOffset + lineRect.midY)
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
        private let tableColumn: NSTableColumn
        private var items: [SQLCompletionItem] = []
        private var currentQuery: String = ""
        var onAccept: ((SQLCompletionItem) -> Void)?

        private static let rowID = NSUserInterfaceItemIdentifier("SQLCompletionRow")
        private static let monoFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        private static let monoBoldFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .bold)
        private static let detailFont = NSFont.systemFont(ofSize: 11, weight: .regular)
        private static let rowHeight: CGFloat = 28
        private static let cornerRadius: CGFloat = 11

        private static let popupBgColor = NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark
                ? NSColor(srgbRed: 0.14, green: 0.15, blue: 0.17, alpha: 1.0)
                : NSColor.white
        }

        private let cardView = NSView()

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
                contentRect: NSRect(x: 0, y: 0, width: 380, height: 180),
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

            let container = NSView()
            container.wantsLayer = true
            container.layer?.backgroundColor = NSColor.clear.cgColor

            cardView.wantsLayer = true
            cardView.layer?.cornerRadius = Self.cornerRadius
            cardView.layer?.cornerCurve = .continuous
            cardView.layer?.masksToBounds = true
            cardView.layer?.borderWidth = 0
            cardView.layer?.backgroundColor = Self.popupBgColor.cgColor
            cardView.translatesAutoresizingMaskIntoConstraints = false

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
            tableView.rowHeight = Self.rowHeight
            tableView.intercellSpacing = NSSize(width: 0, height: 0)
            tableView.backgroundColor = .clear
            tableView.selectionHighlightStyle = .regular
            tableView.allowsMultipleSelection = false
            tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("col"))
            col.width = 380
            col.resizingMask = .autoresizingMask
            tableView.addTableColumn(col)
            tableColumn = col

            scrollView.documentView = tableView
            cardView.addSubview(scrollView)
            container.addSubview(cardView)

            NSLayoutConstraint.activate([
                cardView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                cardView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                cardView.topAnchor.constraint(equalTo: container.topAnchor),
                cardView.bottomAnchor.constraint(equalTo: container.bottomAnchor),

                scrollView.leadingAnchor.constraint(equalTo: cardView.leadingAnchor),
                scrollView.trailingAnchor.constraint(equalTo: cardView.trailingAnchor),
                scrollView.topAnchor.constraint(equalTo: cardView.topAnchor, constant: 6),
                scrollView.bottomAnchor.constraint(equalTo: cardView.bottomAnchor, constant: -6),
            ])
            panel.contentView = container

            super.init()

            tableView.dataSource = self
            tableView.delegate = self
            tableView.target = self
            tableView.doubleAction = #selector(handleDoubleClick(_:))
        }

        func show(items: [SQLCompletionItem], query: String, near caretScreenRect: NSRect, parentWindow: NSWindow?) {
            self.items = items
            self.currentQuery = query
            guard !items.isEmpty else {
                hide()
                return
            }

            if let appearance = parentWindow?.effectiveAppearance {
                panel.appearance = appearance
                appearance.performAsCurrentDrawingAppearance {
                    cardView.layer?.backgroundColor = Self.popupBgColor.cgColor
                }
            }

            let maxTextLen = items.prefix(12).map(\.text.count).max() ?? 16
            let width = max(360, min(480, CGFloat(maxTextLen) * 7.8 + 190))
            tableColumn.width = width

            tableView.reloadData()
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            tableView.scrollRowToVisible(0)

            let visibleRows = min(CGFloat(items.count), 9)
            let height = visibleRows * Self.rowHeight + 12
            let screenFrame = parentWindow?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

            var originX = caretScreenRect.minX
            if originX + width > screenFrame.maxX - 8 {
                originX = max(screenFrame.minX + 8, screenFrame.maxX - width - 8)
            }

            var originY = caretScreenRect.minY - height - 5
            if originY < screenFrame.minY + 8 {
                originY = min(screenFrame.maxY - height - 8, caretScreenRect.maxY + 5)
            }

            panel.setFrame(NSRect(x: originX, y: originY, width: width, height: height), display: true)
            panel.invalidateShadow()
            if let parentWindow, panel.parent !== parentWindow {
                parentWindow.addChildWindow(panel, ordered: .above)
            }
            panel.orderFront(nil)
        }

        func hide() {
            items = []
            currentQuery = ""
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

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            CompletionRowView()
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
            cell.configure(
                with: item,
                query: currentQuery,
                monoFont: Self.monoFont,
                monoBoldFont: Self.monoBoldFont,
                detailFont: Self.detailFont
            )
            return cell
        }

        private final class CompletionRowView: NSTableRowView {
            override var interiorBackgroundStyle: NSView.BackgroundStyle {
                isSelected ? .emphasized : .normal
            }

            override func drawSelection(in dirtyRect: NSRect) {
                guard selectionHighlightStyle != .none else { return }
                let pillRect = bounds.insetBy(dx: 5, dy: 1.5)
                let path = NSBezierPath(roundedRect: pillRect, xRadius: 7, yRadius: 7)
                NSColor.controlAccentColor.setFill()
                path.fill()
            }
        }

        private final class CompletionCellView: NSTableCellView {
            private let iconContainer = NSView()
            private let iconView = NSImageView()
            private let titleLabel = NSTextField(labelWithString: "")
            private let detailLabel = NSTextField(labelWithString: "")

            private var currentText: String = ""
            private var currentQuery: String = ""
            private var currentTint: NSColor = .systemBlue
            private var currentMonoFont: NSFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
            private var currentMonoBoldFont: NSFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .bold)

            override var backgroundStyle: NSView.BackgroundStyle {
                didSet {
                    applyHighlightStyle()
                }
            }

            override init(frame frameRect: NSRect) {
                super.init(frame: frameRect)
                iconContainer.wantsLayer = true
                iconContainer.layer?.cornerRadius = 5
                iconContainer.layer?.masksToBounds = true
                iconContainer.translatesAutoresizingMaskIntoConstraints = false

                iconView.imageScaling = .scaleProportionallyDown
                iconView.translatesAutoresizingMaskIntoConstraints = false
                iconContainer.addSubview(iconView)

                titleLabel.lineBreakMode = .byTruncatingTail
                titleLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
                titleLabel.translatesAutoresizingMaskIntoConstraints = false

                detailLabel.alignment = .right
                detailLabel.lineBreakMode = .byTruncatingTail
                detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                detailLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
                detailLabel.translatesAutoresizingMaskIntoConstraints = false

                addSubview(iconContainer)
                addSubview(titleLabel)
                addSubview(detailLabel)

                NSLayoutConstraint.activate([
                    iconContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
                    iconContainer.centerYAnchor.constraint(equalTo: centerYAnchor),
                    iconContainer.widthAnchor.constraint(equalToConstant: 20),
                    iconContainer.heightAnchor.constraint(equalToConstant: 20),

                    iconView.centerXAnchor.constraint(equalTo: iconContainer.centerXAnchor),
                    iconView.centerYAnchor.constraint(equalTo: iconContainer.centerYAnchor),
                    iconView.widthAnchor.constraint(equalToConstant: 12.5),
                    iconView.heightAnchor.constraint(equalToConstant: 12.5),

                    titleLabel.leadingAnchor.constraint(equalTo: iconContainer.trailingAnchor, constant: 8),
                    titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

                    detailLabel.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 10),
                    detailLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
                    detailLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 210),
                    detailLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
                ])
            }

            @available(*, unavailable)
            required init(coder: NSCoder) {
                fatalError("init(coder:) has not been implemented")
            }

            func configure(
                with item: SQLCompletionItem,
                query: String,
                monoFont: NSFont,
                monoBoldFont: NSFont,
                detailFont: NSFont
            ) {
                let (symbolName, tint): (String, NSColor) = switch item.kind {
                case .keyword: ("textformat", .systemBlue)
                case .function: ("function", .systemPurple)
                case .table: ("tablecells", .systemGreen)
                case .view: ("eye", .systemTeal)
                case .column: ("list.bullet", .systemOrange)
                case .database: ("cylinder", .systemIndigo)
                }

                currentText = item.text
                currentQuery = query
                currentTint = tint
                currentMonoFont = monoFont
                currentMonoBoldFont = monoBoldFont

                let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
                iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                    .withSymbolConfiguration(config)

                detailLabel.stringValue = item.detail ?? item.kind.defaultDetail
                detailLabel.font = detailFont

                applyHighlightStyle()
            }

            private func applyHighlightStyle() {
                let isEmphasized = (backgroundStyle == .emphasized)

                if isEmphasized {
                    iconContainer.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.22).cgColor
                    iconView.contentTintColor = .white
                    detailLabel.textColor = NSColor.white.withAlphaComponent(0.84)
                } else {
                    iconContainer.layer?.backgroundColor = currentTint.withAlphaComponent(0.14).cgColor
                    iconView.contentTintColor = currentTint
                    detailLabel.textColor = .secondaryLabelColor
                }

                let baseColor: NSColor = isEmphasized ? .white : .labelColor
                let attr = NSMutableAttributedString(
                    string: currentText,
                    attributes: [
                        .font: currentMonoFont,
                        .foregroundColor: baseColor,
                    ]
                )

                let trimmedQuery = currentQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedQuery.isEmpty {
                    let nsText = currentText as NSString
                    let matchRange = nsText.range(of: trimmedQuery, options: [.caseInsensitive])
                    if matchRange.location != NSNotFound {
                        if isEmphasized {
                            attr.addAttributes([
                                .font: currentMonoBoldFont,
                                .foregroundColor: NSColor.white,
                                .underlineStyle: NSUnderlineStyle.single.rawValue,
                                .underlineColor: NSColor.white.withAlphaComponent(0.6),
                            ], range: matchRange)
                        } else {
                            attr.addAttributes([
                                .font: currentMonoBoldFont,
                                .foregroundColor: NSColor.controlAccentColor,
                            ], range: matchRange)
                        }
                    }
                }
                titleLabel.attributedStringValue = attr
            }
        }
    }

    // MARK: - Coordinator (Highlighting + Context-Aware Completion)

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate, NSTextStorageDelegate {
        var parent: SQLTextEditor
        weak var textView: ExecutableSQLTextView?
        weak var gutterView: LineNumberGutterView?
        weak var gutterWidthConstraint: NSLayoutConstraint?
        var activeTabID: UUID?

        private let popup = SQLCompletionPopupController()
        private var currentReplacementRange: NSRange = NSRange(location: NSNotFound, length: 0)
        private var pendingDotQualifier: String?
        private var pendingReferencedTables: Set<String> = []
        private var isProgrammaticEdit = false
        private var highlightDebounceTask: Task<Void, Never>?
        private var highlightComputeTask: Task<Void, Never>?
        private var highlightGeneration: UInt64 = 0
        private var scrollHighlightTask: Task<Void, Never>?
        private var completionDebounceTask: Task<Void, Never>?
        private var completionComputeTask: Task<Void, Never>?
        private var completionGeneration: UInt64 = 0
        private var diagnosticsDebounceTask: Task<Void, Never>?
        private var lastHighlightedRange: NSRange = NSRange(location: NSNotFound, length: 0)
        private static let largeDocumentHighlightThreshold = 12_000
        private static let asyncHighlightLengthThreshold = 4_000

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
            "OVER", "PARTITION BY", "WINDOW", "FILTER", "LATERAL", "FETCH", "FIRST",
        ]

        private static let commonSQLFunctions: [(name: String, desc: String)] = [
            ("ABS()", "返回绝对值"),
            ("AVG()", "聚合平均值"),
            ("CAST()", "类型转换"),
            ("CEIL()", "向上取整"),
            ("COALESCE()", "返回首个非空值"),
            ("COUNT()", "统计行数"),
            ("CURRENT_TIMESTAMP", "当前时间戳"),
            ("DENSE_RANK()", "窗口函数：连续排名"),
            ("FIRST_VALUE()", "窗口函数：首行值"),
            ("FLOOR()", "向下取整"),
            ("LAG()", "窗口函数：前 N 行值"),
            ("LAST_VALUE()", "窗口函数：末行值"),
            ("LEAD()", "窗口函数：后 N 行值"),
            ("LENGTH()", "字符串长度"),
            ("LOWER()", "转小写"),
            ("MAX()", "最大值"),
            ("MIN()", "最小值"),
            ("NULLIF()", "相等时返回 NULL"),
            ("RANK()", "窗口函数：跳跃排名"),
            ("REPLACE()", "字符串替换"),
            ("ROUND()", "四舍五入"),
            ("ROW_NUMBER()", "窗口函数：行号"),
            ("SUBSTRING()", "截取子串"),
            ("SUM()", "求和"),
            ("TRIM()", "去除首尾空格"),
            ("UPPER()", "转大写"),
        ]

        private static let mysqlFunctions: [(name: String, desc: String)] = [
            ("CONCAT()", "拼接字符串"),
            ("CONCAT_WS()", "带分隔符拼接"),
            ("CURDATE()", "当前日期"),
            ("DATE()", "提取日期"),
            ("DATE_ADD()", "日期加法"),
            ("DATE_FORMAT()", "格式化日期"),
            ("DATE_SUB()", "日期减法"),
            ("DATEDIFF()", "日期差值"),
            ("GROUP_CONCAT()", "分组拼接字符串"),
            ("IF()", "条件表达式"),
            ("IFNULL()", "空值替换"),
            ("JSON_EXTRACT()", "提取 JSON 字段"),
            ("JSON_OBJECT()", "构造 JSON 对象"),
            ("LEFT()", "左侧截取"),
            ("MD5()", "MD5 哈希"),
            ("NOW()", "当前日期时间"),
            ("RIGHT()", "右侧截取"),
        ]

        private static let postgresFunctions: [(name: String, desc: String)] = [
            ("ARRAY_AGG()", "聚合为数组 (PG)"),
            ("CONCAT()", "拼接字符串"),
            ("CONCAT_WS()", "带分隔符拼接"),
            ("DATE_TRUNC()", "截断时间精度 (PG)"),
            ("EXTRACT()", "提取日期时间字段 (PG)"),
            ("GENERATE_SERIES()", "生成连续序列 (PG)"),
            ("JSONB_AGG()", "聚合为 JSONB 数组 (PG)"),
            ("JSONB_BUILD_OBJECT()", "构造 JSONB 对象 (PG)"),
            ("JSONB_EXTRACT_PATH_TEXT()", "提取 JSONB 路径文本 (PG)"),
            ("NOW()", "当前事务时间 (PG)"),
            ("REGEXP_REPLACE()", "正则替换 (PG)"),
            ("SPLIT_PART()", "按分隔符取第 N 段 (PG)"),
            ("STRING_AGG()", "分组拼接字符串 (PG)"),
            ("TO_CHAR()", "格式化日期/数字 (PG)"),
            ("TO_TIMESTAMP()", "转时间戳 (PG)"),
            ("UNNEST()", "展开数组为行 (PG)"),
        ]

        private static let sqliteFunctions: [(name: String, desc: String)] = [
            ("CHANGES()", "上一语句影响行数 (SQLite)"),
            ("DATE()", "格式化日期 (SQLite)"),
            ("DATETIME()", "格式化日期时间 (SQLite)"),
            ("GROUP_CONCAT()", "分组拼接字符串 (SQLite)"),
            ("IFNULL()", "空值替换 (SQLite)"),
            ("IIF()", "三元条件表达式 (SQLite)"),
            ("INSTR()", "查找子串位置 (SQLite)"),
            ("JSON_EXTRACT()", "提取 JSON 字段 (SQLite)"),
            ("JSON_GROUP_ARRAY()", "聚合为 JSON 数组 (SQLite)"),
            ("JSON_OBJECT()", "构造 JSON 对象 (SQLite)"),
            ("JULIANDAY()", "儒略日数值 (SQLite)"),
            ("LAST_INSERT_ROWID()", "最后插入的 rowid (SQLite)"),
            ("PRINTF()", "格式化字符串 (SQLite)"),
            ("STRFTIME()", "格式化时间戳 (SQLite)"),
            ("TYPEOF()", "返回值的存储类型 (SQLite)"),
        ]

        private static func builtInCompletionItems(for engine: DatabaseEngine, snippets: [SQLSnippet]) -> [SQLCompletionItem] {
            let kws = sqlKeywords.map { SQLCompletionItem(text: $0, kind: .keyword, detail: "关键字") }
            let engineFns: [(name: String, desc: String)]
            switch engine {
            case .postgresql:
                engineFns = commonSQLFunctions + postgresFunctions
            case .sqlite:
                engineFns = commonSQLFunctions + sqliteFunctions
            case .mysql, .mariadb, .redis:
                engineFns = commonSQLFunctions + mysqlFunctions
            }
            let fns = engineFns.map { SQLCompletionItem(text: $0.name, kind: .function, detail: $0.desc) }
            let snips = snippets
                .filter { !$0.trigger.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .map { SQLCompletionItem(text: $0.trigger, kind: .keyword, detail: "片段 · \($0.title)") }
            return snips + kws + fns
        }

        init(_ parent: SQLTextEditor) {
            self.parent = parent
            super.init()
            popup.onAccept = { [weak self] item in
                guard let self, let tv = self.textView else { return }
                self.insertCompletion(item, in: tv)
            }
        }

        deinit {
            highlightDebounceTask?.cancel()
            highlightComputeTask?.cancel()
            scrollHighlightTask?.cancel()
            completionDebounceTask?.cancel()
            completionComputeTask?.cancel()
            diagnosticsDebounceTask?.cancel()
            NotificationCenter.default.removeObserver(self)
        }

        func undoManager(for view: NSTextView) -> UndoManager? {
            guard let id = activeTabID ?? parent.tabID else { return nil }
            return parent.controller?.undoManager(for: id)
        }

        nonisolated func textStorage(
            _ textStorage: NSTextStorage,
            didProcessEditing editedMask: NSTextStorageEditActions,
            range editedRange: NSRange,
            changeInLength delta: Int
        ) {
            guard editedMask.contains(.editedCharacters) else { return }
            MainActor.assumeIsolated {
                self.parent.controller?.adjustTabstops(editedRange: editedRange, changeInLength: delta)
            }
        }

        func cancelPendingWork() {
            highlightDebounceTask?.cancel()
            highlightDebounceTask = nil
            highlightComputeTask?.cancel()
            highlightComputeTask = nil
            scrollHighlightTask?.cancel()
            scrollHighlightTask = nil
            completionDebounceTask?.cancel()
            completionDebounceTask = nil
            completionComputeTask?.cancel()
            completionComputeTask = nil
            diagnosticsDebounceTask?.cancel()
            diagnosticsDebounceTask = nil
        }

        func updateGutterWidthIfNeeded() {
            guard let gutterView, let constraint = gutterWidthConstraint else { return }
            let needed = gutterView.requiredWidth()
            if abs(constraint.constant - needed) > 0.5 {
                constraint.constant = needed
            }
        }

        func scheduleDiagnosticsUpdate(for textView: NSTextView) {
            diagnosticsDebounceTask?.cancel()
            guard parent.diagnosticsEnabled, let analyzer = parent.onAnalyzeDiagnostics else {
                gutterView?.diagnosticsByLine = [:]
                parent.controller?.setDiagnostics([])
                return
            }
            guard !textView.hasMarkedText() else { return }
            let sqlSnapshot = textView.string
            guard !sqlSnapshot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  sqlSnapshot.utf16.count <= 80_000 else {
                gutterView?.diagnosticsByLine = [:]
                parent.controller?.setDiagnostics([])
                return
            }
            diagnosticsDebounceTask = Task { @MainActor [weak self, weak textView] in
                try? await Task.sleep(for: .milliseconds(320))
                guard !Task.isCancelled, let self, let tv = textView, tv.string == sqlSnapshot else { return }
                let diags = await Task.detached(priority: .utility) {
                    analyzer(sqlSnapshot)
                }.value
                guard !Task.isCancelled, tv.string == sqlSnapshot else { return }
                let grouped = Dictionary(grouping: diags, by: \.startLine)
                self.gutterView?.diagnosticsByLine = grouped
                self.parent.controller?.setDiagnostics(diags)
            }
        }

        func tryExpandSnippetTriggerAtCursor() -> Bool {
            guard let tv = textView, !parent.snippets.isEmpty else { return false }
            let sel = tv.selectedRange()
            guard sel.length == 0 else { return false }
            let nsText = tv.string as NSString
            guard sel.location > 0, sel.location <= nsText.length else { return false }
            var wordStart = sel.location
            while wordStart > 0 {
                let c = nsText.character(at: wordStart - 1)
                let isIdent = (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c == 95
                if !isIdent { break }
                wordStart -= 1
            }
            guard wordStart < sel.location else { return false }
            let wordRange = NSRange(location: wordStart, length: sel.location - wordStart)
            let token = nsText.substring(with: wordRange)
            guard let matched = parent.snippets.first(where: { $0.trigger.caseInsensitiveCompare(token) == .orderedSame }) else {
                return false
            }
            parent.controller?.insertSnippet(matched.body, inRange: wordRange)
            parent.text = tv.string
            return true
        }

        func invalidateHighlightRange() {
            lastHighlightedRange = NSRange(location: NSNotFound, length: 0)
        }

        @objc func syncGutter(_ notification: Notification) {
            if let tv = textView, let sv = tv.enclosingScrollView {
                let minH = max(0, sv.contentSize.height)
                if abs(tv.minSize.height - minH) > 0.5 {
                    tv.minSize = NSSize(width: 0, height: minH)
                    if tv.frame.height < minH {
                        tv.setFrameSize(NSSize(width: tv.frame.width, height: minH))
                    }
                }
                if (tv.string as NSString).length > Self.largeDocumentHighlightThreshold,
                   let layoutManager = tv.layoutManager,
                   let textContainer = tv.textContainer {
                    let visibleRect = sv.contentView.bounds
                    let glyphRange = layoutManager.glyphRange(forBoundingRect: visibleRect, in: textContainer)
                    let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
                    let covered = lastHighlightedRange.location != NSNotFound
                        && charRange.location >= lastHighlightedRange.location
                        && NSMaxRange(charRange) <= NSMaxRange(lastHighlightedRange)
                    if !covered {
                        scheduleScrollHighlight(for: tv)
                    }
                }
            }
            if popup.isVisible {
                dismissCompletion()
            }
            gutterView?.needsDisplay = true
        }

        func dismissCompletion() {
            completionDebounceTask?.cancel()
            completionDebounceTask = nil
            completionComputeTask?.cancel()
            completionComputeTask = nil
            completionGeneration &+= 1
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

        private static let sqlFunctionParamExamples: [String: String] = [
            "ABS()": "num",
            "AVG()": "col",
            "CAST()": "expr AS type",
            "CEIL()": "num",
            "COALESCE()": "val1, val2",
            "CONCAT()": "str1, str2",
            "CONCAT_WS()": "',', str1, str2",
            "COUNT()": "*",
            "DATE()": "expr",
            "DATE_ADD()": "date, INTERVAL 1 DAY",
            "DATE_FORMAT()": "date, '%Y-%m-%d'",
            "DATE_SUB()": "date, INTERVAL 1 DAY",
            "DATEDIFF()": "date1, date2",
            "FLOOR()": "num",
            "GROUP_CONCAT()": "col",
            "IF()": "cond, true_val, false_val",
            "IFNULL()": "expr, default_val",
            "JSON_EXTRACT()": "doc, '$.key'",
            "LEFT()": "str, len",
            "LENGTH()": "str",
            "LOWER()": "str",
            "MAX()": "col",
            "MD5()": "str",
            "MIN()": "col",
            "REPLACE()": "str, old, new",
            "RIGHT()": "str, len",
            "ROUND()": "num, 2",
            "SUBSTRING()": "str, start, len",
            "SUM()": "col",
            "TRIM()": "str",
            "UPPER()": "str",
        ]

        private static let aliasReservedKeywords: Set<String> = [
            "as", "on", "in", "is", "or", "by", "to", "do", "if", "no", "of",
            "and", "not", "set", "end", "for", "all", "any", "asc", "sum", "avg",
            "min", "max", "from", "join", "left", "full", "into", "where", "order",
            "group", "limit", "union", "inner", "outer", "cross", "right", "using",
        ]

        private func isAfterFromOrJoin(in nsString: NSString, before location: Int) -> Bool {
            let prefixLen = min(location, nsString.length)
            guard prefixLen > 0 else { return false }
            let windowStart = max(0, prefixLen - 160)
            var prefix = nsString.substring(with: NSRange(location: windowStart, length: prefixLen - windowStart))
            // 去掉可能的 `schema.` / `db.` 前缀
            while let lastDot = prefix.lastIndex(of: ".") {
                let afterDot = prefix[prefix.index(after: lastDot)...].trimmingCharacters(in: .whitespacesAndNewlines)
                if afterDot.isEmpty {
                    let beforeDot = String(prefix[..<lastDot]).trimmingCharacters(in: .whitespacesAndNewlines)
                    // 去掉紧贴点号前的库/模式名
                    let trimmedIdent = beforeDot.replacingOccurrences(
                        of: #"(?:`[^`]+`|"[^"]+"|[A-Za-z0-9_]+)$"#,
                        with: "",
                        options: .regularExpression
                    )
                    prefix = trimmedIdent
                    continue
                }
                break
            }
            let tokens = prefix
                .components(separatedBy: CharacterSet.whitespacesAndNewlines)
                .filter { !$0.isEmpty }
            guard let lastToken = tokens.last?.uppercased() else { return false }
            return lastToken == "FROM" || lastToken == "JOIN"
        }

        private static let aliasScanRegex = try? NSRegularExpression(
            pattern: #"\b(?:FROM|JOIN|UPDATE|INTO)\s+(?:(?:`[^`]+`|"[^"]+"|[A-Za-z0-9_]+)\.)?(`[^`]+`|"[^"]+"|[A-Za-z0-9_]+)(?:\s+(?:AS\s+)?(`[^`]+`|"[^"]+"|[A-Za-z0-9_]+))?"#,
            options: [.caseInsensitive]
        )

        private func generateUniqueTableAlias(for tableName: String, in fullSQL: String) -> String {
            let preferred = parent.preferredTableAlias.trimmingCharacters(in: .whitespacesAndNewlines)
            let base: String = {
                if !preferred.isEmpty {
                    return preferred
                }
                let cleaned = tableName.trimmingCharacters(in: CharacterSet(charactersIn: "`\""))
                let parts = cleaned.split(separator: "_").filter { !$0.isEmpty }
                if parts.count >= 2 {
                    let initials = parts.prefix(4).compactMap { $0.first.map { String($0).lowercased() } }.joined()
                    if !initials.isEmpty { return initials }
                }
                if let first = cleaned.first {
                    return String(first).lowercased()
                }
                return "t"
            }()

            // 收集当前 SQL 中已出现的表别名
            var used = Set<String>()
            if let regex = Self.aliasScanRegex {
                let ns = fullSQL as NSString
                let matches = regex.matches(in: fullSQL, range: NSRange(location: 0, length: ns.length))
                for m in matches {
                    if m.numberOfRanges > 3, m.range(at: 3).location != NSNotFound {
                        let existing = ns.substring(with: m.range(at: 3)).trimmingCharacters(in: CharacterSet(charactersIn: "`\""))
                        used.insert(existing.lowercased())
                    }
                }
            }

            if !used.contains(base.lowercased()) && !Self.aliasReservedKeywords.contains(base.lowercased()) {
                return base
            }
            var suffix = 2
            while used.contains("\(base)\(suffix)".lowercased()) {
                suffix += 1
            }
            return "\(base)\(suffix)"
        }

        private func insertCompletion(_ item: SQLCompletionItem, in textView: NSTextView) {
            let nsString = textView.string as NSString
            guard currentReplacementRange.location != NSNotFound,
                  NSMaxRange(currentReplacementRange) <= nsString.length
            else {
                popup.hide()
                return
            }

            let afterEnd = NSMaxRange(currentReplacementRange)
            let nextChar: unichar? = afterEnd < nsString.length ? nsString.character(at: afterEnd) : nil
            let nextAllowsSpace: Bool = {
                guard let u = nextChar else { return true }
                if u == 32 || u == 9 || u == 10 || u == 13 { return false } // already whitespace
                if u == 44 || u == 59 || u == 46 || u == 41 || u == 93 || u == 125 { return false } // , ; . ) ] }
                return true
            }()

            var replacement = item.text
            var selectedRangeAfterInsert: NSRange? = nil

            // Snippet trigger completion -> expand with tabstops
            if item.detail?.hasPrefix("片段 · ") == true,
               let matchedSnippet = parent.snippets.first(where: { $0.trigger.caseInsensitiveCompare(item.text) == .orderedSame }) {
                isProgrammaticEdit = true
                parent.controller?.insertSnippet(matchedSnippet.body, inRange: currentReplacementRange)
                isProgrammaticEdit = false
                pendingDotQualifier = nil
                popup.hide()
                parent.text = textView.string
                gutterView?.invalidateLineOffsets()
                updateGutterWidthIfNeeded()
                invalidateHighlightRange()
                applySQLHighlighting(to: textView, visibleOnly: true)
                gutterView?.needsDisplay = true
                scheduleDiagnosticsUpdate(for: textView)
                return
            }

            if item.kind == .function && replacement.hasSuffix("()") {
                let upperKey = replacement.uppercased()
                if parent.functionCompletionWithParams,
                   let paramHint = Self.sqlFunctionParamExamples[upperKey] {
                    let prefix = String(replacement.dropLast(2))
                    replacement = "\(prefix)(\(paramHint))"
                    let paramStart = currentReplacementRange.location + (prefix as NSString).length + 1
                    selectedRangeAfterInsert = NSRange(location: paramStart, length: (paramHint as NSString).length)
                } else if upperKey != "NOW()" && upperKey != "CURDATE()" {
                    let cursorPos = currentReplacementRange.location + (replacement as NSString).length - 1
                    selectedRangeAfterInsert = NSRange(location: cursorPos, length: 0)
                }
            } else {
                if parent.autoAddTableAlias,
                   (item.kind == .table || item.kind == .view),
                   isAfterFromOrJoin(in: nsString, before: currentReplacementRange.location) {
                    let alias = generateUniqueTableAlias(for: item.text, in: textView.string)
                    replacement += " \(alias)"
                }
                if parent.autoSpaceAfterCompletion,
                   (item.kind == .keyword || item.kind == .table || item.kind == .view || item.kind == .column),
                   nextAllowsSpace {
                    replacement += " "
                }
            }

            isProgrammaticEdit = true
            if textView.shouldChangeText(in: currentReplacementRange, replacementString: replacement) {
                textView.replaceCharacters(in: currentReplacementRange, with: replacement)
                textView.didChangeText()
                if let customSel = selectedRangeAfterInsert {
                    textView.setSelectedRange(customSel)
                } else {
                    let newCursor = currentReplacementRange.location + (replacement as NSString).length
                    textView.setSelectedRange(NSRange(location: newCursor, length: 0))
                }
            }
            isProgrammaticEdit = false
            pendingDotQualifier = nil
            popup.hide()
            parent.text = textView.string
            gutterView?.invalidateLineOffsets()
            updateGutterWidthIfNeeded()
            invalidateHighlightRange()
            applySQLHighlighting(to: textView, visibleOnly: true)
            gutterView?.needsDisplay = true
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            // 中文/日文等 IME 正在拼写组合期间（markedText 存在），禁止回写 SwiftUI Binding 或改写 textStorage 属性，避免吞字或打断组词
            if textView.hasMarkedText() {
                highlightDebounceTask?.cancel()
                highlightComputeTask?.cancel()
                completionDebounceTask?.cancel()
                diagnosticsDebounceTask?.cancel()
                popup.hide()
                gutterView?.invalidateLineOffsets()
                updateGutterWidthIfNeeded()
                gutterView?.needsDisplay = true
                return
            }
            parent.text = textView.string
            parent.controller?.clearErrorHighlight()
            gutterView?.invalidateLineOffsets()
            updateGutterWidthIfNeeded()
            invalidateHighlightRange()
            highlightDebounceTask?.cancel()
            highlightDebounceTask = nil
            scrollHighlightTask?.cancel()
            scrollHighlightTask = nil
            let textLen = (textView.string as NSString).length
            if textLen > 2_500 {
                let visibleOnly = textLen > Self.largeDocumentHighlightThreshold
                highlightDebounceTask = Task { @MainActor [weak self, weak textView] in
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    guard !Task.isCancelled, let self, let tv = textView else { return }
                    self.applySQLHighlighting(to: tv, visibleOnly: visibleOnly)
                }
            } else {
                applySQLHighlighting(to: textView, visibleOnly: false)
            }
            if let sv = textView.enclosingScrollView {
                let minH = max(0, sv.contentSize.height)
                if abs(textView.minSize.height - minH) > 0.5 || textView.frame.height < minH {
                    textView.minSize = NSSize(width: 0, height: minH)
                    if textView.frame.height < minH {
                        textView.setFrameSize(NSSize(width: textView.frame.width, height: minH))
                    }
                }
                sv.contentView.needsDisplay = true
            }
            textView.needsDisplay = true
            gutterView?.needsDisplay = true
            parent.controller?.updateSelection(from: textView)
            parent.onSelectionChange?(parent.controller?.selectedText ?? "")
            if parent.controller?.isFindBarVisible == true {
                parent.controller?.recomputeMatches(selectNearest: false)
            }
            scheduleDiagnosticsUpdate(for: textView)

            if !isProgrammaticEdit {
                scheduleCompletionUpdate(for: textView)
            }
        }

        private func scheduleScrollHighlight(for textView: NSTextView) {
            scrollHighlightTask?.cancel()
            scrollHighlightTask = Task { @MainActor [weak self, weak textView] in
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, let self, let tv = textView else { return }
                self.applySQLHighlighting(to: tv, visibleOnly: true)
            }
        }

        private func scheduleCompletionUpdate(for textView: NSTextView) {
            completionDebounceTask?.cancel()
            completionDebounceTask = Task { @MainActor [weak self, weak textView] in
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled, let self, let tv = textView else { return }
                self.updateCompletion(for: tv, force: false)
            }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.controller?.updateSelection(from: textView)
            parent.onSelectionChange?(parent.controller?.selectedText ?? "")
            gutterView?.needsDisplay = true
            updateBracketMatching(in: textView)
        }

        private func updateBracketMatching(in textView: NSTextView) {
            let totalLen = (textView.string as NSString).length
            let sel = textView.selectedRange()
            guard sel.length == 0, totalLen > 0, totalLen <= 200_000 else {
                parent.controller?.setBracketHighlightRanges([])
                return
            }

            let nsText = textView.string as NSString
            let n = nsText.length
            let pairs: [(UInt16, UInt16)] = [(40, 41), (91, 93), (123, 125)] // (), [], {}

            func isBracket(_ code: UInt16) -> Bool {
                code == 40 || code == 41 || code == 91 || code == 93 || code == 123 || code == 125
            }

            let candidatePos: Int? = {
                if sel.location > 0 && sel.location - 1 < n && isBracket(nsText.character(at: sel.location - 1)) {
                    return sel.location - 1
                }
                if sel.location < n && isBracket(nsText.character(at: sel.location)) {
                    return sel.location
                }
                return nil
            }()

            guard let pos = candidatePos else {
                parent.controller?.setBracketHighlightRanges([])
                return
            }
            let target = nsText.character(at: pos)

            let matchPos: Int?
            if let pair = pairs.first(where: { $0.0 == target }) {
                var depth = 0
                var found: Int? = nil
                var i = pos
                while i < n {
                    let ch = nsText.character(at: i)
                    if ch == pair.0 { depth += 1 }
                    else if ch == pair.1 {
                        depth -= 1
                        if depth == 0 { found = i; break }
                    }
                    i += 1
                }
                matchPos = found
            } else if let pair = pairs.first(where: { $0.1 == target }) {
                var depth = 0
                var found: Int? = nil
                var i = pos
                while i >= 0 {
                    let ch = nsText.character(at: i)
                    if ch == pair.1 { depth += 1 }
                    else if ch == pair.0 {
                        depth -= 1
                        if depth == 0 { found = i; break }
                    }
                    if i == 0 { break }
                    i -= 1
                }
                matchPos = found
            } else {
                matchPos = nil
            }

            guard let partner = matchPos else {
                parent.controller?.setBracketHighlightRanges([])
                return
            }
            let r1 = NSRange(location: pos, length: 1)
            let r2 = NSRange(location: partner, length: 1)
            parent.controller?.setBracketHighlightRanges([r1, r2])
        }

        func refreshCompletionIfPending(for textView: NSTextView) {
            if let qualifier = pendingDotQualifier,
               parent.columnsByTable[qualifier.lowercased()] != nil {
                updateCompletion(for: textView, force: true)
                return
            }
            if !pendingReferencedTables.isEmpty {
                let loaded = pendingReferencedTables.filter { parent.columnsByTable[$0] != nil }
                if !loaded.isEmpty {
                    pendingReferencedTables.subtract(loaded)
                    updateCompletion(for: textView, force: false)
                }
            }
        }

        func updateCompletion(for textView: NSTextView, force: Bool) {
            if !parent.autoCompletionEnabled && !force {
                dismissCompletion()
                return
            }
            if textView.hasMarkedText() {
                dismissCompletion()
                return
            }

            let selected = textView.selectedRange()
            guard selected.length == 0 else {
                dismissCompletion()
                return
            }

            let fullSQL = textView.string
            let nsString = fullSQL as NSString
            let cursor = min(selected.location, nsString.length)

            completionComputeTask?.cancel()
            completionGeneration &+= 1
            let generation = completionGeneration

            let completionItems = parent.completionItems
            let columnsByTable = parent.columnsByTable
            let builtInItems = Self.builtInCompletionItems(for: parent.engine, snippets: parent.snippets)

            completionComputeTask = Task { @MainActor [weak self, weak textView] in
                let bgTask = Task.detached(priority: .userInitiated) {
                    SQLBackgroundEngine.computeCompletion(
                        fullSQL: fullSQL,
                        cursor: cursor,
                        force: force,
                        completionItems: completionItems,
                        columnsByTable: columnsByTable,
                        builtInItems: builtInItems
                    )
                }
                let result = await withTaskCancellationHandler {
                    await bgTask.value
                } onCancel: {
                    bgTask.cancel()
                }

                guard !Task.isCancelled,
                      let self,
                      let textView,
                      generation == self.completionGeneration,
                      textView.string == fullSQL,
                      textView.selectedRange() == selected
                else { return }

                // 主动预加载当前 SQL 中引用到的表字段，保证 WHERE / SELECT / 别名点号补全立即可用
                for tbl in result.tablesToPrefetch {
                    let key = tbl.lowercased()
                    if self.parent.columnsByTable[key] == nil && !self.pendingReferencedTables.contains(key) {
                        self.pendingReferencedTables.insert(key)
                        self.parent.onRequestTableColumns?(tbl)
                    }
                }

                if let dotQualifier = result.pendingDotQualifier {
                    self.pendingDotQualifier = dotQualifier
                    let key = dotQualifier.lowercased()
                    if self.parent.columnsByTable[key] == nil && !self.pendingReferencedTables.contains(key) {
                        self.pendingReferencedTables.insert(key)
                        self.parent.onRequestTableColumns?(dotQualifier)
                    }
                } else {
                    self.pendingDotQualifier = nil
                }

                if result.shouldDismiss || result.items.isEmpty {
                    self.popup.hide()
                    return
                }
                if !result.allowEmptyQuery,
                   result.items.count == 1,
                   result.items[0].text.caseInsensitiveCompare(result.partial) == .orderedSame {
                    self.popup.hide()
                    return
                }

                self.currentReplacementRange = result.replaceRange
                let anchorLoc = result.replaceRange.location
                let caretScreenRect = textView.firstRect(forCharacterRange: NSRange(location: anchorLoc, length: 0), actualRange: nil)
                self.popup.show(items: result.items, query: result.partial, near: caretScreenRect, parentWindow: textView.window)
            }
        }

        func applySQLHighlighting(to textView: NSTextView, visibleOnly: Bool = false) {
            guard textView.textStorage != nil, !textView.hasMarkedText() else { return }
            let fullString = textView.string
            let nsString = fullString as NSString
            let totalLen = nsString.length
            let fontFamily = parent.fontFamily
            let activeBaseFont = SQLTextEditor.resolveFont(family: fontFamily, size: parent.fontSize, weight: .regular)
            let activeBoldFont = SQLTextEditor.resolveFont(family: fontFamily, size: parent.fontSize, weight: .semibold)

            let targetRange: NSRange
            if visibleOnly,
               totalLen > Self.largeDocumentHighlightThreshold,
               let scrollView = textView.enclosingScrollView,
               let layoutManager = textView.layoutManager,
               let textContainer = textView.textContainer {
                let visibleRect = scrollView.contentView.bounds
                let glyphRange = layoutManager.glyphRange(forBoundingRect: visibleRect, in: textContainer)
                let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
                let pad = 2_000
                let startLoc = max(0, charRange.location - pad)
                let endLoc = min(totalLen, NSMaxRange(charRange) + pad)
                targetRange = nsString.lineRange(for: NSRange(location: startLoc, length: max(0, endLoc - startLoc)))
            } else {
                targetRange = NSRange(location: 0, length: totalLen)
            }

            highlightComputeTask?.cancel()
            highlightGeneration &+= 1
            let generation = highlightGeneration

            // 短文档直接同步高亮（亚毫秒级，零闪烁）；长文档或大视口移至后台线程正则扫描
            if targetRange.length <= Self.asyncHighlightLengthThreshold {
                let spans = SQLBackgroundEngine.computeHighlightSpans(fullString: fullString, targetRange: targetRange)
                applyHighlightSpans(
                    spans,
                    targetRange: targetRange,
                    to: textView,
                    baseFont: activeBaseFont,
                    boldFont: activeBoldFont
                )
                return
            }

            let fontSize = parent.fontSize
            highlightComputeTask = Task { @MainActor [weak self, weak textView] in
                let bgTask = Task.detached(priority: .userInitiated) {
                    SQLBackgroundEngine.computeHighlightSpans(fullString: fullString, targetRange: targetRange)
                }
                let spans = await withTaskCancellationHandler {
                    await bgTask.value
                } onCancel: {
                    bgTask.cancel()
                }

                guard !Task.isCancelled,
                      let self,
                      let textView,
                      generation == self.highlightGeneration,
                      textView.string == fullString,
                      NSMaxRange(targetRange) <= (textView.string as NSString).length
                else { return }

                let baseFont = SQLTextEditor.resolveFont(family: fontFamily, size: fontSize, weight: .regular)
                let boldFont = SQLTextEditor.resolveFont(family: fontFamily, size: fontSize, weight: .semibold)
                self.applyHighlightSpans(
                    spans,
                    targetRange: targetRange,
                    to: textView,
                    baseFont: baseFont,
                    boldFont: boldFont
                )
            }
        }

        private func applyHighlightSpans(
            _ spans: [SQLBackgroundEngine.HighlightSpan],
            targetRange: NSRange,
            to textView: NSTextView,
            baseFont: NSFont,
            boldFont: NSFont
        ) {
            guard let storage = textView.textStorage, !textView.hasMarkedText() else { return }
            guard NSMaxRange(targetRange) <= storage.length else { return }

            storage.beginEditing()
            storage.setAttributes([
                .font: baseFont,
                .foregroundColor: NSColor.labelColor,
            ], range: targetRange)

            for span in spans {
                guard NSMaxRange(span.range) <= storage.length else { continue }
                switch span.kind {
                case .keyword:
                    storage.addAttributes([
                        .font: boldFont,
                        .foregroundColor: Self.keywordColor,
                    ], range: span.range)
                case .number:
                    storage.addAttribute(.foregroundColor, value: Self.numberColor, range: span.range)
                case .identifier:
                    storage.addAttribute(.foregroundColor, value: Self.identifierColor, range: span.range)
                case .string:
                    storage.addAttributes([
                        .font: baseFont,
                        .foregroundColor: Self.stringColor,
                    ], range: span.range)
                case .comment:
                    storage.addAttributes([
                        .font: baseFont,
                        .foregroundColor: NSColor.secondaryLabelColor,
                    ], range: span.range)
                }
            }
            storage.endEditing()
            lastHighlightedRange = targetRange

            textView.typingAttributes = [
                .font: baseFont,
                .foregroundColor: NSColor.labelColor,
            ]
        }
    }
}

/// 纯值类型 SQL 后台计算引擎（语法高亮正则扫描与自动补全候选计算），与 @MainActor 完全解耦
private enum SQLBackgroundEngine {
    enum HighlightKind: Sendable {
        case keyword
        case number
        case identifier
        case string
        case comment
    }

    struct HighlightSpan: Sendable {
        let range: NSRange
        let kind: HighlightKind
    }

    struct CompletionResult: Sendable {
        let items: [SQLCompletionItem]
        let partial: String
        let replaceRange: NSRange
        let allowEmptyQuery: Bool
        let pendingDotQualifier: String?
        let tablesToPrefetch: [String]
        let shouldDismiss: Bool

        static let dismissed = CompletionResult(
            items: [],
            partial: "",
            replaceRange: NSRange(location: NSNotFound, length: 0),
            allowEmptyQuery: false,
            pendingDotQualifier: nil,
            tablesToPrefetch: [],
            shouldDismiss: true
        )
    }

    private enum PositionalTriggerKind {
        case table
        case columnAndFunction
    }

    private static let sqlKeywords: [String] = [
        "SELECT", "FROM", "WHERE", "INSERT", "INTO", "VALUES", "UPDATE", "SET",
        "DELETE", "CREATE", "ALTER", "DROP", "TABLE", "INDEX", "VIEW", "JOIN",
        "LEFT", "RIGHT", "INNER", "OUTER", "FULL", "CROSS", "ON", "GROUP", "BY",
        "ORDER", "ASC", "DESC", "LIMIT", "OFFSET", "AND", "OR", "NOT", "NULL",
        "IS", "IN", "AS", "DISTINCT", "HAVING", "UNION", "ALL", "BEGIN", "COMMIT",
        "ROLLBACK", "EXPLAIN", "ANALYZE", "SHOW", "DESCRIBE", "USE", "LIKE",
        "ILIKE", "BETWEEN", "CASE", "WHEN", "THEN", "ELSE", "END", "PRIMARY",
        "KEY", "FOREIGN", "REFERENCES", "DEFAULT", "EXISTS", "TRUNCATE",
        "DATABASE", "SCHEMA", "COMMENT", "WITH", "RETURNING",
    ]

    private static let tableTriggerKeywords: Set<String> = [
        "FROM", "JOIN", "INTO", "UPDATE", "TABLE", "DESCRIBE", "DESC", "TRUNCATE"
    ]
    private static let columnTriggerKeywords: Set<String> = [
        "SELECT", "DISTINCT", "WHERE", "AND", "OR", "ON", "SET", "BY", "HAVING"
    ]
    private static let aliasStopWords: Set<String> = [
        "WHERE", "ON", "SET", "LEFT", "RIGHT", "INNER", "OUTER", "FULL", "CROSS",
        "JOIN", "GROUP", "ORDER", "HAVING", "LIMIT", "OFFSET", "UNION", "VALUES",
        "SELECT", "AND", "OR", "AS", "INTO", "FROM", "USING", "FORCE", "USE", "IGNORE"
    ]

    nonisolated(unsafe) private static let keywordRegex: NSRegularExpression? = {
        let pattern = "\\b(\(sqlKeywords.joined(separator: "|")))\\b"
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()
    nonisolated(unsafe) private static let numberRegex = try? NSRegularExpression(pattern: "\\b\\d+(?:\\.\\d+)?\\b", options: [])
    nonisolated(unsafe) private static let identifierRegex = try? NSRegularExpression(pattern: "`[^`]*`|\"[^\"]*\"", options: [])
    nonisolated(unsafe) private static let stringRegex = try? NSRegularExpression(pattern: "'(?:''|[^'])*'", options: [])
    nonisolated(unsafe) private static let lineCommentRegex = try? NSRegularExpression(pattern: "--[^\\n]*", options: [])
    nonisolated(unsafe) private static let blockCommentRegex = try? NSRegularExpression(pattern: "/\\*[\\s\\S]*?\\*/", options: [])
    nonisolated(unsafe) private static let dotRegex = try? NSRegularExpression(pattern: "([A-Za-z0-9_`\"]+)\\.([A-Za-z0-9_]*)$", options: [])
    nonisolated(unsafe) private static let wordRegex = try? NSRegularExpression(pattern: "([A-Za-z0-9_]+)$", options: [])
    nonisolated(unsafe) private static let tableRefRegex = try? NSRegularExpression(
        pattern: #"\b(?:FROM|JOIN|UPDATE|INTO)\s+(?:(?:`[^`]+`|"[^"]+"|[A-Za-z0-9_]+)\.)?(`[^`]+`|"[^"]+"|[A-Za-z0-9_]+)(?:\s+(?:AS\s+)?(`[^`]+`|"[^"]+"|[A-Za-z0-9_]+))?"#,
        options: [.caseInsensitive]
    )

    static func computeHighlightSpans(fullString: String, targetRange: NSRange) -> [HighlightSpan] {
        guard targetRange.length > 0 else { return [] }
        var spans: [HighlightSpan] = []
        spans.reserveCapacity(min(targetRange.length / 8, 4_096))

        if let regex = keywordRegex {
            for match in regex.matches(in: fullString, range: targetRange) {
                spans.append(HighlightSpan(range: match.range, kind: .keyword))
            }
        }
        if Task.isCancelled { return [] }
        if let regex = numberRegex {
            for match in regex.matches(in: fullString, range: targetRange) {
                spans.append(HighlightSpan(range: match.range, kind: .number))
            }
        }
        if Task.isCancelled { return [] }
        if let regex = identifierRegex {
            for match in regex.matches(in: fullString, range: targetRange) {
                spans.append(HighlightSpan(range: match.range, kind: .identifier))
            }
        }
        if Task.isCancelled { return [] }
        if let regex = stringRegex {
            for match in regex.matches(in: fullString, range: targetRange) {
                spans.append(HighlightSpan(range: match.range, kind: .string))
            }
        }
        if Task.isCancelled { return [] }
        if let regex = lineCommentRegex {
            for match in regex.matches(in: fullString, range: targetRange) {
                spans.append(HighlightSpan(range: match.range, kind: .comment))
            }
        }
        if Task.isCancelled { return [] }
        if let regex = blockCommentRegex {
            for match in regex.matches(in: fullString, range: targetRange) {
                spans.append(HighlightSpan(range: match.range, kind: .comment))
            }
        }
        return spans
    }

    static func computeCompletion(
        fullSQL: String,
        cursor: Int,
        force: Bool,
        completionItems: [SQLCompletionItem],
        columnsByTable: [String: [ColumnMetadata]],
        builtInItems: [SQLCompletionItem]
    ) -> CompletionResult {
        let nsString = fullSQL as NSString
        let safeCursor = max(0, min(cursor, nsString.length))
        let prefix = nsString.substring(to: safeCursor)

        if isSuppressedContext(prefix: prefix) {
            return .dismissed
        }
        if Task.isCancelled { return .dismissed }

        let (aliasToTable, referencedTables) = parseTableReferences(in: fullSQL)
        let tablesToPrefetch = referencedTables.filter { columnsByTable[$0.lowercased()] == nil }

        let prefixNS = prefix as NSString
        let prefixRange = NSRange(location: 0, length: prefixNS.length)

        var candidates: [SQLCompletionItem] = []
        var partial = ""
        var replaceRange = NSRange(location: safeCursor, length: 0)
        var allowEmptyQuery = force
        var pendingDotQualifier: String? = nil

        // 1. Dot-triggered completion (`t.`, `table.` or `db.`)
        if let dotRegex,
           let match = dotRegex.firstMatch(in: prefix, range: prefixRange),
           match.numberOfRanges >= 3 {
            allowEmptyQuery = true
            let rawQualifier = prefixNS.substring(with: match.range(at: 1))
            let qualifier = rawQualifier.trimmingCharacters(in: CharacterSet(charactersIn: "`\""))
            let qualifierKey = qualifier.lowercased()
            let partialRange = match.range(at: 2)
            partial = prefixNS.substring(with: partialRange)
            replaceRange = partialRange

            let resolvedTable = aliasToTable[qualifierKey] ?? qualifier
            let isKnownTableOrAlias = aliasToTable[qualifierKey] != nil
                || completionItems.contains { ($0.kind == .table || $0.kind == .view) && $0.text.caseInsensitiveCompare(resolvedTable) == .orderedSame }
            let isKnownDatabase = completionItems.contains { $0.kind == .database && $0.text.caseInsensitiveCompare(qualifier) == .orderedSame }
                || qualifierKey == "public"

            if let cols = columnsByTable[resolvedTable.lowercased()], !cols.isEmpty {
                candidates = cols.map { col in
                    SQLCompletionItem(text: col.name, kind: .column, detail: columnDetail(table: resolvedTable, col: col))
                }
            } else if isKnownTableOrAlias || !isKnownDatabase {
                pendingDotQualifier = resolvedTable
            }

            if isKnownDatabase && !isKnownTableOrAlias {
                let tableMatches = completionItems.filter { $0.kind == .table || $0.kind == .view }
                candidates.append(contentsOf: tableMatches)
            }
        } else if let wordRegex,
                  let match = wordRegex.firstMatch(in: prefix, range: prefixRange),
                  match.numberOfRanges >= 2 {
            let wordRange = match.range(at: 1)
            partial = prefixNS.substring(with: wordRange)
            replaceRange = wordRange
            candidates = rankedContextCandidates(
                beforeTokenOffset: wordRange.location,
                in: prefix,
                partial: partial,
                referencedTables: referencedTables,
                completionItems: completionItems,
                columnsByTable: columnsByTable,
                builtInItems: builtInItems
            )
        } else if let positional = detectPositionalTrigger(
            fullSQL: nsString,
            cursor: safeCursor,
            prefix: prefix,
            referencedTables: referencedTables
        ) {
            allowEmptyQuery = true
            partial = ""
            replaceRange = NSRange(location: safeCursor, length: 0)
            switch positional {
            case .table:
                let tables = completionItems
                    .filter { $0.kind == .table || $0.kind == .view }
                    .sorted { $0.text.localizedCaseInsensitiveCompare($1.text) == .orderedAscending }
                let dbs = completionItems
                    .filter { $0.kind == .database }
                    .sorted { $0.text.localizedCaseInsensitiveCompare($1.text) == .orderedAscending }
                candidates = tables + dbs

            case .columnAndFunction:
                var refCols: [SQLCompletionItem] = []
                for tbl in referencedTables {
                    if let cols = columnsByTable[tbl.lowercased()] {
                        for col in cols {
                            refCols.append(SQLCompletionItem(text: col.name, kind: .column, detail: columnDetail(table: tbl, col: col)))
                        }
                    }
                }
                let functions = builtInItems.filter { $0.kind == .function }
                candidates = refCols + functions
            }
        } else if force {
            allowEmptyQuery = true
            partial = ""
            replaceRange = NSRange(location: safeCursor, length: 0)
            candidates = rankedContextCandidates(
                beforeTokenOffset: safeCursor,
                in: prefix,
                partial: "",
                referencedTables: referencedTables,
                completionItems: completionItems,
                columnsByTable: columnsByTable,
                builtInItems: builtInItems
            )
        } else {
            return CompletionResult(
                items: [],
                partial: "",
                replaceRange: NSRange(location: NSNotFound, length: 0),
                allowEmptyQuery: false,
                pendingDotQualifier: nil,
                tablesToPrefetch: tablesToPrefetch,
                shouldDismiss: true
            )
        }

        if Task.isCancelled { return .dismissed }

        let filtered = filterAndDeduplicate(
            candidates: candidates,
            partial: partial,
            allowEmptyQuery: allowEmptyQuery,
            hasPendingDotQualifier: pendingDotQualifier != nil
        )

        return CompletionResult(
            items: filtered,
            partial: partial,
            replaceRange: replaceRange,
            allowEmptyQuery: allowEmptyQuery,
            pendingDotQualifier: pendingDotQualifier,
            tablesToPrefetch: tablesToPrefetch,
            shouldDismiss: false
        )
    }

    private static func isSuppressedContext(prefix: String) -> Bool {
        var inSingleQuote = false
        var inBlockComment = false
        var inLineComment = false
        var i = prefix.startIndex
        let end = prefix.endIndex
        while i < end {
            let ch = prefix[i]
            let nextIdx = prefix.index(after: i)
            let next: Character? = (nextIdx < end) ? prefix[nextIdx] : nil
            if inLineComment {
                if ch == "\n" { inLineComment = false }
                i = nextIdx
            } else if inBlockComment {
                if ch == "*" && next == "/" {
                    inBlockComment = false
                    i = prefix.index(after: nextIdx)
                } else {
                    i = nextIdx
                }
            } else if inSingleQuote {
                if ch == "'" {
                    if next == "'" {
                        i = prefix.index(after: nextIdx)
                    } else {
                        inSingleQuote = false
                        i = nextIdx
                    }
                } else {
                    i = nextIdx
                }
            } else {
                if ch == "'" {
                    inSingleQuote = true
                    i = nextIdx
                } else if ch == "-" && next == "-" {
                    inLineComment = true
                    i = prefix.index(after: nextIdx)
                } else if ch == "/" && next == "*" {
                    inBlockComment = true
                    i = prefix.index(after: nextIdx)
                } else {
                    i = nextIdx
                }
            }
        }
        return inSingleQuote || inBlockComment || inLineComment
    }

    private static func detectPositionalTrigger(
        fullSQL: NSString,
        cursor: Int,
        prefix: String,
        referencedTables: [String]
    ) -> PositionalTriggerKind? {
        guard let prevChar = prefix.last, prevChar.isWhitespace else { return nil }
        if cursor < fullSQL.length {
            let nextUnit = fullSQL.character(at: cursor)
            if let scalar = UnicodeScalar(nextUnit) {
                let nextChar = Character(scalar)
                if nextChar.isLetter || nextChar.isNumber || nextChar == "_" || nextChar == "`" || nextChar == "\"" {
                    return nil
                }
            }
        }

        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let words = trimmed
            .components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "();")))
            .filter { !$0.isEmpty }
        let lastToken = words.last?.uppercased() ?? ""

        if tableTriggerKeywords.contains(lastToken) {
            return .table
        }
        if columnTriggerKeywords.contains(lastToken) {
            if lastToken == "SELECT" || lastToken == "DISTINCT" {
                return referencedTables.isEmpty ? nil : .columnAndFunction
            }
            return .columnAndFunction
        }
        if trimmed.hasSuffix(","), !referencedTables.isEmpty {
            return .columnAndFunction
        }
        return nil
    }

    private static func columnDetail(table: String, col: ColumnMetadata) -> String {
        var parts: [String] = []
        let dtype = col.dataType.trimmingCharacters(in: .whitespacesAndNewlines)
        if !dtype.isEmpty {
            parts.append(dtype)
        }
        if col.isPrimaryKey {
            parts.append("PK")
        }
        if let comment = col.comment?.trimmingCharacters(in: .whitespacesAndNewlines), !comment.isEmpty {
            parts.append(comment)
        } else if !table.isEmpty {
            parts.append(table)
        }
        return parts.isEmpty ? table : parts.joined(separator: " · ")
    }

    private static func parseTableReferences(in sql: String) -> (aliasToTable: [String: String], tables: [String]) {
        guard let regex = tableRefRegex else { return ([:], []) }
        let nsSQL = sql as NSString
        let fullRange = NSRange(location: 0, length: nsSQL.length)
        var aliasToTable: [String: String] = [:]
        var tables: [String] = []
        var seenTables = Set<String>()

        for match in regex.matches(in: sql, range: fullRange) {
            guard match.numberOfRanges >= 2, match.range(at: 1).location != NSNotFound else { continue }
            let rawTable = nsSQL.substring(with: match.range(at: 1))
            let table = rawTable.trimmingCharacters(in: CharacterSet(charactersIn: "`\""))
            let tableKey = table.lowercased()
            guard !tableKey.isEmpty, !aliasStopWords.contains(table.uppercased()) else { continue }

            if seenTables.insert(tableKey).inserted {
                tables.append(table)
            }
            aliasToTable[tableKey] = table

            if match.numberOfRanges >= 3, match.range(at: 2).location != NSNotFound {
                let rawAlias = nsSQL.substring(with: match.range(at: 2))
                let alias = rawAlias.trimmingCharacters(in: CharacterSet(charactersIn: "`\""))
                if !alias.isEmpty && !aliasStopWords.contains(alias.uppercased()) {
                    aliasToTable[alias.lowercased()] = table
                }
            }
        }
        return (aliasToTable, tables)
    }

    private static func rankedContextCandidates(
        beforeTokenOffset offset: Int,
        in prefix: String,
        partial: String,
        referencedTables: [String],
        completionItems: [SQLCompletionItem],
        columnsByTable: [String: [ColumnMetadata]],
        builtInItems: [SQLCompletionItem]
    ) -> [SQLCompletionItem] {
        let before = (prefix as NSString).substring(to: max(0, offset))
        let prevWord = before
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",();")))
            .last?
            .uppercased() ?? ""

        let isTableContext = tableTriggerKeywords.contains(prevWord)
        let isColumnContext = columnTriggerKeywords.contains(prevWord)

        let priorityOrder: [SQLCompletionKind]
        if isTableContext {
            priorityOrder = [.table, .view, .database, .keyword, .column, .function]
        } else if isColumnContext {
            priorityOrder = [.column, .function, .table, .view, .keyword, .database]
        } else {
            priorityOrder = [.column, .keyword, .table, .view, .function, .database]
        }

        let query = partial.lowercased()

        // 当前 SQL 中引用的表字段优先排在最前
        var referencedColumnItems: [SQLCompletionItem] = []
        for tbl in referencedTables {
            if let cols = columnsByTable[tbl.lowercased()] {
                for col in cols {
                    if query.isEmpty || col.name.lowercased().contains(query) {
                        referencedColumnItems.append(SQLCompletionItem(text: col.name, kind: .column, detail: columnDetail(table: tbl, col: col)))
                    }
                }
            }
        }

        let rankMap = Dictionary(uniqueKeysWithValues: priorityOrder.enumerated().map { ($0.element, $0.offset) })
        // 先按 query 过滤再排序，避免在数千个对象上做全量排序
        let matchingRest: [SQLCompletionItem]
        if query.isEmpty {
            matchingRest = completionItems + builtInItems
        } else {
            var filtered: [SQLCompletionItem] = []
            filtered.reserveCapacity(128)
            for item in completionItems where item.text.lowercased().contains(query) {
                filtered.append(item)
            }
            for item in builtInItems where item.text.lowercased().contains(query) {
                filtered.append(item)
            }
            matchingRest = filtered
        }

        let sortedRest = matchingRest.sorted { lhs, rhs in
            let lRank = rankMap[lhs.kind] ?? 99
            let rRank = rankMap[rhs.kind] ?? 99
            if lRank != rRank { return lRank < rRank }
            return lhs.text.localizedCaseInsensitiveCompare(rhs.text) == .orderedAscending
        }

        if isTableContext {
            return sortedRest + referencedColumnItems
        }
        return referencedColumnItems + sortedRest
    }

    private static func filterAndDeduplicate(
        candidates: [SQLCompletionItem],
        partial: String,
        allowEmptyQuery: Bool,
        hasPendingDotQualifier: Bool
    ) -> [SQLCompletionItem] {
        let query = partial.lowercased()
        if query.isEmpty && !allowEmptyQuery && !hasPendingDotQualifier {
            return []
        }

        var seen = Set<String>()
        var prefixMatches: [SQLCompletionItem] = []
        var containsMatches: [SQLCompletionItem] = []
        var fuzzyMatches: [SQLCompletionItem] = []

        func isSubsequence(_ needle: String, of haystack: String) -> Bool {
            var nIdx = needle.startIndex
            var hIdx = haystack.startIndex
            while nIdx < needle.endIndex && hIdx < haystack.endIndex {
                if needle[nIdx] == haystack[hIdx] {
                    nIdx = needle.index(after: nIdx)
                }
                hIdx = haystack.index(after: hIdx)
            }
            return nIdx == needle.endIndex
        }

        for item in candidates {
            guard seen.insert(item.id).inserted else { continue }
            if query.isEmpty {
                prefixMatches.append(item)
                if prefixMatches.count >= 60 { break }
            } else {
                let lower = item.text.lowercased()
                if lower.hasPrefix(query) {
                    prefixMatches.append(item)
                } else if lower.contains(query) {
                    containsMatches.append(item)
                } else if query.count >= 2 && isSubsequence(query, of: lower) {
                    fuzzyMatches.append(item)
                }
            }
        }

        return Array((prefixMatches + containsMatches + fuzzyMatches).prefix(60))
    }
}

/// 缩进式 SQL 格式化器（支持 CTE/子查询/CASE/JOIN/CREATE TABLE，保留字符串字面量、引号标识符与注释原样）
enum SQLFormatter {
    private static let majorClauses = [
        "LEFT OUTER JOIN", "RIGHT OUTER JOIN", "FULL OUTER JOIN",
        "INNER JOIN", "LEFT JOIN", "RIGHT JOIN", "FULL JOIN", "CROSS JOIN",
        "ORDER BY", "GROUP BY", "PARTITION BY", "UNION ALL", "INSERT INTO", "DELETE FROM",
        "ON CONFLICT", "DO UPDATE SET", "CREATE TABLE", "ALTER TABLE",
        "SELECT", "FROM", "WHERE", "HAVING", "LIMIT", "OFFSET", "VALUES", "SET",
        "JOIN", "UNION", "INTERSECT", "EXCEPT", "RETURNING", "WITH", "UPDATE",
    ]

    private static let indentedSubClauses = [
        "AND", "OR", "ON", "WHEN", "THEN", "ELSE",
    ]

    private enum Token {
        case literal(String)
        case comment(String)
        case code(String)
    }

    static func format(_ raw: String, isPostgreSQL: Bool = false) -> String {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return raw }
        let tokens = tokenize(raw, isPostgreSQL: isPostgreSQL)
        var rawFormatted = ""
        rawFormatted.reserveCapacity(raw.count + 64)

        for token in tokens {
            switch token {
            case .literal(let s):
                rawFormatted.append(s)
            case .comment(let s):
                rawFormatted.append(s)
            case .code(let s):
                rawFormatted.append(formatCodeSegment(s, atStart: rawFormatted.isEmpty))
            }
        }

        // Apply structural indentation based on parentheses & CASE/END nesting depth
        let lines = rawFormatted.components(separatedBy: "\n")
        var indented: [String] = []
        indented.reserveCapacity(lines.count)
        var depth = 0
        var inWhereOrHaving = false

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                if indented.last?.isEmpty == false {
                    indented.append("")
                }
                continue
            }

            let upper = trimmed.uppercased()
            // Decrease depth before printing closing ')' or END
            if trimmed.hasPrefix(")") || upper == "END" || upper.hasPrefix("END ") || upper.hasPrefix("END,") || upper.hasPrefix("END;") {
                depth = max(0, depth - 1)
            }

            let isSubClause = upper.hasPrefix("AND ") || upper.hasPrefix("OR ")
                || upper.hasPrefix("ON ") || upper.hasPrefix("WHEN ")
                || upper.hasPrefix("THEN ") || upper.hasPrefix("ELSE")
            let isMajorReset = upper.hasPrefix("SELECT") || upper.hasPrefix("FROM")
                || upper.hasPrefix("WHERE") || upper.hasPrefix("GROUP BY")
                || upper.hasPrefix("ORDER BY") || upper.hasPrefix("HAVING")
                || upper.hasPrefix("LIMIT") || upper.hasPrefix("UNION")
                || upper.hasPrefix("LEFT ") || upper.hasPrefix("RIGHT ")
                || upper.hasPrefix("INNER ") || upper.hasPrefix("JOIN ")

            if upper.hasPrefix("WHERE") || upper.hasPrefix("HAVING") {
                inWhereOrHaving = true
            } else if isMajorReset {
                inWhereOrHaving = false
            }

            let extraIndent = (isSubClause && (inWhereOrHaving || upper.hasPrefix("ON ") || upper.hasPrefix("WHEN ") || upper.hasPrefix("THEN ") || upper.hasPrefix("ELSE"))) ? 1 : 0
            let prefix = String(repeating: "  ", count: max(0, depth + extraIndent))
            indented.append(prefix + trimmed)

            // Update depth for next line (count unbalanced parens outside literals on this line)
            let delta = netParenDelta(in: trimmed)
            if delta > 0 {
                depth += delta
            } else if delta < 0 && !trimmed.hasPrefix(")") {
                depth = max(0, depth + delta)
            }
            if upper.contains("CASE ") || upper == "CASE" {
                if !upper.contains(" END") && !upper.hasSuffix("END") {
                    depth += 1
                }
            }
            if trimmed.hasSuffix(";") {
                depth = 0
                inWhereOrHaving = false
            }
        }

        return indented.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
    }

    private static func netParenDelta(in line: String) -> Int {
        var delta = 0
        var inSingle = false
        var inDouble = false
        var prev: Character = "\0"
        for ch in line {
            if ch == "'" && !inDouble && prev != "\\" {
                inSingle.toggle()
            } else if ch == "\"" && !inSingle && prev != "\\" {
                inDouble.toggle()
            } else if !inSingle && !inDouble {
                if ch == "(" { delta += 1 }
                else if ch == ")" { delta -= 1 }
            }
            prev = ch
        }
        return delta
    }

    private static let majorClauseRegexes: [(clause: String, regex: NSRegularExpression)] = majorClauses.compactMap { clause in
        let pattern = "(?i)(^|\\s+)\\b(\(NSRegularExpression.escapedPattern(for: clause)))\\b"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        return (clause, regex)
    }

    private static let subClauseRegexes: [(clause: String, regex: NSRegularExpression)] = indentedSubClauses.compactMap { clause in
        let pattern = "(?i)(\\s+)\\b(\(NSRegularExpression.escapedPattern(for: clause)))\\b"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        return (clause, regex)
    }

    private static func formatCodeSegment(_ segment: String, atStart: Bool) -> String {
        let hadLeadingWS = segment.first?.isWhitespace == true
        let hadTrailingWS = segment.last?.isWhitespace == true
        var collapsed = segment
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")

        guard !collapsed.isEmpty else {
            return segment.contains("\n") ? "\n" : " "
        }

        for item in majorClauseRegexes {
            let range = NSRange(location: 0, length: (collapsed as NSString).length)
            collapsed = item.regex.stringByReplacingMatches(
                in: collapsed,
                range: range,
                withTemplate: "\n\(item.clause)"
            )
        }

        for item in subClauseRegexes {
            let range = NSRange(location: 0, length: (collapsed as NSString).length)
            collapsed = item.regex.stringByReplacingMatches(
                in: collapsed,
                range: range,
                withTemplate: "\n\(item.clause)"
            )
        }

        // Break semicolons onto their own statement block
        collapsed = collapsed.replacingOccurrences(of: "; ", with: ";\n\n")

        if atStart, collapsed.hasPrefix("\n") {
            collapsed.removeFirst()
        } else if !atStart && hadLeadingWS && !collapsed.hasPrefix("\n") {
            collapsed = " " + collapsed
        }
        if hadTrailingWS && !collapsed.hasSuffix("\n") {
            collapsed.append(" ")
        }
        return collapsed
    }

    private static func matchDollarTag(in chars: [Character], at index: Int) -> [Character]? {
        guard index < chars.count, chars[index] == "$" else { return nil }
        var j = index + 1
        if j < chars.count && chars[j] == "$" {
            return ["$", "$"]
        }
        guard j < chars.count, (chars[j].isLetter || chars[j] == "_") else { return nil }
        j += 1
        while j < chars.count && (chars[j].isLetter || chars[j].isNumber || chars[j] == "_") {
            j += 1
        }
        guard j < chars.count, chars[j] == "$" else { return nil }
        return Array(chars[index...j])
    }

    private static func tokenize(_ raw: String, isPostgreSQL: Bool) -> [Token] {
        var tokens: [Token] = []
        let chars = Array(raw)
        var i = 0
        var codeStart = 0

        func flushCode(upTo end: Int) {
            if end > codeStart {
                tokens.append(.code(String(chars[codeStart..<end])))
            }
        }

        while i < chars.count {
            let ch = chars[i]
            // Single-line comment -- ...
            if ch == "-", i + 1 < chars.count, chars[i + 1] == "-" {
                flushCode(upTo: i)
                let start = i
                i += 2
                while i < chars.count && chars[i] != "\n" { i += 1 }
                if i < chars.count && chars[i] == "\n" { i += 1 }
                tokens.append(.comment(String(chars[start..<i])))
                codeStart = i
                continue
            }
            // MySQL single-line comment # ... (PostgreSQL uses #>, #>>, #- for JSONB)
            if !isPostgreSQL && ch == "#" {
                flushCode(upTo: i)
                let start = i
                i += 1
                while i < chars.count && chars[i] != "\n" { i += 1 }
                if i < chars.count && chars[i] == "\n" { i += 1 }
                tokens.append(.comment(String(chars[start..<i])))
                codeStart = i
                continue
            }
            // Block comment /* ... */ (supports nesting in PostgreSQL)
            if ch == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                flushCode(upTo: i)
                let start = i
                i += 2
                var depth = 1
                while i < chars.count && depth > 0 {
                    if isPostgreSQL && i + 1 < chars.count && chars[i] == "/" && chars[i + 1] == "*" {
                        depth += 1
                        i += 2
                    } else if i + 1 < chars.count && chars[i] == "*" && chars[i + 1] == "/" {
                        depth -= 1
                        i += 2
                    } else {
                        i += 1
                    }
                }
                tokens.append(.comment(String(chars[start..<i])))
                codeStart = i
                continue
            }
            // PostgreSQL dollar-quoted string $$...$$ or $tag$...$tag$
            if isPostgreSQL && ch == "$", let tag = matchDollarTag(in: chars, at: i) {
                flushCode(upTo: i)
                let start = i
                i += tag.count
                let tagLen = tag.count
                while i + tagLen <= chars.count {
                    var matched = true
                    for k in 0..<tagLen where chars[i + k] != tag[k] {
                        matched = false
                        break
                    }
                    if matched {
                        i += tagLen
                        break
                    }
                    i += 1
                }
                if i > chars.count { i = chars.count }
                tokens.append(.literal(String(chars[start..<i])))
                codeStart = i
                continue
            }
            // PostgreSQL escape string E'...' / e'...'
            if isPostgreSQL && (ch == "E" || ch == "e"), i + 1 < chars.count, chars[i + 1] == "'" {
                let prevIsIdent = i > 0 && (chars[i - 1].isLetter || chars[i - 1].isNumber || chars[i - 1] == "_")
                if !prevIsIdent {
                    flushCode(upTo: i)
                    let start = i
                    i += 2
                    while i < chars.count {
                        let cur = chars[i]
                        if cur == "\\" && i + 1 < chars.count {
                            i += 2
                            continue
                        }
                        if cur == "'" {
                            if i + 1 < chars.count && chars[i + 1] == "'" {
                                i += 2
                                continue
                            }
                            i += 1
                            break
                        }
                        i += 1
                    }
                    tokens.append(.literal(String(chars[start..<i])))
                    codeStart = i
                    continue
                }
            }
            // Quoted string / identifier: '...', "...", `...`
            if ch == "'" || ch == "\"" || ch == "`" {
                let quote = ch
                flushCode(upTo: i)
                let start = i
                i += 1
                let allowBackslashEscape = !isPostgreSQL && quote != "`"
                while i < chars.count {
                    let cur = chars[i]
                    if allowBackslashEscape && cur == "\\" && i + 1 < chars.count {
                        i += 2
                        continue
                    }
                    if cur == quote {
                        if i + 1 < chars.count && chars[i + 1] == quote {
                            i += 2
                            continue
                        }
                        i += 1
                        break
                    }
                    i += 1
                }
                tokens.append(.literal(String(chars[start..<i])))
                codeStart = i
                continue
            }
            i += 1
        }
        flushCode(upTo: chars.count)
        return tokens
    }
}
