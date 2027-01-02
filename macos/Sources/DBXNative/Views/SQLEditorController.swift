import AppKit
import Observation
import SwiftUI

/// Bridges `SQLTextEditor`'s `NSTextView` with SwiftUI toolbar controls, inline Find/Replace,
/// selection-aware SQL execution, statement-at-cursor extraction, and SQL editing actions.
@Observable
@MainActor
final class SQLEditorController {
    weak var textView: NSTextView?

    // Selection & cursor state mirrored to SwiftUI toolbar/status bar
    var selectedText: String = ""
    var cursorLine: Int = 1
    var cursorColumn: Int = 1
    var selectionLength: Int = 0
    var hasSelection: Bool {
        !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // Dialect & editor display preferences
    var isPostgreSQL: Bool = false
    var wordWrapEnabled: Bool = true
    var runCurrentStatementByDefault: Bool = true

    // Dialect-aware statement extraction hook (backed by Rust dbx-sql-core)
    var statementAtCursorResolver: ((String, Int) -> String)? = nil

    // Diagnostics & error jump state
    var diagnostics: [SQLDiagnostic] = []
    var activeErrorHighlightRange: NSRange? = nil
    var bracketHighlightRanges: [NSRange] = []

    // Go to Line bar (⌘L)
    var isGoToLineVisible: Bool = false
    var goToLineInput: String = ""
    var goToLineFocusToken: Int = 0

    // Per-tab editor state & UndoManager isolation (M2-02)
    struct EditorTabSnapshot {
        var selectedRange: NSRange
        var scrollOrigin: NSPoint
    }
    private var tabSnapshots: [UUID: EditorTabSnapshot] = [:]
    private var tabUndoManagers: [UUID: UndoManager] = [:]

    // Active snippet tabstop ranges (M2-06)
    private var pendingTabstops: [NSRange] = []

    // Inline Find & Replace state
    var isFindBarVisible: Bool = false
    var isReplaceVisible: Bool = false
    var findQuery: String = ""
    var replaceText: String = ""
    var matchCase: Bool = false
    var wholeWord: Bool = false
    var useRegex: Bool = false
    var matchRanges: [NSRange] = []
    var currentMatchIndex: Int = -1
    var findFocusToken: Int = 0
    var regexError: Bool = false

    private static let allMatchHighlightColor = NSColor.systemYellow.withAlphaComponent(0.32)
    private static let activeMatchHighlightColor = NSColor.systemOrange.withAlphaComponent(0.55)
    private static let currentStatementHighlightColor = NSColor.controlAccentColor.withAlphaComponent(0.055)
    private static let currentLineHighlightColor = NSColor.selectedTextBackgroundColor.withAlphaComponent(0.08)
    private static let errorHighlightColor = NSColor.systemRed.withAlphaComponent(0.18)
    private static let bracketHighlightColor = NSColor.systemBlue.withAlphaComponent(0.24)

    func undoManager(for tabID: UUID) -> UndoManager {
        if let existing = tabUndoManagers[tabID] {
            return existing
        }
        let manager = UndoManager()
        tabUndoManagers[tabID] = manager
        return manager
    }

    func saveTabState(for tabID: UUID, from textView: NSTextView) {
        let origin = textView.enclosingScrollView?.contentView.bounds.origin ?? .zero
        tabSnapshots[tabID] = EditorTabSnapshot(selectedRange: textView.selectedRange(), scrollOrigin: origin)
    }

    func restoreTabState(for tabID: UUID, into textView: NSTextView) {
        let nsLen = (textView.string as NSString).length
        if let snap = tabSnapshots[tabID] {
            let loc = min(snap.selectedRange.location, nsLen)
            let len = min(snap.selectedRange.length, max(0, nsLen - loc))
            textView.setSelectedRange(NSRange(location: loc, length: len))
            if let clipView = textView.enclosingScrollView?.contentView {
                clipView.scroll(to: snap.scrollOrigin)
                textView.enclosingScrollView?.reflectScrolledClipView(clipView)
            }
        } else {
            textView.setSelectedRange(NSRange(location: nsLen, length: 0))
            textView.scrollRangeToVisible(NSRange(location: nsLen, length: 0))
            DispatchQueue.main.async { [weak textView] in
                guard let tv = textView, let window = tv.window else { return }
                window.makeFirstResponder(tv)
                let end = (tv.string as NSString).length
                tv.setSelectedRange(NSRange(location: end, length: 0))
            }
        }
        pendingTabstops.removeAll()
        activeErrorHighlightRange = nil
        updateSelection(from: textView)
    }

    func removeTabState(for tabID: UUID) {
        tabSnapshots.removeValue(forKey: tabID)
        tabUndoManagers.removeValue(forKey: tabID)
    }

    func updateSelection(from textView: NSTextView) {
        let range = textView.selectedRange()
        let nsText = textView.string as NSString
        let safeLoc = min(max(0, range.location), nsText.length)
        if range.length > 0 && NSMaxRange(range) <= nsText.length {
            let sel = nsText.substring(with: range)
            if selectedText != sel {
                selectedText = sel
            }
            if selectionLength != range.length {
                selectionLength = range.length
            }
        } else {
            if !selectedText.isEmpty { selectedText = "" }
            if selectionLength != 0 { selectionLength = 0 }
        }

        // Compute 1-based Ln / Col efficiently
        var line = 1
        var lastNewline = -1
        if safeLoc > 0 {
            var i = 0
            while i < safeLoc {
                if nsText.character(at: i) == 10 {
                    line += 1
                    lastNewline = i
                }
                i += 1
            }
        }
        let col = safeLoc - lastNewline
        if cursorLine != line { cursorLine = line }
        if cursorColumn != col { cursorColumn = col }
        reapplyAllOverlays()
    }

    func setDiagnostics(_ newDiagnostics: [SQLDiagnostic]) {
        guard diagnostics != newDiagnostics else { return }
        diagnostics = newDiagnostics
        reapplyAllOverlays()
    }

    func setBracketHighlightRanges(_ ranges: [NSRange]) {
        guard bracketHighlightRanges != ranges else { return }
        bracketHighlightRanges = ranges
        reapplyAllOverlays()
    }

    func clearErrorHighlight() {
        guard activeErrorHighlightRange != nil else { return }
        activeErrorHighlightRange = nil
        reapplyAllOverlays()
    }

    func openGoToLine() {
        isGoToLineVisible = true
        goToLineInput = "\(cursorLine)"
        goToLineFocusToken &+= 1
    }

    func closeGoToLine() {
        isGoToLineVisible = false
        focusEditor()
    }

    func jumpToLine(_ targetLine: Int, column targetColumn: Int = 1, highlightError: Bool = false) {
        guard let tv = textView else { return }
        let nsText = tv.string as NSString
        let len = nsText.length
        let clampedLine = max(1, targetLine)
        var currentLine = 1
        var lineStart = 0
        while currentLine < clampedLine && lineStart < len {
            if nsText.character(at: lineStart) == 10 {
                currentLine += 1
            }
            lineStart += 1
        }
        let lineRange = nsText.lineRange(for: NSRange(location: min(lineStart, len), length: 0))
        let colOffset = max(0, targetColumn - 1)
        let targetLoc = min(NSMaxRange(lineRange), lineRange.location + colOffset)
        let safeLoc = min(targetLoc, len)
        tv.setSelectedRange(NSRange(location: safeLoc, length: 0))
        tv.scrollRangeToVisible(lineRange)
        if highlightError {
            activeErrorHighlightRange = lineRange
        }
        updateSelection(from: tv)
        focusEditor()
    }

    func jumpToErrorLocation(_ location: SQLErrorLocation) {
        if let line = location.line {
            jumpToLine(line, column: location.column ?? 1, highlightError: true)
            return
        }
        if let offset = location.offset, let tv = textView {
            let nsText = tv.string as NSString
            let safeLoc = min(max(0, offset), nsText.length)
            let lineRange = nsText.lineRange(for: NSRange(location: safeLoc, length: 0))
            tv.setSelectedRange(NSRange(location: safeLoc, length: 0))
            tv.scrollRangeToVisible(lineRange)
            activeErrorHighlightRange = lineRange
            updateSelection(from: tv)
            focusEditor()
        }
    }

    func utf16Range(for diagnostic: SQLDiagnostic, in nsText: NSString) -> NSRange? {
        let len = nsText.length
        guard len > 0 else { return nil }
        func offsetFor(line targetLine: Int, col targetCol: Int) -> Int {
            var line = 1
            var i = 0
            while line < targetLine && i < len {
                if nsText.character(at: i) == 10 { line += 1 }
                i += 1
            }
            return min(len, i + max(0, targetCol - 1))
        }
        let start = offsetFor(line: max(1, diagnostic.startLine), col: max(1, diagnostic.startColumn))
        let rawEnd = offsetFor(line: max(1, diagnostic.endLine), col: max(1, diagnostic.endColumn))
        let end = max(min(len, start + 1), rawEnd)
        guard start < len else { return NSRange(location: max(0, len - 1), length: 1) }
        return NSRange(location: start, length: max(1, min(len - start, end - start)))
    }

    /// Unified overlay pass: current-line highlight, Find matches, error highlight, bracket matching,
    /// and diagnostic underlines — never clobbers one layer when updating another.
    func reapplyAllOverlays() {
        guard let tv = textView, let layoutManager = tv.layoutManager else { return }
        if tv.hasMarkedText() { return }
        let nsText = tv.string as NSString
        let nsLen = nsText.length
        let fullRange = NSRange(location: 0, length: nsLen)
        guard fullRange.length > 0 else { return }

        layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: fullRange)
        layoutManager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: fullRange)
        layoutManager.removeTemporaryAttribute(.underlineColor, forCharacterRange: fullRange)

