import AppKit
import Observation
import SwiftUI

/// Bridges `SQLTextEditor`'s `NSTextView` with SwiftUI toolbar controls, inline Find/Replace,
/// selection-aware SQL execution, statement-at-cursor extraction, and SQL editing actions.
@Observable
@MainActor
final class SQLEditorController {
    weak var textView: NSTextView?

    // Selection state mirrored to SwiftUI toolbar
    var selectedText: String = ""
    var hasSelection: Bool {
        !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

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

    func updateSelection(from textView: NSTextView) {
        let range = textView.selectedRange()
        let nsText = textView.string as NSString
        if range.length > 0 && NSMaxRange(range) <= nsText.length {
            let sel = nsText.substring(with: range)
            if selectedText != sel {
                selectedText = sel
            }
        } else if !selectedText.isEmpty {
            selectedText = ""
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
        guard let tv = textView, let layoutManager = tv.layoutManager else { return }
        let fullRange = NSRange(location: 0, length: (tv.string as NSString).length)
        if fullRange.length > 0 {
            layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: fullRange)
        }
        matchRanges = []
        currentMatchIndex = -1
        regexError = false
    }

    func recomputeMatches(selectNearest: Bool) {
        guard isFindBarVisible, let tv = textView else {
            return
        }
        let text = tv.string
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)

        if let layoutManager = tv.layoutManager, fullRange.length > 0 {
            layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: fullRange)
        }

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
        guard let tv = textView, let layoutManager = tv.layoutManager else { return }
        let nsLen = (tv.string as NSString).length
        let fullRange = NSRange(location: 0, length: nsLen)
        if fullRange.length > 0 {
            layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: fullRange)
        }
        for (idx, range) in matchRanges.enumerated() where NSMaxRange(range) <= nsLen {
            let color = (idx == currentMatchIndex) ? Self.activeMatchHighlightColor : Self.allMatchHighlightColor
            layoutManager.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: range)
        }
        if scrollToActive, currentMatchIndex >= 0, currentMatchIndex < matchRanges.count {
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

    /// Extracts the single SQL statement enclosing the current cursor position (respecting quotes and comments).
    func currentStatementAtCursor() -> String? {
        guard let tv = textView else { return nil }
        let sql = tv.string
        let trimmedAll = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAll.isEmpty else { return nil }

        let nsText = sql as NSString
        let cursor = min(tv.selectedRange().location, nsText.length)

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

    func formatSelectionOrAll(isPostgreSQL: Bool = false) {
        guard let tv = textView else { return }
        let nsText = tv.string as NSString
        let sel = tv.selectedRange()
        if sel.length > 0 && NSMaxRange(sel) <= nsText.length {
            let raw = nsText.substring(with: sel)
            let formatted = SQLFormatter.format(raw, isPostgreSQL: isPostgreSQL)
            if tv.shouldChangeText(in: sel, replacementString: formatted) {
                tv.replaceCharacters(in: sel, with: formatted)
                tv.didChangeText()
                tv.setSelectedRange(NSRange(location: sel.location, length: (formatted as NSString).length))
            }
        } else {
            let full = NSRange(location: 0, length: nsText.length)
            guard full.length > 0 else { return }
            let formatted = SQLFormatter.format(tv.string, isPostgreSQL: isPostgreSQL)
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

    func insertSnippet(_ snippetBody: String) {
        guard let tv = textView else { return }
        let range = tv.selectedRange()
        if tv.shouldChangeText(in: range, replacementString: snippetBody) {
            tv.replaceCharacters(in: range, with: snippetBody)
            tv.didChangeText()
            let newCursor = range.location + (snippetBody as NSString).length
            tv.setSelectedRange(NSRange(location: newCursor, length: 0))
            tv.window?.makeFirstResponder(tv)
        }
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
