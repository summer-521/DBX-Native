import Foundation

struct XLSXSheetData: Sendable {
    let name: String
    let rows: [[String?]]
}

enum XLSXError: LocalizedError {
    case processFailed(String)
    case invalidWorkbook(String)

    var errorDescription: String? {
        switch self {
        case .processFailed(let msg): msg
        case .invalidWorkbook(let msg): msg
        }
    }
}

/// Pure Foundation + macOS system zip/unzip OOXML `.xlsx` reader and writer (no external dependencies).
enum XLSXCodec {
    static func readWorkbook(from url: URL) throws -> [XLSXSheetData] {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("dbx-xlsx-read-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        try runProcess(
            executable: "/usr/bin/unzip",
            arguments: ["-q", "-o", url.path, "-d", tempDir.path],
            currentDirectory: nil
        )

        let xlDir = tempDir.appendingPathComponent("xl", isDirectory: true)
        let sharedStringsURL = xlDir.appendingPathComponent("sharedStrings.xml")
        let sharedStrings: [String]
        if fm.fileExists(atPath: sharedStringsURL.path),
           let data = try? Data(contentsOf: sharedStringsURL) {
            sharedStrings = SharedStringsParser.parse(data: data)
        } else {
            sharedStrings = []
        }

        let stylesURL = xlDir.appendingPathComponent("styles.xml")
        let cellDateStyles: [XLSXDateStyle]
        if fm.fileExists(atPath: stylesURL.path),
           let data = try? Data(contentsOf: stylesURL) {
            cellDateStyles = StylesParser.parse(data: data)
        } else {
            cellDateStyles = []
        }

        let relsURL = xlDir.appendingPathComponent("_rels/workbook.xml.rels")
        let relMap: [String: String]
        if fm.fileExists(atPath: relsURL.path),
           let data = try? Data(contentsOf: relsURL) {
            relMap = WorkbookRelsParser.parse(data: data)
        } else {
            relMap = [:]
        }

        let workbookURL = xlDir.appendingPathComponent("workbook.xml")
        var sheetDescriptors: [(name: String, relativePath: String)] = []
        var use1904DateSystem = false
        if fm.fileExists(atPath: workbookURL.path),
           let data = try? Data(contentsOf: workbookURL) {
            let parsedWB = WorkbookParser.parse(data: data)
            use1904DateSystem = parsedWB.use1904DateSystem
            for sheet in parsedWB.sheets {
                if let target = relMap[sheet.rId] {
                    let cleanTarget = target
                        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    let relPath = cleanTarget.hasPrefix("xl/") ? String(cleanTarget.dropFirst(3)) : cleanTarget
                    sheetDescriptors.append((sheet.name, relPath))
                }
            }
        }

        if sheetDescriptors.isEmpty {
            let fallback = "worksheets/sheet1.xml"
            if fm.fileExists(atPath: xlDir.appendingPathComponent(fallback).path) {
                sheetDescriptors = [("Sheet1", fallback)]
            } else {
                throw XLSXError.invalidWorkbook("无法识别 Excel 工作簿结构（未找到工作表 XML）。")
            }
        }

        var result: [XLSXSheetData] = []
        let basePath = tempDir.standardizedFileURL.path
        for desc in sheetDescriptors {
            let sheetURL = xlDir.appendingPathComponent(desc.relativePath)
            let resolvedPath = sheetURL.standardizedFileURL.path
            guard resolvedPath.hasPrefix(basePath + "/") else {
                throw XLSXError.invalidWorkbook("检测到非法工作表路径（路径穿越）：\(desc.relativePath)")
            }
            guard fm.fileExists(atPath: sheetURL.path),
                  let data = try? Data(contentsOf: sheetURL)
            else { continue }
            let rows = WorksheetParser.parse(
                data: data,
                sharedStrings: sharedStrings,
                cellDateStyles: cellDateStyles,
                use1904DateSystem: use1904DateSystem
            )
            result.append(XLSXSheetData(name: desc.name, rows: rows))
        }

        if result.isEmpty {
            throw XLSXError.invalidWorkbook("Excel 文件中没有可读取的工作表。")
        }
        return result
    }