        // 0. Subtle active SQL statement highlight when multiple statements exist
        let sel = tv.selectedRange()
        if sel.length == 0 && sel.location <= nsLen {
            if let stmtRange = activeStatementRangeIfMultiStatement(in: nsText, cursor: sel.location),
               stmtRange.length > 0, NSMaxRange(stmtRange) <= nsLen
            {
                layoutManager.addTemporaryAttribute(.backgroundColor, value: Self.currentStatementHighlightColor, forCharacterRange: stmtRange)
            }
        }

        // 1. Subtle current line highlight (only when no multi-char selection)
        if sel.length == 0 && sel.location <= nsLen {
            let lineRange = nsText.lineRange(for: NSRange(location: sel.location, length: 0))
            if lineRange.length > 0 && NSMaxRange(lineRange) <= nsLen {
                layoutManager.addTemporaryAttribute(.backgroundColor, value: Self.currentLineHighlightColor, forCharacterRange: lineRange)
            }
        }

        // 2. Active error highlight
        if let errRange = activeErrorHighlightRange, NSMaxRange(errRange) <= nsLen, errRange.length > 0 {
            layoutManager.addTemporaryAttribute(.backgroundColor, value: Self.errorHighlightColor, forCharacterRange: errRange)
        }

        // 3. Find matches
        if isFindBarVisible {
            for (idx, range) in matchRanges.enumerated() where NSMaxRange(range) <= nsLen && range.length > 0 {
                let color = (idx == currentMatchIndex) ? Self.activeMatchHighlightColor : Self.allMatchHighlightColor
                layoutManager.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: range)
            }
        }

        // 4. Bracket matching
        for range in bracketHighlightRanges where NSMaxRange(range) <= nsLen && range.length > 0 {
            layoutManager.addTemporaryAttribute(.backgroundColor, value: Self.bracketHighlightColor, forCharacterRange: range)
        }

        // 5. Real-time diagnostic underlines
        for diag in diagnostics {
            if let range = utf16Range(for: diag, in: nsText), NSMaxRange(range) <= nsLen, range.length > 0 {
                let color: NSColor = diag.isError ? .systemRed : .systemOrange
                let style = NSUnderlineStyle.patternDot.rawValue | NSUnderlineStyle.thick.rawValue
                layoutManager.addTemporaryAttribute(.underlineStyle, value: style, forCharacterRange: range)
                layoutManager.addTemporaryAttribute(.underlineColor, value: color, forCharacterRange: range)
            }
        }
    }

    // MARK: - Find & Replace

    func openFind(showReplace: Bool) {
        isFindBarVisible = true
        if showReplace {
            isReplaceVisible = true
        }
        // Pre-fill find query with current single-line selection if available
        if let tv = textView {
            let range = tv.selectedRange()
            let nsText = tv.string as NSString
            if range.length > 0 && NSMaxRange(range) <= nsText.length {
                let sel = nsText.substring(with: range)
                if !sel.contains("\n") && sel.count <= 160 {
                    findQuery = sel
                }
            }
        }
        findFocusToken &+= 1
        recomputeMatches(selectNearest: true)
    }

    func closeFind() {
        isFindBarVisible = false
        clearFindHighlights()
        focusEditor()
    }

    func focusEditor() {
        guard let tv = textView else { return }
        tv.window?.makeFirstResponder(tv)
    }

    func clearFindHighlights() {
        matchRanges = []
        currentMatchIndex = -1
        regexError = false
        reapplyAllOverlays()
    }

    func recomputeMatches(selectNearest: Bool) {
        guard isFindBarVisible, let tv = textView else {
            return
        }
        let text = tv.string
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)

        guard !findQuery.isEmpty, fullRange.length > 0 else {
            matchRanges = []
            currentMatchIndex = -1
            regexError = false
            return
        }

        var pattern: String
        if useRegex {
            pattern = findQuery
        } else {
            pattern = NSRegularExpression.escapedPattern(for: findQuery)
        }
        if wholeWord {
            pattern = "\\b(?:\(pattern))\\b"
        }

        var options: NSRegularExpression.Options = []
        if !matchCase {
            options.insert(.caseInsensitive)
        }

        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            matchRanges = []
            currentMatchIndex = -1
            regexError = true
            return
        }

        regexError = false
        let matches = regex.matches(in: text, options: [], range: fullRange)
            .map(\.range)
            .filter { $0.length > 0 }
        matchRanges = matches

        guard !matches.isEmpty else {
            currentMatchIndex = -1
            return
        }

        if selectNearest {
            let cursor = tv.selectedRange().location
            if let idx = matches.firstIndex(where: { $0.location >= cursor }) {
                currentMatchIndex = idx
            } else {
                currentMatchIndex = 0
            }
        } else if currentMatchIndex < 0 || currentMatchIndex >= matches.count {
            currentMatchIndex = 0
        }

        applyFindHighlights(scrollToActive: selectNearest)
    }

    func findNext() {
        guard isFindBarVisible else {
            openFind(showReplace: false)
            return
        }
        if matchRanges.isEmpty {
            recomputeMatches(selectNearest: true)
            return
        }
        currentMatchIndex = (currentMatchIndex + 1) % matchRanges.count
        applyFindHighlights(scrollToActive: true)
        selectActiveMatchInEditor()
    }

    func findPrevious() {
        guard isFindBarVisible else {
            openFind(showReplace: false)
            return
        }
        if matchRanges.isEmpty {
            recomputeMatches(selectNearest: true)
            return
        }
        currentMatchIndex = (currentMatchIndex - 1 + matchRanges.count) % matchRanges.count
        applyFindHighlights(scrollToActive: true)
        selectActiveMatchInEditor()
    }

    func replaceCurrent() {
        guard let tv = textView,
              currentMatchIndex >= 0,
              currentMatchIndex < matchRanges.count
        else { return }

        let targetRange = matchRanges[currentMatchIndex]
        let nsText = tv.string as NSString
        guard NSMaxRange(targetRange) <= nsText.length else {
            recomputeMatches(selectNearest: true)
            return
        }

        let replacement = resolvedReplacement(in: nsText, range: targetRange)
        if tv.shouldChangeText(in: targetRange, replacementString: replacement) {
            tv.replaceCharacters(in: targetRange, with: replacement)
            tv.didChangeText()
            let nextCursor = targetRange.location + (replacement as NSString).length
            tv.setSelectedRange(NSRange(location: nextCursor, length: 0))
        }
        recomputeMatches(selectNearest: true)
        selectActiveMatchInEditor()
    }

    func replaceAll() {
        guard let tv = textView, !findQuery.isEmpty else { return }
        let source = tv.string
        let nsSource = source as NSString
        let fullRange = NSRange(location: 0, length: nsSource.length)
        guard fullRange.length > 0 else { return }

        let pattern = useRegex
            ? (wholeWord ? "\\b(?:\(findQuery))\\b" : findQuery)
            : (wholeWord ? "\\b\(NSRegularExpression.escapedPattern(for: findQuery))\\b" : NSRegularExpression.escapedPattern(for: findQuery))
        var options: NSRegularExpression.Options = []
        if !matchCase { options.insert(.caseInsensitive) }

        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return }
        let matches = regex.matches(in: source, options: [], range: fullRange)
        guard !matches.isEmpty else {
            recomputeMatches(selectNearest: false)
            return
        }

        let mutable = NSMutableString(string: source)
        for match in matches.reversed() {
            let replacement = useRegex
                ? regex.replacementString(for: match, in: source, offset: 0, template: replaceText)
                : replaceText
            mutable.replaceCharacters(in: match.range, with: replacement)
        }
        let newString = mutable as String
        if tv.shouldChangeText(in: fullRange, replacementString: newString) {
            tv.textStorage?.replaceCharacters(in: fullRange, with: newString)
            tv.didChangeText()
        }
        recomputeMatches(selectNearest: false)
    }

    private func resolvedReplacement(in nsText: NSString, range: NSRange) -> String {
        guard useRegex else { return replaceText }
        var pattern = findQuery
        if wholeWord { pattern = "\\b(?:\(pattern))\\b" }
        var options: NSRegularExpression.Options = []
        if !matchCase { options.insert(.caseInsensitive) }
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options),
              let match = regex.firstMatch(in: nsText as String, options: [], range: range)
        else { return replaceText }
        return regex.replacementString(for: match, in: nsText as String, offset: 0, template: replaceText)
    }

    private func applyFindHighlights(scrollToActive: Bool) {
        reapplyAllOverlays()
        if scrollToActive, let tv = textView, currentMatchIndex >= 0, currentMatchIndex < matchRanges.count {
            tv.scrollRangeToVisible(matchRanges[currentMatchIndex])
        }
    }

    private func selectActiveMatchInEditor() {
        guard let tv = textView,
              currentMatchIndex >= 0,
              currentMatchIndex < matchRanges.count
        else { return }
        let range = matchRanges[currentMatchIndex]
        guard NSMaxRange(range) <= (tv.string as NSString).length else { return }
        tv.setSelectedRange(range)
        tv.scrollRangeToVisible(range)
    }

    // MARK: - SQL Statement Extraction & Editing Helpers

    /// Returns the trimmed UTF-16 NSRange of the statement enclosing `cursor` only when the editor
    /// contains 2+ non-empty top-level statements, giving users clear visual statement boundaries.
    private func activeStatementRangeIfMultiStatement(in nsText: NSString, cursor: Int) -> NSRange? {
        let len = nsText.length
        guard len > 0, len <= 60_000 else { return nil }
        let rawRanges = splitTopLevelStatementRanges(in: nsText)
        let nonEmptyRanges: [NSRange] = rawRanges.compactMap { range in
            trimWhitespaceRange(range, in: nsText)
        }
        guard nonEmptyRanges.count > 1 else { return nil }
        let clampedCursor = min(max(0, cursor), len)
        for (idx, raw) in rawRanges.enumerated() {
            let endWithSemicolon = min(len, NSMaxRange(raw) + 1)
            if clampedCursor >= raw.location && clampedCursor <= endWithSemicolon {
                if let trimmed = trimWhitespaceRange(raw, in: nsText) {
                    return trimmed
                }
                // Cursor is in trailing whitespace after a statement; highlight preceding non-empty statement
                for prev in rawRanges[..<idx].reversed() {
                    if let trimmed = trimWhitespaceRange(prev, in: nsText) {
                        return trimmed
                    }
                }
            }
        }
        return nonEmptyRanges.last(where: { $0.location <= clampedCursor }) ?? nonEmptyRanges.first
    }

    private func trimWhitespaceRange(_ range: NSRange, in nsText: NSString) -> NSRange? {
        guard range.length > 0 else { return nil }
        var start = range.location
        var end = NSMaxRange(range)
        let ws = CharacterSet.whitespacesAndNewlines
        while start < end, let scalar = UnicodeScalar(nsText.character(at: start)), ws.contains(scalar) {
            start += 1
        }
        while end > start, let scalar = UnicodeScalar(nsText.character(at: end - 1)), ws.contains(scalar) {
            end -= 1
        }
        guard end > start else { return nil }
        return NSRange(location: start, length: end - start)
    }

    private func splitTopLevelStatementRanges(in nsText: NSString) -> [NSRange] {
        var statementRanges: [NSRange] = []
        var stmtStart = 0
        var inSingle = false
        var inDouble = false
        var inBacktick = false
        var inLineComment = false
        var inBlockComment = false
        var dollarTag: String? = nil
        var i = 0
        let len = nsText.length

        func matchDollarTag(at start: Int) -> String? {
            guard start < len, nsText.character(at: start) == 36 else { return nil }
            var j = start + 1
            while j < len {
                let c = nsText.character(at: j)
                if c == 36 {
                    return nsText.substring(with: NSRange(location: start, length: j - start + 1))
                }
                let isLetter = (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95
                let isDigit = (c >= 48 && c <= 57)
                if j == start + 1 {
                    if !isLetter { return nil }
                } else if !(isLetter || isDigit) {
                    return nil
                }
                j += 1
            }
            return nil
        }

        while i < len {
            let ch = nsText.character(at: i)
            let next: unichar = (i + 1 < len) ? nsText.character(at: i + 1) : 0
            if let tag = dollarTag {
                let tagLen = (tag as NSString).length
                if ch == 36 && i + tagLen <= len && nsText.substring(with: NSRange(location: i, length: tagLen)) == tag {
                    dollarTag = nil
                    i += tagLen
                    continue
                }
                i += 1
                continue
            }
            if inLineComment {
                if ch == 10 || ch == 13 { inLineComment = false }
                i += 1
                continue
            }
            if inBlockComment {
                if ch == 42 && next == 47 { inBlockComment = false; i += 2; continue }
                i += 1
                continue
            }
            if inSingle {
                if ch == 92 { i += 2; continue }
                if ch == 39 {
                    if next == 39 { i += 2; continue }
                    inSingle = false
                }
                i += 1
                continue
            }
            if inDouble {
                if ch == 92 { i += 2; continue }
                if ch == 34 {
                    if next == 34 { i += 2; continue }
                    inDouble = false
                }
                i += 1
                continue
            }
            if inBacktick {
                if ch == 96 {
                    if next == 96 { i += 2; continue }
                    inBacktick = false
                }
                i += 1
                continue
            }
            if ch == 45 && next == 45 { inLineComment = true; i += 2; continue }
            if ch == 35 { inLineComment = true; i += 1; continue }
            if ch == 47 && next == 42 { inBlockComment = true; i += 2; continue }
            if ch == 36, let tag = matchDollarTag(at: i) {
                dollarTag = tag
                i += (tag as NSString).length
                continue
            }
            if ch == 39 { inSingle = true; i += 1; continue }
            if ch == 34 { inDouble = true; i += 1; continue }
            if ch == 96 { inBacktick = true; i += 1; continue }
            if ch == 59 {
                statementRanges.append(NSRange(location: stmtStart, length: i - stmtStart))
                stmtStart = i + 1
            }
            i += 1
        }
        if stmtStart < len {
            statementRanges.append(NSRange(location: stmtStart, length: len - stmtStart))
        }
        return statementRanges
    }

    /// Extracts the single SQL statement enclosing the current cursor position (respecting quotes and comments).
    func currentStatementAtCursor() -> String? {
        guard let tv = textView else { return nil }
        let sql = tv.string
        let trimmedAll = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAll.isEmpty else { return nil }

        let nsText = sql as NSString
        let cursor = min(tv.selectedRange().location, nsText.length)

        if let resolver = statementAtCursorResolver {
            let resolved = resolver(sql, cursor).trimmingCharacters(in: .whitespacesAndNewlines)
            if !resolved.isEmpty {
                return resolved
            }
        }

        // Split statement UTF-16 ranges by top-level semicolons
        var statementRanges: [NSRange] = []
        var stmtStart = 0
        var inSingle = false
        var inDouble = false
        var inBacktick = false
        var inLineComment = false
        var inBlockComment = false
        var dollarTag: String? = nil
        var i = 0
        let len = nsText.length

        func matchDollarTag(at start: Int) -> String? {
            guard start < len, nsText.character(at: start) == 36 else { return nil } // '$'
            var j = start + 1
            while j < len {
                let c = nsText.character(at: j)
                if c == 36 { // closing '$'
                    return nsText.substring(with: NSRange(location: start, length: j - start + 1))
                }
                let isLetter = (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95
                let isDigit = (c >= 48 && c <= 57)
                if j == start + 1 {
                    if !isLetter { return nil }
                } else {
                    if !(isLetter || isDigit) { return nil }
                }
                j += 1
            }
            return nil
        }

        while i < len {
            let ch = nsText.character(at: i)
            let next: unichar = (i + 1 < len) ? nsText.character(at: i + 1) : 0

            if let tag = dollarTag {
                let tagLen = (tag as NSString).length
                if ch == 36 && i + tagLen <= len && nsText.substring(with: NSRange(location: i, length: tagLen)) == tag {
                    dollarTag = nil
                    i += tagLen
                    continue
                }
                i += 1
                continue
            }
            if inLineComment {
                if ch == 10 { inLineComment = false }
                i += 1
                continue
            }
            if inBlockComment {
                if ch == 42 && next == 47 { // */
                    inBlockComment = false
                    i += 2
                    continue
                }
                i += 1
                continue
            }
            if inSingle {
                if ch == 92 { i += 2; continue } // \
                if ch == 39 {
                    if next == 39 { i += 2; continue }
                    inSingle = false
                }
                i += 1
                continue
            }
            if inDouble {
                if ch == 92 { i += 2; continue }
                if ch == 34 {
                    if next == 34 { i += 2; continue }
                    inDouble = false
                }
                i += 1
                continue
            }
            if inBacktick {
                if ch == 96 {
                    if next == 96 { i += 2; continue }
                    inBacktick = false
                }
                i += 1
                continue
            }

            if ch == 45 && next == 45 { // --
                inLineComment = true
                i += 2
                continue
            }
            if ch == 47 && next == 42 { // /*
                inBlockComment = true
                i += 2
                continue
            }
            if ch == 36, let tag = matchDollarTag(at: i) {
                dollarTag = tag
                i += (tag as NSString).length
                continue
            }
            if ch == 39 { inSingle = true; i += 1; continue }
            if ch == 34 { inDouble = true; i += 1; continue }
            if ch == 96 { inBacktick = true; i += 1; continue }

            if ch == 59 { // ;
                statementRanges.append(NSRange(location: stmtStart, length: i - stmtStart))
                stmtStart = i + 1
            }
            i += 1
        }
        if stmtStart < len {
            statementRanges.append(NSRange(location: stmtStart, length: len - stmtStart))
        }

        // Find the statement containing cursor (including trailing semicolon)
        for range in statementRanges {
            let endWithSemicolon = min(len, NSMaxRange(range) + 1)
            if cursor >= range.location && cursor <= endWithSemicolon {
                let candidate = nsText.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty {
                    return candidate
                }
            }
        }

        // Fallback: last non-empty statement before cursor, or first non-empty statement
        for range in statementRanges.reversed() where range.location <= cursor {
            let candidate = nsText.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty { return candidate }
        }
        for range in statementRanges {
            let candidate = nsText.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty { return candidate }
        }
        return trimmedAll
    }

    func formatSelectionOrAll(isPostgreSQL overridePG: Bool? = nil) {
        guard let tv = textView else { return }
        let usePG = overridePG ?? isPostgreSQL
        let nsText = tv.string as NSString
        let sel = tv.selectedRange()
        if sel.length > 0 && NSMaxRange(sel) <= nsText.length {
            let raw = nsText.substring(with: sel)
            let formatted = SQLFormatter.format(raw, isPostgreSQL: usePG)
            if tv.shouldChangeText(in: sel, replacementString: formatted) {
                tv.replaceCharacters(in: sel, with: formatted)
                tv.didChangeText()
                tv.setSelectedRange(NSRange(location: sel.location, length: (formatted as NSString).length))
            }
        } else {
            let full = NSRange(location: 0, length: nsText.length)
            guard full.length > 0 else { return }
            let formatted = SQLFormatter.format(tv.string, isPostgreSQL: usePG)
            if tv.shouldChangeText(in: full, replacementString: formatted) {
                tv.replaceCharacters(in: full, with: formatted)
                tv.didChangeText()
            }
        }
    }

    func toggleLineComment() {
        guard let tv = textView else { return }
        let nsText = tv.string as NSString
        let sel = tv.selectedRange()
        let lineRange = nsText.lineRange(for: sel)
        let block = nsText.substring(with: lineRange)
        let hasTrailingNewline = block.hasSuffix("\n")
        var lines = block.components(separatedBy: "\n")
        if hasTrailingNewline { lines.removeLast() }

        let nonEmpty = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let allCommented = !nonEmpty.isEmpty && nonEmpty.allSatisfy {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("--")
        }

        let transformed = lines.map { line -> String in
            if allCommented {
                if let firstNonSpace = line.firstIndex(where: { !$0.isWhitespace }) {
                    let rest = line[firstNonSpace...]
                    if rest.hasPrefix("-- ") {
                        var copy = line
                        copy.removeSubrange(firstNonSpace..<line.index(firstNonSpace, offsetBy: 3))
                        return copy
                    } else if rest.hasPrefix("--") {
                        var copy = line
                        copy.removeSubrange(firstNonSpace..<line.index(firstNonSpace, offsetBy: 2))
                        return copy
                    }
                }
                return line
            } else {
                if line.trimmingCharacters(in: .whitespaces).isEmpty {
                    return line
                }
                return "-- \(line)"
            }
        }

        let result = transformed.joined(separator: "\n") + (hasTrailingNewline ? "\n" : "")
        if tv.shouldChangeText(in: lineRange, replacementString: result) {
            tv.replaceCharacters(in: lineRange, with: result)
            tv.didChangeText()
            tv.setSelectedRange(NSRange(location: lineRange.location, length: (result as NSString).length))
        }
    }

    /// Block indent (`Tab`) / outdent (`Shift+Tab`) using 2 spaces.
    @discardableResult
    func indentSelection(outdent: Bool) -> Bool {
        guard let tv = textView else { return false }
        let nsText = tv.string as NSString
        let sel = tv.selectedRange()

        // Single-line cursor without selection: Tab inserts 2 spaces (unless outdenting)
        if !outdent && sel.length == 0 {
            if tv.shouldChangeText(in: sel, replacementString: "  ") {
                tv.replaceCharacters(in: sel, with: "  ")
                tv.didChangeText()
                tv.setSelectedRange(NSRange(location: sel.location + 2, length: 0))
            }
            return true
        }

        let lineRange = nsText.lineRange(for: sel)
        let block = nsText.substring(with: lineRange)
        let hasTrailingNewline = block.hasSuffix("\n")
        var lines = block.components(separatedBy: "\n")
        if hasTrailingNewline { lines.removeLast() }

        let transformed = lines.map { line -> String in
            if outdent {
                if line.hasPrefix("  ") {
                    return String(line.dropFirst(2))
                } else if line.hasPrefix("\t") || line.hasPrefix(" ") {
                    return String(line.dropFirst(1))
                }
                return line
            } else {
                return line.isEmpty ? line : "  " + line
            }
        }

        let result = transformed.joined(separator: "\n") + (hasTrailingNewline ? "\n" : "")
        if tv.shouldChangeText(in: lineRange, replacementString: result) {
            tv.replaceCharacters(in: lineRange, with: result)
            tv.didChangeText()
            if sel.length > 0 {
                tv.setSelectedRange(NSRange(location: lineRange.location, length: (result as NSString).length))
            } else {
                let delta = (result as NSString).length - lineRange.length
                let newLoc = max(lineRange.location, sel.location + delta)
                tv.setSelectedRange(NSRange(location: min(newLoc, (tv.string as NSString).length), length: 0))
            }
        }
        return true
    }

    /// Inserts a SQL snippet with `$0` cursor anchor and `${1:placeholder}` tabstop support.
    func insertSnippet(_ snippetBody: String, inRange overrideRange: NSRange? = nil) {
        guard let tv = textView else { return }
        let range = overrideRange ?? tv.selectedRange()
        let parsed = Self.parseSnippetTabstops(snippetBody)
        pendingTabstops = []
        if tv.shouldChangeText(in: range, replacementString: parsed.text) {
            tv.replaceCharacters(in: range, with: parsed.text)
            tv.didChangeText()

            let shiftedStops = parsed.stops.map {
                NSRange(location: range.location + $0.location, length: $0.length)
            }
            if let first = shiftedStops.first {
                pendingTabstops = Array(shiftedStops.dropFirst())
                tv.setSelectedRange(first)
                tv.scrollRangeToVisible(first)
            } else {
                pendingTabstops = []
                let newCursor = range.location + (parsed.text as NSString).length
                tv.setSelectedRange(NSRange(location: newCursor, length: 0))
            }
            tv.window?.makeFirstResponder(tv)
        }
    }

    /// Dynamically shifts pending snippet tabstops whenever the text storage edits characters,
    /// so out-of-order tabstops (e.g. `${2}` before `${1}`, `${3}` after `${1}`) always land on exact ranges.
    func adjustTabstops(editedRange: NSRange, changeInLength delta: Int) {
        guard !pendingTabstops.isEmpty else { return }
        let oldStart = editedRange.location
        let oldEnd = editedRange.location + editedRange.length - delta
        let newEnd = editedRange.location + editedRange.length
        func mapOffset(_ pos: Int) -> Int {
            if pos <= oldStart { return pos }
            if pos >= oldEnd { return max(0, pos + delta) }
            return newEnd
        }
        pendingTabstops = pendingTabstops.map { stop in
            let s = mapOffset(stop.location)
            let e = mapOffset(NSMaxRange(stop))
            return NSRange(location: s, length: max(0, e - s))
        }
    }

    /// Jumps to the next active snippet tabstop when pressing Tab.
    func advanceTabstopIfAvailable() -> Bool {
        guard let tv = textView, !pendingTabstops.isEmpty else { return false }
        let nsLen = (tv.string as NSString).length
        while !pendingTabstops.isEmpty {
            let next = pendingTabstops.removeFirst()
            if NSMaxRange(next) <= nsLen {
                tv.setSelectedRange(next)
                tv.scrollRangeToVisible(next)
                return true
            }
        }
        return false
    }

    func clearTabstops() {
        pendingTabstops.removeAll()
    }

    private static func parseSnippetTabstops(_ raw: String) -> (text: String, stops: [NSRange]) {
        // Matches ${1:placeholder}, ${1}, $1, $0
        guard let regex = try? NSRegularExpression(pattern: #"\$\{(\d+)(?::([^}]*))?\}|\$(\d+)"#) else {
            return (raw, [])
        }
        let ns = raw as NSString
        let matches = regex.matches(in: raw, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return (raw, []) }

        var output = ""
        var rawStops: [(order: Int, range: NSRange)] = []
        var cursor = 0

        for m in matches {
            if m.range.location > cursor {
                output += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            }
            let outOffset = (output as NSString).length
            let orderStr: String
            let placeholder: String
            if m.range(at: 1).location != NSNotFound {
                orderStr = ns.substring(with: m.range(at: 1))
                placeholder = m.range(at: 2).location != NSNotFound ? ns.substring(with: m.range(at: 2)) : ""
            } else {
                orderStr = ns.substring(with: m.range(at: 3))
                placeholder = ""
            }
            let order = Int(orderStr) ?? 0
            output += placeholder
            let stopRange = NSRange(location: outOffset, length: (placeholder as NSString).length)
            rawStops.append((order: order == 0 ? Int.max : order, range: stopRange))
            cursor = NSMaxRange(m.range)
        }
        if cursor < ns.length {
            output += ns.substring(from: cursor)
        }

        let sortedStops = rawStops.sorted { $0.order < $1.order }.map(\.range)
        return (output, sortedStops)
    }

    func transformCase(uppercase: Bool) {
        guard let tv = textView else { return }
        let nsText = tv.string as NSString
        let sel = tv.selectedRange()
        let targetRange = sel.length > 0 ? sel : NSRange(location: 0, length: nsText.length)
        guard targetRange.length > 0, NSMaxRange(targetRange) <= nsText.length else { return }
        let raw = nsText.substring(with: targetRange)
        let converted = uppercase ? raw.uppercased() : raw.lowercased()
        if tv.shouldChangeText(in: targetRange, replacementString: converted) {
            tv.replaceCharacters(in: targetRange, with: converted)
            tv.didChangeText()
            if sel.length > 0 {
                tv.setSelectedRange(NSRange(location: targetRange.location, length: (converted as NSString).length))
            }
        }
    }
}

// MARK: - Inline Find & Replace Bar (DBX Style)

struct SQLFindReplaceBar: View {
    @Bindable var controller: SQLEditorController
    @FocusState private var isFindFieldFocused: Bool

    private var matchSummaryText: String {
        if controller.findQuery.isEmpty {
            return ""
        }
        if controller.regexError {
            return "正则无效"
        }
        if controller.matchRanges.isEmpty {
            return "无结果"
        }
        return "\(controller.currentMatchIndex + 1) / \(controller.matchRanges.count)"
    }

    var body: some View {
        VStack(spacing: 6) {
            // Find row
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        controller.isReplaceVisible.toggle()
                    }
                } label: {
                    Image(systemName: controller.isReplaceVisible ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(controller.isReplaceVisible ? "收起替换" : "展开替换 (⌥⌘F)")

                // Search input box with inline Aa / W / .* toggles
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                    TextField("查找", text: $controller.findQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .focused($isFindFieldFocused)
                        .onSubmit {
                            controller.findNext()
                        }
                        .onChange(of: controller.findQuery) { _, _ in
                            controller.recomputeMatches(selectNearest: true)
                        }

                    findOptionButton(label: "Aa", isOn: $controller.matchCase, help: "区分大小写")
                    findOptionButton(label: "W", isOn: $controller.wholeWord, help: "全词匹配")
                    findOptionButton(label: ".*", isOn: $controller.useRegex, help: "正则表达式")
                }
                .padding(.horizontal, 8)
                .frame(minWidth: 220, maxWidth: 340, minHeight: 24, maxHeight: 24)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(controller.regexError ? Color.red.opacity(0.6) : Color.secondary.opacity(0.25), lineWidth: 1)
                )

                Text(matchSummaryText)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(
                        (controller.regexError || (!controller.findQuery.isEmpty && controller.matchRanges.isEmpty))
                            ? Color.red
                            : Color.secondary
                    )
                    .frame(minWidth: 48, alignment: .leading)

                Button {
                    controller.findPrevious()
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.borderless)
                .disabled(controller.matchRanges.isEmpty)
                .help("上一个匹配 (⇧⌘G)")

                Button {
                    controller.findNext()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.borderless)
                .disabled(controller.matchRanges.isEmpty)
                .help("下一个匹配 (⌘G)")

                Spacer(minLength: 4)

                Button {
                    controller.closeFind()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.borderless)
                .keyboardShortcut(.escape, modifiers: [])
                .help("关闭查找 (Esc)")
            }

            // Replace row (collapsible)
            if controller.isReplaceVisible {
                HStack(spacing: 6) {
                    Spacer()
                        .frame(width: 18)

                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)

                        TextField("替换为", text: $controller.replaceText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                            .onSubmit {
                                controller.replaceCurrent()
                            }
                    }
                    .padding(.horizontal, 8)
                    .frame(minWidth: 220, maxWidth: 340, minHeight: 24, maxHeight: 24)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                    )

                    Button("替换") {
                        controller.replaceCurrent()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .font(.system(size: 11.5))
                    .disabled(controller.matchRanges.isEmpty)

                    Button("全部替换") {
                        controller.replaceAll()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .font(.system(size: 11.5))
                    .disabled(controller.matchRanges.isEmpty)

                    Spacer()
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))
        .onChange(of: controller.findFocusToken) { _, _ in
            isFindFieldFocused = true
        }
        .onAppear {
            isFindFieldFocused = true
        }
    }

    private func findOptionButton(label: String, isOn: Binding<Bool>, help: String) -> some View {
        Button {
            isOn.wrappedValue.toggle()
            controller.recomputeMatches(selectNearest: true)
        } label: {
            Text(label)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(isOn.wrappedValue ? Color.white : Color.secondary)
                .padding(.horizontal, 4)
                .frame(height: 17)
                .background(
                    isOn.wrappedValue ? Color.accentColor : Color.clear,
                    in: RoundedRectangle(cornerRadius: 4)
                )
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

// MARK: - Inline Go to Line Bar (⌘L)

struct SQLGoToLineBar: View {
    @Bindable var controller: SQLEditorController
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.right.to.line")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text("跳转到行:列")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
            TextField("行号 或 行:列（如 42 或 42:10）", text: $controller.goToLineInput)
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
                .frame(width: 190)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.secondary.opacity(0.25), lineWidth: 1))
                .focused($isFocused)
                .onSubmit {
                    submitGoToLine()
                }
            Button("跳转") {
                submitGoToLine()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

            Spacer()

            Button {
                controller.closeGoToLine()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.escape, modifiers: [])
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.75))
        .onChange(of: controller.goToLineFocusToken) { _, _ in
            isFocused = true
        }
        .onAppear {
            isFocused = true
        }
    }

    private func submitGoToLine() {
        let parts = controller.goToLineInput
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":")
        guard let lineStr = parts.first, let line = Int(lineStr), line >= 1 else {
            controller.closeGoToLine()
            return
        }
        let col = parts.count > 1 ? (Int(parts[1]) ?? 1) : 1
        controller.isGoToLineVisible = false
        controller.jumpToLine(line, column: max(1, col), highlightError: false)
    }
}
