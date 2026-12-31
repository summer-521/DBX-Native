import AppKit
import Foundation

// MARK: - 1. Unix 时间戳解析 (10位秒 / 13位毫秒)

struct UnixTimestampInfo: Sendable, Equatable {
    let rawNumeric: Int64
    let isMilliseconds: Bool
    let date: Date
    let localFormatted: String
    let utcFormatted: String
    let relativeText: String
    let timeZoneLabel: String

    var tooltipText: String {
        """
        Unix 时间戳 (\(isMilliseconds ? "13位毫秒" : "10位秒"))
        本地时间：\(localFormatted) (\(timeZoneLabel))
        UTC 时间：\(utcFormatted)
        相对时间：\(relativeText)
        """
    }
}

// MARK: - 2. 二进制 / BLOB / 图片解析

struct BinaryPayloadInfo: Sendable {
    let data: Data
    let detectedFormat: String
    let isImage: Bool
    let hexDumpPreview: String
}

// MARK: - 3. JSON 树节点

struct JSONTreeNode: Identifiable, Sendable {
    enum ValueKind: Sendable {
        case object(count: Int)
        case array(count: Int)
        case string(String)
        case number(String)
        case bool(Bool)
        case null
    }

    let id: String
    let key: String
    let path: String
    let kind: ValueKind
    let children: [JSONTreeNode]?
    let rawJSONValue: String

    var isContainer: Bool {
        children != nil
    }
}

// MARK: - 4. 统一智能值检测器

enum SmartValueInspector {
    // MARK: Unix Timestamp

    /// 识别 10 位秒级或 13 位毫秒级 Unix 时间戳（1971-01-01 ~ 2100-01-01）
    static func detectUnixTimestamp(_ raw: String?, columnType: String = "", columnName: String = "") -> UnixTimestampInfo? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count == 10 || s.count == 13 else { return nil }
        guard s.allSatisfy(\.isASCII), s.allSatisfy(\.isNumber), let num = Int64(s) else { return nil }

        // 若列类型明确是非数字文本且列名不含时间关键词，仍然允许纯 10/13 位合理时间戳（如 2000~2100），
        // 但排除明显是手机号（11位已排除）或邮编（6位已排除）。
        let isMs = (s.count == 13)
        let seconds: Double
        if isMs {
            // 2000-01-01 (946684800000) ~ 2100-01-01 (4102444800000)
            guard num >= 946_684_800_000 && num <= 4_102_444_800_000 else { return nil }
            seconds = Double(num) / 1000.0
        } else {
            // 2000-01-01 (946684800) ~ 2100-01-01 (4102444800), or 1971+ if column name hints time
            let lowerName = columnName.lowercased()
            let hintsTime = lowerName.contains("time") || lowerName.contains("date")
                || lowerName.contains("_at") || lowerName.hasSuffix("ts")
                || lowerName.contains("expire") || lowerName.contains("stamp")
            let minSec: Int64 = hintsTime ? 31_536_000 : 946_684_800
            guard num >= minSec && num <= 4_102_444_800 else { return nil }
            seconds = Double(num)
        }

        let date = Date(timeIntervalSince1970: seconds)
        let (localFormatted, utcFormatted, relative) = formatUnixTimestamp(date: date, isMs: isMs)

        let tzOffsetSec = TimeZone.current.secondsFromGMT(for: date)
        let tzHours = tzOffsetSec / 3600
        let tzSign = tzHours >= 0 ? "+" : ""
        let tzLabel = "UTC\(tzSign)\(tzHours)"