    static func writeWorkbook(
        columns: [String],
        rows: [[String?]],
        sheetName: String = "Sheet1",
        to url: URL
    ) throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("dbx-xlsx-write-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let relsDir = tempDir.appendingPathComponent("_rels", isDirectory: true)
        let xlDir = tempDir.appendingPathComponent("xl", isDirectory: true)
        let xlRelsDir = xlDir.appendingPathComponent("_rels", isDirectory: true)
        let worksheetsDir = xlDir.appendingPathComponent("worksheets", isDirectory: true)
        try fm.createDirectory(at: relsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: xlRelsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: worksheetsDir, withIntermediateDirectories: true)

        let safeSheetName = xmlEscape(sanitizeSheetName(sheetName))

        let contentTypesXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
          <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
        </Types>
        """

        let rootRelsXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
        </Relationships>
        """

        let workbookXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
          <sheets>
            <sheet name="\(safeSheetName)" sheetId="1" r:id="rId1"/>
          </sheets>
        </workbook>
        """

        let workbookRelsXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
        </Relationships>
        """

        try contentTypesXML.write(to: tempDir.appendingPathComponent("[Content_Types].xml"), atomically: true, encoding: .utf8)
        try rootRelsXML.write(to: relsDir.appendingPathComponent(".rels"), atomically: true, encoding: .utf8)
        try workbookXML.write(to: xlDir.appendingPathComponent("workbook.xml"), atomically: true, encoding: .utf8)
        try workbookRelsXML.write(to: xlRelsDir.appendingPathComponent("workbook.xml.rels"), atomically: true, encoding: .utf8)

        let sheetFileURL = worksheetsDir.appendingPathComponent("sheet1.xml")
        fm.createFile(atPath: sheetFileURL.path, contents: nil)
        let sheetHandle = try FileHandle(forWritingTo: sheetFileURL)
        defer { try? sheetHandle.close() }

        let colLetters = (0..<columns.count).map { columnLetters(for: $0) }
        var chunk = String()
        chunk.reserveCapacity(65_536)

        func flushChunk() throws {
            guard !chunk.isEmpty else { return }
            if let data = chunk.data(using: .utf8) {
                try sheetHandle.write(contentsOf: data)
            }
            chunk.removeAll(keepingCapacity: true)
        }

        chunk += """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>
        """

        // Header row (row 1)
        chunk += "<row r=\"1\">"
        for (cIdx, colName) in columns.enumerated() {
            let ref = "\(colLetters[cIdx])1"
            chunk += "<c r=\"\(ref)\" t=\"inlineStr\"><is><t xml:space=\"preserve\">\(xmlEscape(colName))</t></is></c>"
        }
        chunk += "</row>\n"

        // Data rows (row 2+)
        for (rOffset, row) in rows.enumerated() {
            let rowNum = rOffset + 2
            chunk += "<row r=\"\(rowNum)\">"
            for cIdx in 0..<columns.count {
                guard cIdx < row.count, let value = row[cIdx] else { continue }
                let ref = "\(colLetters[cIdx])\(rowNum)"
                if isSafeExcelNumber(value) {
                    chunk += "<c r=\"\(ref)\"><v>\(value)</v></c>"
                } else {
                    chunk += "<c r=\"\(ref)\" t=\"inlineStr\"><is><t xml:space=\"preserve\">\(xmlEscape(value))</t></is></c>"
                }
            }
            chunk += "</row>\n"
            if chunk.utf8.count >= 65_536 {
                try flushChunk()
            }
        }

        chunk += """
          </sheetData>
        </worksheet>
        """
        try flushChunk()
        try sheetHandle.close()

        let stagedZip = fm.temporaryDirectory.appendingPathComponent("dbx-xlsx-out-\(UUID().uuidString).xlsx")
        defer { try? fm.removeItem(at: stagedZip) }

        try runProcess(
            executable: "/usr/bin/zip",
            arguments: ["-r", "-q", stagedZip.path, "."],
            currentDirectory: tempDir
        )

        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: stagedZip)
        } else {
            try fm.moveItem(at: stagedZip, to: url)
        }
    }

    // MARK: - Helpers

    private static func runProcess(executable: String, arguments: [String], currentDirectory: URL?) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        proc.currentDirectoryURL = currentDirectory
        let errPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe
        try proc.run()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errMsg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "exit code \(proc.terminationStatus)"
            throw XLSXError.processFailed("处理 Excel 文件失败：\(errMsg)")
        }
    }

    private static func sanitizeSheetName(_ name: String) -> String {
        let forbidden = CharacterSet(charactersIn: "[]:*?/\\")
        let cleaned = name.components(separatedBy: forbidden).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty { return "Sheet1" }
        return String(cleaned.prefix(31))
    }

    private static func columnLetters(for index: Int) -> String {
        var idx = index
        var letters = ""
        repeat {
            let rem = idx % 26
            letters = String(UnicodeScalar(65 + rem)!) + letters
            idx = idx / 26 - 1
        } while idx >= 0
        return letters
    }

    private static func isSafeExcelNumber(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == value, trimmed.count <= 11 else { return false }
        if trimmed.hasPrefix("0") && !trimmed.hasPrefix("0.") && trimmed != "0" { return false }
        if trimmed.hasPrefix("-0") && !trimmed.hasPrefix("-0.") { return false }
        guard let num = Double(trimmed), num.isFinite else { return false }
        // Avoid exponential strings or whitespace variants
        return !trimmed.lowercased().contains("e") && !trimmed.contains("+")
    }

    private static func xmlEscape(_ text: String) -> String {
        var out = String()
        out.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            let v = scalar.value
            // Strip illegal XML 1.0 control chars
            if v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D {
                continue
            }
            switch scalar {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"": out.append("&quot;")
            case "'": out.append("&apos;")
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}

// MARK: - XML Parsers

private final class SharedStringsParser: NSObject, XMLParserDelegate {
    private var strings: [String] = []
    private var insideSI = false
    private var insideT = false
    private var phoneticDepth = 0
    private var currentItem = ""

    static func parse(data: Data) -> [String] {
        let delegate = SharedStringsParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.strings
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = stripNS(elementName)
        if name == "si" {
            insideSI = true
            phoneticDepth = 0
            currentItem = ""
        } else if insideSI && name == "rPh" {
            phoneticDepth += 1
        } else if insideSI && phoneticDepth == 0 && name == "t" {
            insideT = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if insideSI && phoneticDepth == 0 && insideT {
            currentItem.append(string)
        }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if insideSI && phoneticDepth == 0 && insideT,
           let str = String(data: CDATABlock, encoding: .utf8) {
            currentItem.append(str)
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = stripNS(elementName)
        if name == "rPh" {
            phoneticDepth = max(0, phoneticDepth - 1)
        } else if name == "t" {
            insideT = false
        } else if name == "si" {
            strings.append(currentItem)
            insideSI = false
            insideT = false
            phoneticDepth = 0
        }
    }
}

private final class WorkbookRelsParser: NSObject, XMLParserDelegate {
    private var map: [String: String] = [:]

    static func parse(data: Data) -> [String: String] {
        let delegate = WorkbookRelsParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.map
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        if stripNS(elementName) == "Relationship",
           let id = attributeDict["Id"],
           let target = attributeDict["Target"] {
            map[id] = target
        }
    }
}

private enum XLSXDateStyle: Sendable {
    case none
    case dateOnly
    case timeOnly
    case dateTime
}

private final class StylesParser: NSObject, XMLParserDelegate {
    private var inNumFmts = false
    private var inCellXfs = false
    private var customNumFmts: [Int: String] = [:]
    private var cellXfNumFmtIDs: [Int] = []

    static func parse(data: Data) -> [XLSXDateStyle] {
        let delegate = StylesParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.cellXfNumFmtIDs.map { id in
            delegate.classify(numFmtId: id)
        }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = stripNS(elementName)
        if name == "numFmts" {
            inNumFmts = true
        } else if name == "cellXfs" {
            inCellXfs = true
        } else if inNumFmts && name == "numFmt",
                  let idStr = attributeDict["numFmtId"],
                  let id = Int(idStr),
                  let code = attributeDict["formatCode"] {
            customNumFmts[id] = code
        } else if inCellXfs && name == "xf" {
            let numFmtId = attributeDict["numFmtId"].flatMap(Int.init) ?? 0
            cellXfNumFmtIDs.append(numFmtId)
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = stripNS(elementName)
        if name == "numFmts" {
            inNumFmts = false
        } else if name == "cellXfs" {
            inCellXfs = false
        }
    }

    private func classify(numFmtId: Int) -> XLSXDateStyle {
        if let customCode = customNumFmts[numFmtId] {
            return Self.classifyFormatCode(customCode)
        }
        switch numFmtId {
        case 14, 15, 16, 17, 27...31, 36, 50...58:
            return .dateOnly
        case 18, 19, 20, 21, 32, 33, 45, 46, 47:
            return .timeOnly
        case 22:
            return .dateTime
        default:
            return .none
        }
    }

    private static func classifyFormatCode(_ rawCode: String) -> XLSXDateStyle {
        // 仅取首个正数区段（分号分隔正/负/零/文本格式）
        let section = rawCode.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? rawCode
        var cleaned = ""
        cleaned.reserveCapacity(section.count)
        var inQuotes = false
        var inBrackets = false
        var escaped = false
        var bracketContent = ""
        var hasElapsedTimeBracket = false

        for ch in section {
            if escaped {
                escaped = false
                continue
            }
            if ch == "\\" && !inQuotes {
                escaped = true
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                continue
            }
            if inQuotes { continue }
            if ch == "[" {
                inBrackets = true
                bracketContent = ""
                continue
            }
            if ch == "]" && inBrackets {
                inBrackets = false
                let lowerBracket = bracketContent.lowercased()
                if lowerBracket == "h" || lowerBracket == "hh" || lowerBracket == "m" || lowerBracket == "mm" || lowerBracket == "s" || lowerBracket == "ss" {
                    hasElapsedTimeBracket = true
                }
                continue
            }
            if inBrackets {
                bracketContent.append(ch)
                continue
            }
            cleaned.append(ch)
        }

        let lower = cleaned.lowercased()
        let hasDate = lower.contains("y") || lower.contains("d") || lower.contains("年") || lower.contains("日")
        let hasTime = hasElapsedTimeBracket || lower.contains("h") || lower.contains("s") || lower.contains("am/pm") || lower.contains("a/p")

        if hasDate && hasTime { return .dateTime }
        if hasDate { return .dateOnly }
        if hasTime { return .timeOnly }
        return .none
    }
}

private enum XLSXDateFormatter {
    private static let utcCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }()

    // 1899-12-30 00:00:00 UTC (1900 date system epoch accounting for Excel's 1900 leap-year bug)
    private static let epoch1900Seconds: TimeInterval = -2_209_161_600
    // 1904-01-01 00:00:00 UTC (macOS legacy 1904 date system)
    private static let epoch1904Seconds: TimeInterval = -2_082_844_800

    static func format(serial: Double, style: XLSXDateStyle, use1904DateSystem: Bool) -> String? {
        guard serial.isFinite else { return nil }
        switch style {
        case .none:
            return nil
        case .timeOnly:
            guard serial >= 0 else { return nil }
            let totalSeconds = Int((serial * 86_400.0).rounded())
            let daySeconds = ((totalSeconds % 86_400) + 86_400) % 86_400
            let h = daySeconds / 3600
            let m = (daySeconds % 3600) / 60
            let s = daySeconds % 60
            return String(format: "%02d:%02d:%02d", h, m, s)
        case .dateOnly, .dateTime:
            // Excel 支持的最大日期为 9999-12-31（serial ≈ 2,958,465）
            guard serial >= 0, serial < 2_958_466 else { return nil }
            let adjustedSerial: Double
            if !use1904DateSystem && serial >= 1 && serial < 60 {
                // 1900-01-01 到 1900-02-28 之间无 2 月 29 日偏移
                adjustedSerial = serial + 1
            } else {
                adjustedSerial = serial
            }
            let baseEpoch = use1904DateSystem ? epoch1904Seconds : epoch1900Seconds
            let roundedSeconds = (adjustedSerial * 86_400.0).rounded()
            let date = Date(timeIntervalSince1970: baseEpoch + roundedSeconds)
            let comps = utcCalendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
            guard let y = comps.year, let mo = comps.month, let d = comps.day else { return nil }
            if style == .dateOnly {
                return String(format: "%04d-%02d-%02d", y, mo, d)
            }
            let h = comps.hour ?? 0
            let mi = comps.minute ?? 0
            let s = comps.second ?? 0
            return String(format: "%04d-%02d-%02d %02d:%02d:%02d", y, mo, d, h, mi, s)
        }
    }
}

private final class WorkbookParser: NSObject, XMLParserDelegate {
    private var sheets: [(name: String, rId: String)] = []
    private var use1904DateSystem = false

    static func parse(data: Data) -> (sheets: [(name: String, rId: String)], use1904DateSystem: Bool) {
        let delegate = WorkbookParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return (delegate.sheets, delegate.use1904DateSystem)
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = stripNS(elementName)
        if name == "sheet",
           let sheetName = attributeDict["name"],
           let rId = attributeDict["r:id"] ?? attributeDict["id"] {
            sheets.append((sheetName, rId))
        } else if name == "workbookPr" {
            let v = (attributeDict["date1904"] ?? "").lowercased()
            use1904DateSystem = (v == "1" || v == "true")
        }
    }
}

private final class WorksheetParser: NSObject, XMLParserDelegate {
    private let sharedStrings: [String]
    private let cellDateStyles: [XLSXDateStyle]
    private let use1904DateSystem: Bool
    private var rows: [[String?]] = []
    private var maxColumns = 0

    private var currentRow: [Int: String?] = [:]
    private var currentRowMaxCol = -1
    private var inRow = false
    private var inCell = false
    private var currentCellCol = 0
    private var nextFallbackCol = 0
    private var currentCellType = ""
    private var currentCellStyleIndex: Int? = nil
    private var capturingValue = false
    private var phoneticDepth = 0
    private var buffer = ""
    private var inlineStringBuffer = ""

    init(sharedStrings: [String], cellDateStyles: [XLSXDateStyle], use1904DateSystem: Bool) {
        self.sharedStrings = sharedStrings
        self.cellDateStyles = cellDateStyles
        self.use1904DateSystem = use1904DateSystem
    }

    static func parse(
        data: Data,
        sharedStrings: [String],
        cellDateStyles: [XLSXDateStyle] = [],
        use1904DateSystem: Bool = false
    ) -> [[String?]] {
        let delegate = WorksheetParser(
            sharedStrings: sharedStrings,
            cellDateStyles: cellDateStyles,
            use1904DateSystem: use1904DateSystem
        )
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.normalizedRows()
    }

    private func normalizedRows() -> [[String?]] {
        let width = maxColumns
        guard width > 0 else { return [] }
        return rows.map { row in
            if row.count == width { return row }
            return row + Array(repeating: nil, count: width - row.count)
        }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = stripNS(elementName)
        if name == "row" {
            if let rStr = attributeDict["r"], let rowNum = Int(rStr), rowNum >= 1 {
                let targetIndex = rowNum - 1
                if targetIndex > rows.count && targetIndex <= rows.count + 100_000 {
                    rows.append(contentsOf: repeatElement([String?](), count: targetIndex - rows.count))
                }
            }
            inRow = true
            currentRow = [:]
            currentRowMaxCol = -1
            nextFallbackCol = 0
        } else if inRow && name == "c" {
            inCell = true
            phoneticDepth = 0
            inlineStringBuffer = ""
            currentCellType = attributeDict["t"] ?? ""
            currentCellStyleIndex = attributeDict["s"].flatMap(Int.init)
            if let ref = attributeDict["r"], let colIdx = columnIndex(fromRef: ref) {
                currentCellCol = colIdx
                nextFallbackCol = colIdx + 1
            } else {
                currentCellCol = nextFallbackCol
                nextFallbackCol += 1
            }
            buffer = ""
        } else if inCell && name == "rPh" {
            phoneticDepth += 1
        } else if inCell && phoneticDepth == 0 && (name == "v" || name == "t") {
            capturingValue = true
            buffer = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if capturingValue && phoneticDepth == 0 {
            buffer.append(string)
        }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if capturingValue && phoneticDepth == 0,
           let str = String(data: CDATABlock, encoding: .utf8) {
            buffer.append(str)
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = stripNS(elementName)
        if name == "rPh" {
            phoneticDepth = max(0, phoneticDepth - 1)
        } else if name == "v" || name == "t" {
            if capturingValue && phoneticDepth == 0 {
                if currentCellType == "inlineStr" && name == "t" {
                    inlineStringBuffer.append(buffer)
                } else {
                    let decoded: String?
                    switch currentCellType {
                    case "s":
                        if let idx = Int(buffer.trimmingCharacters(in: .whitespacesAndNewlines)),
                           idx >= 0, idx < sharedStrings.count {
                            decoded = sharedStrings[idx]
                        } else {
                            decoded = buffer
                        }
                    case "b":
                        decoded = buffer.trimmingCharacters(in: .whitespacesAndNewlines) == "1" ? "true" : "false"
                    case "", "n":
                        if let sIdx = currentCellStyleIndex,
                           sIdx >= 0, sIdx < cellDateStyles.count,
                           cellDateStyles[sIdx] != .none,
                           let serial = Double(buffer.trimmingCharacters(in: .whitespacesAndNewlines)),
                           let formattedDate = XLSXDateFormatter.format(
                               serial: serial,
                               style: cellDateStyles[sIdx],
                               use1904DateSystem: use1904DateSystem
                           ) {
                            decoded = formattedDate
                        } else {
                            decoded = buffer
                        }
                    default:
                        decoded = buffer
                    }
                    currentRow[currentCellCol] = decoded
                    if currentCellCol > currentRowMaxCol {
                        currentRowMaxCol = currentCellCol
                    }
                }
            }
            capturingValue = false
        } else if name == "c" {
            if currentCellType == "inlineStr" {
                currentRow[currentCellCol] = inlineStringBuffer.isEmpty ? nil : inlineStringBuffer
                if !inlineStringBuffer.isEmpty && currentCellCol > currentRowMaxCol {
                    currentRowMaxCol = currentCellCol
                }
            }
            inCell = false
            currentCellStyleIndex = nil
            capturingValue = false
            phoneticDepth = 0
            inlineStringBuffer = ""
        } else if name == "row" {
            if currentRowMaxCol >= 0 {
                var arr = Array<String?>(repeating: nil, count: currentRowMaxCol + 1)
                for (col, val) in currentRow {
                    arr[col] = val
                }
                rows.append(arr)
                if arr.count > maxColumns {
                    maxColumns = arr.count
                }
            } else {
                rows.append([])
            }
            inRow = false
        }
    }

    private func columnIndex(fromRef ref: String) -> Int? {
        var result = 0
        var hasLetters = false
        for scalar in ref.unicodeScalars {
            if scalar.value >= 65 && scalar.value <= 90 {
                hasLetters = true
                result = result * 26 + Int(scalar.value - 64)
            } else if scalar.value >= 97 && scalar.value <= 122 {
                hasLetters = true
                result = result * 26 + Int(scalar.value - 96)
            } else {
                break
            }
        }
        return hasLetters ? (result - 1) : nil
    }
}

private func stripNS(_ elementName: String) -> String {
    if let colon = elementName.lastIndex(of: ":") {
        return String(elementName[elementName.index(after: colon)...])
    }
    return elementName
}
