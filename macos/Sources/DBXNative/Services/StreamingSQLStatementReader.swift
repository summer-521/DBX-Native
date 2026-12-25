import Foundation

/// Streams SQL statements incrementally from a `.sql` file on disk in fixed-size chunks,
/// avoiding loading huge SQL dumps into memory at once.
/// Supports single/double/backtick quotes, PostgreSQL `$tag$...$tag$` dollar quotes,
/// `--` / `#` line comments, `/* ... */` block comments, and MySQL `DELIMITER` directives.
final class StreamingSQLStatementReader {
    let totalBytes: Int64
    private(set) var bytesRead: Int64 = 0

    private let fileHandle: FileHandle
    private let isPostgreSQL: Bool
    private let chunkSize: Int

    private var leftoverBytes = Data()
    private var reachedEOF = false
    private var strippedBOM = false

    private var delimiter: String = ";"
    private var current = ""
    private var lineBuffer = ""
    private var atLineStart = true

    private var inSingleQuote = false
    private var singleQuoteAllowsBackslash = false
    private var inDoubleQuote = false
    private var inBacktick = false
    private var inLineComment = false
    private var blockCommentDepth = 0
    private var dollarQuoteTag: String? = nil
    private var escapeNext = false
    private var hasNonCommentContent = false

    private var pendingStatements: [String] = []
    private var pendingIndex = 0