        return UnixTimestampInfo(
            rawNumeric: num,
            isMilliseconds: isMs,
            date: date,
            localFormatted: localFormatted,
            utcFormatted: utcFormatted,
            relativeText: relative,
            timeZoneLabel: tzLabel
        )
    }

    private static let formatterLock = NSLock()
    private static let localSecFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()
    private static let localMsFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()
    private static let utcSecFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return f
    }()
    private static let utcMsFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        return f
    }()
    nonisolated(unsafe) private static let relativeFmt: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "zh_Hans")
        f.unitsStyle = .short
        return f
    }()

    private static func formatUnixTimestamp(date: Date, isMs: Bool) -> (String, String, String) {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        let localFmt = isMs ? localMsFmt : localSecFmt
        localFmt.timeZone = TimeZone.current
        let utcFmt = isMs ? utcMsFmt : utcSecFmt
        return (
            localFmt.string(from: date),
            utcFmt.string(from: date),
            relativeFmt.localizedString(for: date, relativeTo: Date())
        )
    }

    // MARK: ENUM & BOOLEAN Options

    /// 返回 ENUM 或 BOOLEAN 列的下拉可选项；普通列返回 nil
    static func dropdownOptions(forColumnType rawType: String, isPostgreSQL: Bool) -> [String]? {
        let trimmed = rawType.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()

        // 1. 严格 BOOLEAN / BIT(1)（排除 MySQL TINYINT(1)，其常用于 1/2/3 等多状态码而非纯布尔）
        if lower == "bool" || lower == "boolean" || lower == "bit(1)" {
            return isPostgreSQL ? ["true", "false"] : ["1", "0"]
        }

        // 2. MySQL / MariaDB ENUM('a','b','c')
        if lower.hasPrefix("enum("), let openIdx = trimmed.firstIndex(of: "("), let closeIdx = trimmed.lastIndex(of: ")"), openIdx < closeIdx {
            let inner = String(trimmed[trimmed.index(after: openIdx)..<closeIdx])
            let parsed = parseSQLEnumValues(inner)
            if !parsed.isEmpty {
                return parsed
            }
        }
        return nil
    }

    /// 返回 MySQL / MariaDB SET('a','b','c') 列的多选可选项
    static func setOptions(forColumnType rawType: String) -> [String]? {
        let trimmed = rawType.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("set("),
              let openIdx = trimmed.firstIndex(of: "("),
              let closeIdx = trimmed.lastIndex(of: ")"),
              openIdx < closeIdx
        else { return nil }
        let inner = String(trimmed[trimmed.index(after: openIdx)..<closeIdx])
        let parsed = parseSQLEnumValues(inner)
        return parsed.isEmpty ? nil : parsed
    }

    /// 校验 JSON 文本语法并返回错误信息
    static func validateJSON(_ raw: String) -> (isValid: Bool, errorMessage: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            return (false, "内容为空")
        }
        do {
            _ = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            return (true, nil)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    /// 检测 WKT / EWKT / EWKB 空间数据并生成可读摘要
    static func detectSpatialInfo(_ raw: String, columnType: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let upper = trimmed.uppercased()
        let wktPrefixes = [
            "POINT", "LINESTRING", "POLYGON", "MULTIPOINT",
            "MULTILINESTRING", "MULTIPOLYGON", "GEOMETRYCOLLECTION"
        ]
        var body = upper
        var sridPrefix = ""
        if body.hasPrefix("SRID="), let semi = body.firstIndex(of: ";") {
            sridPrefix = String(body[..<semi]) + " · "
            body = String(body[body.index(after: semi)...]).trimmingCharacters(in: .whitespaces)
        }
        for prefix in wktPrefixes {
            if body.hasPrefix(prefix + "(") || body.hasPrefix(prefix + " (") || body.hasPrefix(prefix + " Z") || body.hasPrefix(prefix + " EMPTY") {
                return "\(sridPrefix)WKT \(prefix)"
            }
        }
        let lowerType = columnType.lowercased()
        let isSpatialCol = lowerType.contains("geometry") || lowerType.contains("geography")
            || lowerType.contains("point") || lowerType.contains("polygon") || lowerType.contains("linestring")
        if isSpatialCol {
            let hex = trimmed.hasPrefix("\\x") || trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X")
                ? String(trimmed.dropFirst(2))
                : trimmed
            if hex.count >= 18 && hex.count % 2 == 0 && hex.allSatisfy({ $0.isHexDigit }) {
                let endian = hex.prefix(2)
                if endian == "01" || endian == "00" {
                    return "EWKB 十六进制空间数据 (\(hex.count / 2) 字节)"
                }
            }
        }
        return nil
    }

    private static func parseSQLEnumValues(_ inner: String) -> [String] {
        var values: [String] = []
        var current = ""
        var inQuote = false
        var idx = inner.startIndex

        while idx < inner.endIndex {
            let ch = inner[idx]
            if inQuote {
                if ch == "\\" {
                    let next = inner.index(after: idx)
                    if next < inner.endIndex {
                        current.append(inner[next])
                        idx = inner.index(after: next)
                        continue
                    }
                } else if ch == "'" {
                    let next = inner.index(after: idx)
                    if next < inner.endIndex && inner[next] == "'" {
                        current.append("'")
                        idx = inner.index(after: next)
                        continue
                    }
                    inQuote = false
                    values.append(current)
                    current = ""
                } else {
                    current.append(ch)
                }
            } else {
                if ch == "'" {
                    inQuote = true
                    current = ""
                }
            }
            idx = inner.index(after: idx)
        }
        return values
    }

    // MARK: JSON Tree

    static func looksLikeJSON(_ raw: String?) -> Bool {
        guard let raw else { return false }
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return (t.hasPrefix("{") && t.hasSuffix("}")) || (t.hasPrefix("[") && t.hasSuffix("]"))
    }

    static func parseJSONTree(_ raw: String?) -> [JSONTreeNode]? {
        guard let raw, looksLikeJSON(raw),
              let data = raw.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        else { return nil }

        if let dict = obj as? [String: Any] {
            return dict.keys.sorted().map { key in
                buildNode(key: key, path: "$.\(key)", value: dict[key] ?? NSNull())
            }
        }
        if let arr = obj as? [Any] {
            return arr.enumerated().map { idx, elem in
                buildNode(key: "[\(idx)]", path: "$[\(idx)]", value: elem)
            }
        }
        return nil
    }

    private static func buildNode(key: String, path: String, value: Any) -> JSONTreeNode {
        if let dict = value as? [String: Any] {
            let children = dict.keys.sorted().map { k in
                buildNode(key: k, path: "\(path).\(k)", value: dict[k] ?? NSNull())
            }
            return JSONTreeNode(
                id: path,
                key: key,
                path: path,
                kind: .object(count: dict.count),
                children: children,
                rawJSONValue: stringifyJSON(dict)
            )
        }
        if let arr = value as? [Any] {
            let children = arr.enumerated().map { idx, elem in
                buildNode(key: "[\(idx)]", path: "\(path)[\(idx)]", value: elem)
            }
            return JSONTreeNode(
                id: path,
                key: key,
                path: path,
                kind: .array(count: arr.count),
                children: children,
                rawJSONValue: stringifyJSON(arr)
            )
        }
        if let str = value as? String {
            return JSONTreeNode(
                id: path,
                key: key,
                path: path,
                kind: .string(str),
                children: nil,
                rawJSONValue: str
            )
        }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                let b = num.boolValue
                return JSONTreeNode(
                    id: path,
                    key: key,
                    path: path,
                    kind: .bool(b),
                    children: nil,
                    rawJSONValue: b ? "true" : "false"
                )
            }
            let s = num.stringValue
            return JSONTreeNode(
                id: path,
                key: key,
                path: path,
                kind: .number(s),
                children: nil,
                rawJSONValue: s
            )
        }
        return JSONTreeNode(
            id: path,
            key: key,
            path: path,
            kind: .null,
            children: nil,
            rawJSONValue: "null"
        )
    }

    private static func stringifyJSON(_ obj: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let str = String(data: data, encoding: .utf8)
        else { return "" }
        return str
    }

    // MARK: BLOB / Binary / Image Detection & Hex Dump

    static func isBinaryColumnType(_ columnType: String) -> Bool {
        let low = columnType.lowercased()
        return low.contains("blob") || low.contains("binary") || low.contains("bytea") || low.contains("raw")
    }

    static func decodeBinaryPayload(_ raw: String?, columnType: String = "") -> BinaryPayloadInfo? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let binaryCol = isBinaryColumnType(columnType)
        var decoded: Data?

        // 1. data:image/...;base64,...
        if trimmed.hasPrefix("data:image/"), let comma = trimmed.firstIndex(of: ",") {
            let b64 = String(trimmed[trimmed.index(after: comma)...])
            decoded = Data(base64Encoded: b64, options: .ignoreUnknownCharacters)
        }
        // 2. Hex prefixed: 0x... or \x... (PostgreSQL bytea)
        else if trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X") || trimmed.hasPrefix("\\x") {
            let hexBody = String(trimmed.dropFirst(2))
            if hexBody.count >= 2, hexBody.count.isMultiple(of: 2) {
                decoded = dataFromHex(hexBody)
            }
        }
        // 3. Binary column: pure hex or base64 or raw UTF-8 bytes
        else if binaryCol {
            if trimmed.count >= 4, trimmed.count.isMultiple(of: 2), let hexData = dataFromHex(trimmed) {
                decoded = hexData
            } else if trimmed.count >= 16, let b64Data = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters), !b64Data.isEmpty {
                decoded = b64Data
            } else {
                decoded = trimmed.data(using: .utf8)
            }
        }
        // 4. Non-binary column containing raw Base64 image (PNG iVBOR..., JPEG /9j/..., GIF R0lGOD..., WebP UklGR...)
        else if trimmed.count >= 40 && (
            trimmed.hasPrefix("iVBORw0KGgo")
                || trimmed.hasPrefix("/9j/")
                || trimmed.hasPrefix("R0lGOD")
                || trimmed.hasPrefix("UklGR")
        ) {
            decoded = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters)
        }

        guard let data = decoded, !data.isEmpty else { return nil }
        let format = detectMagicFormat(data)
        let isImg = (format == "PNG" || format == "JPEG" || format == "GIF" || format == "WebP" || format == "BMP" || format == "TIFF")
            || (NSImage(data: data) != nil && (binaryCol || trimmed.hasPrefix("data:image/")))

        // For non-binary columns without recognized image/binary header, don't falsely treat normal hex strings as binary
        if !binaryCol && !isImg && !trimmed.hasPrefix("\\x") && !trimmed.hasPrefix("0x") {
            return nil
        }

        return BinaryPayloadInfo(
            data: data,
            detectedFormat: format,
            isImage: isImg,
            hexDumpPreview: formatHexDump(data, maxBytes: 8192)
        )
    }

    static func dataFromHex(_ hex: String) -> Data? {
        let bytes = Array(hex.utf8)
        guard !bytes.isEmpty, bytes.count.isMultiple(of: 2) else { return nil }
        var out = Data()
        out.reserveCapacity(bytes.count / 2)

        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 65...70: return c - 55
            case 97...102: return c - 87
            default: return nil
            }
        }

        var i = 0
        while i < bytes.count {
            guard let hi = nibble(bytes[i]), let lo = nibble(bytes[i + 1]) else { return nil }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    static func detectMagicFormat(_ data: Data) -> String {
        let b = [UInt8](data.prefix(12))
        if b.count >= 8 && b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47 { return "PNG" }
        if b.count >= 3 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF { return "JPEG" }
        if b.count >= 4 && b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x38 { return "GIF" }
        if b.count >= 12 && b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46
            && b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50
        { return "WebP" }
        if b.count >= 2 && b[0] == 0x42 && b[1] == 0x4D { return "BMP" }
        if b.count >= 4 && ((b[0] == 0x49 && b[1] == 0x49 && b[2] == 0x2A && b[3] == 0x00)
            || (b[0] == 0x4D && b[1] == 0x4D && b[2] == 0x00 && b[3] == 0x2A))
        { return "TIFF" }
        if b.count >= 4 && b[0] == 0x25 && b[1] == 0x50 && b[2] == 0x44 && b[3] == 0x46 { return "PDF" }
        if b.count >= 2 && b[0] == 0x1F && b[1] == 0x8B { return "GZip" }
        if b.count >= 4 && b[0] == 0x50 && b[1] == 0x4B && b[2] == 0x03 && b[3] == 0x04 { return "ZIP" }
        return "Binary"
    }

    static func formatHexDump(_ data: Data, maxBytes: Int = 8192) -> String {
        let slice = data.prefix(maxBytes)
        let bytes = [UInt8](slice)
        var lines: [String] = []
        lines.reserveCapacity((bytes.count + 15) / 16 + 1)

        var offset = 0
        while offset < bytes.count {
            let end = min(offset + 16, bytes.count)

            var hexPart = ""
            var asciiPart = ""
            for i in 0..<16 {
                if i == 8 { hexPart += " " }
                if offset + i < end {
                    let byte = bytes[offset + i]
                    hexPart += String(format: "%02x ", byte)
                    if byte >= 0x20 && byte <= 0x7E {
                        asciiPart.append(Character(UnicodeScalar(byte)))
                    } else {
                        asciiPart.append(".")
                    }
                } else {
                    hexPart += "   "
                    asciiPart.append(" ")
                }
            }
            lines.append(String(format: "%08x  %@ |%@|", offset, hexPart, asciiPart))
            offset = end
        }

        if data.count > maxBytes {
            lines.append("… 已截断显示前 \(maxBytes) 字节（总计 \(data.count) 字节）")
        }
        return lines.joined(separator: "\n")
    }
}