    init(url: URL, isPostgreSQL: Bool, chunkSize: Int = 65_536) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        self.totalBytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        self.fileHandle = try FileHandle(forReadingFrom: url)
        self.isPostgreSQL = isPostgreSQL
        self.chunkSize = max(4096, chunkSize)
    }

    deinit {
        try? fileHandle.close()
    }

    func close() {
        try? fileHandle.close()
    }

    /// Reads the next executable SQL statement, or returns `nil` at EOF.
    func nextStatement() throws -> String? {
        while true {
            if pendingIndex < pendingStatements.count {
                let stmt = pendingStatements[pendingIndex]
                pendingIndex += 1
                if pendingIndex >= pendingStatements.count {
                    pendingStatements.removeAll(keepingCapacity: true)
                    pendingIndex = 0
                }
                return stmt
            }

            if reachedEOF {
                return nil
            }

            let rawChunk = try fileHandle.read(upToCount: chunkSize) ?? Data()
            if rawChunk.isEmpty {
                reachedEOF = true
                if !leftoverBytes.isEmpty {
                    let tail = String(decoding: leftoverBytes, as: UTF8.self)
                    leftoverBytes.removeAll()
                    feedText(tail)
                }
                flushRemaining()
                continue
            }

            bytesRead += Int64(rawChunk.count)
            var combined = leftoverBytes
            combined.append(rawChunk)

            if !strippedBOM {
                strippedBOM = true
                if combined.count >= 3 && combined[0] == 0xEF && combined[1] == 0xBB && combined[2] == 0xBF {
                    combined.removeFirst(3)
                }
            }

            let validEnd = Self.validUTF8PrefixLength(in: combined)
            if validEnd < combined.count {
                leftoverBytes = Data(combined[validEnd...])
                let text = String(decoding: combined[..<validEnd], as: UTF8.self)
                feedText(text)
            } else {
                leftoverBytes.removeAll(keepingCapacity: true)
                let text = String(decoding: combined, as: UTF8.self)
                feedText(text)
            }
        }
    }

    private func flushRemaining() {
        if !lineBuffer.isEmpty {
            processLine(lineBuffer)
            lineBuffer.removeAll()
        }
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        current.removeAll()
        if !trimmed.isEmpty && !isOnlyComments(trimmed) {
            pendingStatements.append(trimmed)
        }
    }

    private func feedText(_ text: String) {
        // Process line-by-line so `DELIMITER <tok>` directives are handled cleanly at line start.
        for ch in text {
            lineBuffer.append(ch)
            if ch == "\n" {
                let line = lineBuffer
                lineBuffer.removeAll(keepingCapacity: true)
                processLine(line)
            }
        }
    }

    private func processLine(_ line: String) {
        if !isPostgreSQL
            && !inSingleQuote && !inDoubleQuote && !inBacktick
            && blockCommentDepth == 0 && dollarQuoteTag == nil
            && !hasNonCommentContent
        {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count > 10 && trimmed.prefix(10).uppercased() == "DELIMITER " {
                let nextDelim = trimmed.dropFirst(10).trimmingCharacters(in: .whitespacesAndNewlines)
                if !nextDelim.isEmpty {
                    delimiter = nextDelim
                    current.removeAll(keepingCapacity: true)
                    return
                }
            }
        }

        let chars = Array(line)
        let n = chars.count
        var i = 0
        let delimChars = Array(delimiter)
        let delimLen = delimChars.count

        while i < n {
            let ch = chars[i]

            if inLineComment {
                current.append(ch)
                if ch == "\n" {
                    inLineComment = false
                }
                i += 1
                continue
            }

            if blockCommentDepth > 0 {
                current.append(ch)
                if isPostgreSQL && ch == "/" && i + 1 < n && chars[i + 1] == "*" {
                    current.append("*")
                    blockCommentDepth += 1
                    i += 2
                } else if ch == "*" && i + 1 < n && chars[i + 1] == "/" {
                    current.append("/")
                    blockCommentDepth -= 1
                    i += 2
                } else {
                    i += 1
                }
                continue
            }

            if let tag = dollarQuoteTag {
                if matchesSequence(chars, at: i, pattern: tag) {
                    current.append(contentsOf: tag)
                    dollarQuoteTag = nil
                    i += tag.count
                } else {
                    current.append(ch)
                    i += 1
                }
                continue
            }

            if inSingleQuote {
                current.append(ch)
                if escapeNext {
                    escapeNext = false
                    i += 1
                } else if singleQuoteAllowsBackslash && ch == "\\" {
                    escapeNext = true
                    i += 1
                } else if ch == "'" {
                    if i + 1 < n && chars[i + 1] == "'" {
                        current.append("'")
                        i += 2
                    } else {
                        inSingleQuote = false
                        singleQuoteAllowsBackslash = false
                        i += 1
                    }
                } else {
                    i += 1
                }
                continue
            }

            if inDoubleQuote {
                current.append(ch)
                if escapeNext {
                    escapeNext = false
                    i += 1
                } else if !isPostgreSQL && ch == "\\" {
                    escapeNext = true
                    i += 1
                } else if ch == "\"" {
                    if i + 1 < n && chars[i + 1] == "\"" {
                        current.append("\"")
                        i += 2
                    } else {
                        inDoubleQuote = false
                        i += 1
                    }
                } else {
                    i += 1
                }
                continue
            }

            if inBacktick {
                current.append(ch)
                if ch == "`" {
                    if i + 1 < n && chars[i + 1] == "`" {
                        current.append("`")
                        i += 2
                    } else {
                        inBacktick = false
                        i += 1
                    }
                } else {
                    i += 1
                }
                continue
            }

            // Outside quotes & comments: check comments first
            if ch == "-" && i + 1 < n && chars[i + 1] == "-" {
                current.append("-")
                current.append("-")
                inLineComment = true
                i += 2
                continue
            }
            if !isPostgreSQL && ch == "#" {
                current.append(ch)
                inLineComment = true
                i += 1
                continue
            }
            if ch == "/" && i + 1 < n && chars[i + 1] == "*" {
                current.append("/")
                current.append("*")
                if !isPostgreSQL && i + 2 < n && chars[i + 2] == "!" {
                    hasNonCommentContent = true
                }
                blockCommentDepth = 1
                i += 2
                continue
            }

            // Check quotes
            if ch == "'" {
                current.append(ch)
                inSingleQuote = true
                hasNonCommentContent = true
                if isPostgreSQL {
                    let prevIsE = i > 0 && (chars[i - 1] == "E" || chars[i - 1] == "e")
                    let beforePrevIsIdent = i > 1 && (chars[i - 2].isLetter || chars[i - 2].isNumber || chars[i - 2] == "_")
                    singleQuoteAllowsBackslash = prevIsE && !beforePrevIsIdent
                } else {
                    singleQuoteAllowsBackslash = true
                }
                i += 1
                continue
            }
            if ch == "\"" {
                current.append(ch)
                inDoubleQuote = true
                hasNonCommentContent = true
                i += 1
                continue
            }
            if !isPostgreSQL && ch == "`" {
                current.append(ch)
                inBacktick = true
                hasNonCommentContent = true
                i += 1
                continue
            }
            if isPostgreSQL && ch == "$" {
                if let tag = Self.matchDollarTag(chars: chars, start: i) {
                    current.append(contentsOf: tag)
                    dollarQuoteTag = tag
                    hasNonCommentContent = true
                    i += tag.count
                    continue
                }
            }

            // Check active delimiter
            if delimLen > 0 && matchesSequence(chars, at: i, pattern: delimChars) {
                let stmt = current.trimmingCharacters(in: .whitespacesAndNewlines)
                current.removeAll(keepingCapacity: true)
                hasNonCommentContent = false
                if !stmt.isEmpty && !isOnlyComments(stmt) {
                    pendingStatements.append(stmt)
                }
                i += delimLen
                continue
            }

            if !ch.isWhitespace {
                hasNonCommentContent = true
            }
            current.append(ch)
            i += 1
        }
        atLineStart = true
    }

    private func matchesSequence<S: Collection>(
        _ chars: [Character],
        at start: Int,
        pattern: S
    ) -> Bool where S.Element == Character {
        let len = pattern.count
        guard start + len <= chars.count else { return false }
        var idx = start
        for expected in pattern {
            if chars[idx] != expected {
                return false
            }
            idx += 1
        }
        return true
    }

    private func isOnlyComments(_ sql: String) -> Bool {
        var s = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        while !s.isEmpty {
            if s.hasPrefix("--") || (!isPostgreSQL && s.hasPrefix("#")) {
                if let nl = s.firstIndex(of: "\n") {
                    s = String(s[s.index(after: nl)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    return true
                }
            } else if s.hasPrefix("/*") {
                // MySQL 条件注释 /*!50003 ... */ 是可执行语句，不应按纯注释丢弃
                if !isPostgreSQL && s.hasPrefix("/*!") {
                    return false
                }
                if let end = s.range(of: "*/") {
                    s = String(s[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    return true
                }
            } else {
                return false
            }
        }
        return true
    }

    private static func matchDollarTag(chars: [Character], start: Int) -> String? {
        guard start < chars.count, chars[start] == "$" else { return nil }
        var j = start + 1
        while j < chars.count {
            let c = chars[j]
            if c == "$" {
                return String(chars[start...j])
            }
            if j == start + 1 {
                if !(c.isLetter || c == "_") {
                    return nil
                }
            } else if !(c.isLetter || c.isNumber || c == "_") {
                return nil
            }
            j += 1
        }
        return nil
    }

    /// Returns the largest prefix length of `data` that ends on a complete UTF-8 codepoint boundary.
    private static func validUTF8PrefixLength(in data: Data) -> Int {
        let count = data.count
        guard count > 0 else { return 0 }
        // Inspect up to the last 4 bytes to find any truncated multi-byte sequence.
        let checkStart = max(0, count - 4)
        var i = count - 1
        while i >= checkStart {
            let b = data[i]
            if b & 0x80 == 0 {
                // ASCII byte: complete
                return count
            }
            if b & 0xC0 != 0x80 {
                // Lead byte of multi-byte UTF-8 character
                let expectedLen: Int
                if b & 0xE0 == 0xC0 {
                    expectedLen = 2
                } else if b & 0xF0 == 0xE0 {
                    expectedLen = 3
                } else if b & 0xF8 == 0xF0 {
                    expectedLen = 4
                } else {
                    return count
                }
                let available = count - i
                return available < expectedLen ? i : count
            }
            i -= 1
        }
        return count
    }
}
