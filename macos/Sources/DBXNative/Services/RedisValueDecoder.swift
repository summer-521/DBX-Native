import Compression
import Foundation

enum RedisValueDecoder: String, CaseIterable, Identifiable {
    case none = "无"
    case gzip = "GZip"
    case zlib = "Zlib"
    case deflate = "Deflate"
    case base64 = "Base64"
    case url = "URL"
    case unicode = "Unicode"
    case protobuf = "Protobuf"
    case msgpack = "Msgpack"
    case phpSerialize = "PHP Serialize"

    var id: String { rawValue }

    enum DecodeError: LocalizedError {
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .failed(let msg): msg
            }
        }
    }

    func decode(_ rawValue: String) -> Result<String, Error> {
        do {
            switch self {
            case .none:
                return .success(rawValue)
            case .gzip:
                let bytes = extractBinaryBytes(from: rawValue)
                let decompressed = try Self.decompressGZip(bytes)
                return .success(Self.formatDecodedBytes(decompressed))
            case .zlib:
                let bytes = extractBinaryBytes(from: rawValue)
                let decompressed = try Self.decompressZlib(bytes)
                return .success(Self.formatDecodedBytes(decompressed))
            case .deflate:
                let bytes = extractBinaryBytes(from: rawValue)
                let decompressed = try Self.inflateRawDeflate(bytes)
                return .success(Self.formatDecodedBytes(decompressed))
            case .base64:
                guard let data = Self.decodeStrictBase64(rawValue),
                      !data.isEmpty
                else {
                    throw DecodeError.failed("内容不是有效的 Base64 编码")
                }
                return .success(Self.formatDecodedBytes(data))
            case .url:
                let normalized = rawValue.replacingOccurrences(of: "+", with: " ")
                guard let decoded = normalized.removingPercentEncoding else {
                    throw DecodeError.failed("内容不是有效的 URL 编码")
                }
                return .success(decoded)
            case .unicode:
                return .success(Self.unescapeUnicode(rawValue))
            case .protobuf:
                let bytes = extractBinaryBytes(from: rawValue)
                let obj = try Self.decodeProtobufMessage(bytes)
                let json = try Self.prettyJSON(from: obj)
                return .success(json)
            case .msgpack:
                let bytes = extractBinaryBytes(from: rawValue)
                let obj = try Self.decodeMsgpack(bytes)
                let json = try Self.prettyJSON(from: obj)
                return .success(json)
            case .phpSerialize:
                let bytes = Data(rawValue.utf8)
                let obj = try Self.decodePHPSerialized(bytes)
                let json = try Self.prettyJSON(from: obj)
                return .success(json)
            }
        } catch {
            return .failure(error)
        }
    }

    // MARK: - 字节与文本格式化

    private static let maxDecompressedBytes = 16 * 1024 * 1024
    private static let maxNestingDepth = 64

    static func decodeStrictBase64(_ text: String) -> Data? {
        var stripped = ""
        stripped.reserveCapacity(text.count)
        var hasStandardChars = false
        var hasURLSafeChars = false

        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x20, 0x09, 0x0a, 0x0d:
                continue
            case UInt32(ascii: "+"), UInt32(ascii: "/"):
                hasStandardChars = true
                stripped.unicodeScalars.append(scalar)
            case UInt32(ascii: "-"), UInt32(ascii: "_"):
                hasURLSafeChars = true
                stripped.unicodeScalars.append(scalar)
            case UInt32(ascii: "A")...UInt32(ascii: "Z"),
                 UInt32(ascii: "a")...UInt32(ascii: "z"),
                 UInt32(ascii: "0")...UInt32(ascii: "9"),
                 UInt32(ascii: "="):
                stripped.unicodeScalars.append(scalar)
            default:
                return nil
            }
        }

        guard stripped.count >= 4, !(hasStandardChars && hasURLSafeChars) else {
            return nil
        }

        if let eqIdx = stripped.firstIndex(of: "=") {
            let suffix = stripped[eqIdx...]
            guard suffix.count <= 2, suffix.allSatisfy({ $0 == "=" }) else {
                return nil
            }
        }

        var normalized = stripped
        if hasURLSafeChars {
            normalized = normalized
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
        }

        let rem = normalized.count % 4
        if rem == 1 {
            return nil
        }
        if rem != 0 {
            if hasURLSafeChars && !normalized.contains("=") {
                normalized.append(String(repeating: "=", count: 4 - rem))
            } else {
                return nil
            }
        }

        return Data(base64Encoded: normalized)
    }

    private func extractBinaryBytes(from rawValue: String) -> Data {
        if let b64 = Self.decodeStrictBase64(rawValue), !b64.isEmpty {
            return b64
        }
        return Data(rawValue.utf8)
    }

    private static func formatDecodedBytes(_ data: Data) -> String {
        if let str = String(data: data, encoding: .utf8) {
            return str
        }
        return data.map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    private static func sanitizeForJSON(_ value: Any) -> Any {
        if value is NSNull { return NSNull() }
        if let b = value as? Bool { return b }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue
            }
            let d = num.doubleValue
            if d.isNaN { return "NaN" }
            if d.isInfinite { return d > 0 ? "Infinity" : "-Infinity" }
            return num
        }
        if let d = value as? Double {
            if d.isNaN { return "NaN" }
            if d.isInfinite { return d > 0 ? "Infinity" : "-Infinity" }
            return d
        }
        if let f = value as? Float {
            if f.isNaN { return "NaN" }
            if f.isInfinite { return f > 0 ? "Infinity" : "-Infinity" }
            return Double(f)
        }
        if let arr = value as? [Any] {
            return arr.map { sanitizeForJSON($0) }
        }
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                out[k] = sanitizeForJSON(v)
            }
            return out
        }
        if let dict = value as? [AnyHashable: Any] {
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                out[String(describing: k)] = sanitizeForJSON(v)
            }
            return out
        }
        if let s = value as? String { return s }
        return String(describing: value)
    }

    private static func prettyJSON(from object: Any) throws -> String {
        let sanitized = sanitizeForJSON(object)
        if let b = sanitized as? Bool { return b ? "true" : "false" }
        if JSONSerialization.isValidJSONObject(sanitized) {
            let data = try JSONSerialization.data(withJSONObject: sanitized, options: [.prettyPrinted, .sortedKeys])
            if let str = String(data: data, encoding: .utf8) {
                return str
            }
        }
        if let s = sanitized as? String { return s }
        if let n = sanitized as? NSNumber { return n.stringValue }
        if sanitized is NSNull { return "null" }
        return String(describing: sanitized)
    }

    // MARK: - GZip / Zlib / Deflate 解压

    private static func decompressGZip(_ data: Data) throws -> Data {
        let bytes = [UInt8](data)
        guard bytes.count >= 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 0x08 else {
            throw DecodeError.failed("无效的 GZip 数据头")
        }
        let flags = bytes[3]
        var offset = 10

        if (flags & 0x04) != 0 { // FEXTRA
            guard offset + 2 <= bytes.count else { throw DecodeError.failed("GZip FEXTRA 截断") }
            let xlen = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
            offset += 2 + xlen
        }
        if (flags & 0x08) != 0 { // FNAME
            while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if (flags & 0x10) != 0 { // FCOMMENT
            while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if (flags & 0x02) != 0 { // FHCRC
            offset += 2
        }

        guard offset < bytes.count - 8 else {
            throw DecodeError.failed("GZip 压缩数据体无效")
        }
        let rawDeflate = Data(bytes[offset..<(bytes.count - 8)])
        return try inflateRawDeflate(rawDeflate)
    }

    private static func decompressZlib(_ data: Data) throws -> Data {
        let bytes = [UInt8](data)
        guard bytes.count >= 6, (bytes[0] & 0x0f) == 0x08 else {
            throw DecodeError.failed("无效的 Zlib 数据头")
        }
        var offset = 2
        if (bytes[1] & 0x20) != 0 { // FDICT
            offset += 4
        }
        let end = max(offset, bytes.count - 4)
        guard offset < end else {
            throw DecodeError.failed("Zlib 数据体为空")
        }
        return try inflateRawDeflate(Data(bytes[offset..<end]))
    }

    private static func inflateRawDeflate(_ data: Data) throws -> Data {
        guard !data.isEmpty else {
            throw DecodeError.failed("Deflate 数据为空")
        }
        let dummyDst = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        let dummySrc = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer {
            dummyDst.deallocate()
            dummySrc.deallocate()
        }

        var stream = compression_stream(dst_ptr: dummyDst, dst_size: 0, src_ptr: dummySrc, src_size: 0, state: nil)
        let statusInit = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
        guard statusInit != COMPRESSION_STATUS_ERROR else {
            throw DecodeError.failed("初始化解压流失败")
        }
        defer { compression_stream_destroy(&stream) }

        let bufferSize = 65_536
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { dstBuffer.deallocate() }

        var output = Data()
        try data.withUnsafeBytes { rawBuf in
            guard let basePtr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            stream.src_ptr = basePtr
            stream.src_size = data.count

            while true {
                stream.dst_ptr = dstBuffer
                stream.dst_size = bufferSize

                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = bufferSize - stream.dst_size
                if produced > 0 {
                    guard output.count + produced <= maxDecompressedBytes else {
                        throw DecodeError.failed("解压后数据超过 16 MB 安全上限")
                    }
                    output.append(dstBuffer, count: produced)
                }

                switch status {
                case COMPRESSION_STATUS_END:
                    return
                case COMPRESSION_STATUS_OK:
                    if produced == 0 && stream.src_size == 0 {
                        return
                    }
                default:
                    throw DecodeError.failed("解压 Deflate 数据流失败")
                }
            }
        }
        return output
    }

    // MARK: - Unicode 反转义 (\uXXXX / \UXXXXXXXX / \uD800..\uDFFF)

    private static func unescapeUnicode(_ input: String) -> String {
        var result = ""
        var utf16PendingHigh: UInt16? = nil
        var idx = input.startIndex

        func flushPendingHigh() {
            if let high = utf16PendingHigh {
                result.append("\\u" + String(format: "%04x", high))
                utf16PendingHigh = nil
            }
        }

        while idx < input.endIndex {
            let nextIdx = input.index(after: idx)
            if input[idx] == "\\", nextIdx < input.endIndex {
                let esc = input[nextIdx]
                if esc == "\\" {
                    flushPendingHigh()
                    result.append("\\\\")
                    idx = input.index(after: nextIdx)
                    continue
                }
                if esc == "u",
                   let hexEnd = input.index(idx, offsetBy: 6, limitedBy: input.endIndex) {
                    let hexStart = input.index(idx, offsetBy: 2)
                    if let codeUnit = UInt16(input[hexStart..<hexEnd], radix: 16) {
                        if (0xD800...0xDBFF).contains(codeUnit) {
                            flushPendingHigh()
                            utf16PendingHigh = codeUnit
                        } else if (0xDC00...0xDFFF).contains(codeUnit), let high = utf16PendingHigh {
                            let combined = 0x10000 + ((UInt32(high) - 0xD800) << 10) + (UInt32(codeUnit) - 0xDC00)
                            if let scalar = UnicodeScalar(combined) {
                                result.append(Character(scalar))
                            }
                            utf16PendingHigh = nil
                        } else if let scalar = UnicodeScalar(codeUnit) {
                            flushPendingHigh()
                            result.append(Character(scalar))
                        } else {
                            flushPendingHigh()
                            result.append(contentsOf: input[idx..<hexEnd])
                        }
                        idx = hexEnd
                        continue
                    }
                }
                if esc == "U",
                   let hexEnd = input.index(idx, offsetBy: 10, limitedBy: input.endIndex) {
                    let hexStart = input.index(idx, offsetBy: 2)
                    if let codePoint = UInt32(input[hexStart..<hexEnd], radix: 16),
                       let scalar = UnicodeScalar(codePoint) {
                        flushPendingHigh()
                        result.append(Character(scalar))
                        idx = hexEnd
                        continue
                    }
                }
            }
            flushPendingHigh()
            result.append(input[idx])
            idx = nextIdx
        }
        flushPendingHigh()
        return result
    }

    // MARK: - Protobuf 无 Schema 线格式解析

    private static func decodeProtobufMessage(_ data: Data, depth: Int = 0) throws -> [String: Any] {
        guard depth < maxNestingDepth else {
            throw DecodeError.failed("Protobuf 嵌套层级过深")
        }
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else {
            throw DecodeError.failed("Protobuf 数据为空")
        }
        var offset = 0
        var fields: [String: Any] = [:]

        func readVarint() throws -> UInt64 {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while offset < bytes.count {
                let b = bytes[offset]
                offset += 1
                value |= UInt64(b & 0x7f) << shift
                if (b & 0x80) == 0 {
                    return value
                }
                shift += 7
                if shift >= 64 {
                    throw DecodeError.failed("Protobuf Varint 溢出")
                }
            }
            throw DecodeError.failed("Protobuf Varint 数据截断")
        }

        func appendValue(_ key: String, _ val: Any) {
            if let existing = fields[key] {
                if var arr = existing as? [Any] {
                    arr.append(val)
                    fields[key] = arr
                } else {
                    fields[key] = [existing, val]
                }
            } else {
                fields[key] = val
            }
        }

        while offset < bytes.count {
            let tag = try readVarint()
            let fieldNumber = tag >> 3
            let wireType = Int(tag & 0x07)
            guard fieldNumber > 0 else {
                throw DecodeError.failed("无效的 Protobuf 字段号")
            }
            let key = String(fieldNumber)

            switch wireType {
            case 0: // Varint
                let v = try readVarint()
                appendValue(key, v <= UInt64(Int64.max) ? Int64(v) : String(v))
            case 1: // 64-bit
                guard offset + 8 <= bytes.count else {
                    throw DecodeError.failed("Protobuf 64-bit 字段截断")
                }
                let slice = bytes[offset..<(offset + 8)]
                offset += 8
                appendValue(key, slice.map { String(format: "%02x", $0) }.joined())
            case 2: // Length-delimited
                let len64 = try readVarint()
                guard len64 <= UInt64(bytes.count - offset) else {
                    throw DecodeError.failed("Protobuf 长度字段越界")
                }
                let len = Int(len64)
                let slice = Data(bytes[offset..<(offset + len)])
                offset += len
                let hasControlOrTagByte = slice.contains { $0 < 0x20 && $0 != 0x09 && $0 != 0x0d }
                if hasControlOrTagByte,
                   !slice.isEmpty,
                   let nested = try? decodeProtobufMessage(slice, depth: depth + 1),
                   !nested.isEmpty {
                    appendValue(key, nested)
                } else if let str = String(data: slice, encoding: .utf8), isPrintableText(str) {
                    appendValue(key, str)
                } else if !slice.isEmpty,
                          let nested = try? decodeProtobufMessage(slice, depth: depth + 1),
                          !nested.isEmpty {
                    appendValue(key, nested)
                } else {
                    appendValue(key, slice.map { String(format: "%02x", $0) }.joined())
                }
            case 5: // 32-bit
                guard offset + 4 <= bytes.count else {
                    throw DecodeError.failed("Protobuf 32-bit 字段截断")
                }
                let slice = bytes[offset..<(offset + 4)]
                offset += 4
                appendValue(key, slice.map { String(format: "%02x", $0) }.joined())
            default:
                throw DecodeError.failed("不支持的 Protobuf WireType (\(wireType))")
            }
        }

        guard !fields.isEmpty else {
            throw DecodeError.failed("未解析到有效 Protobuf 字段")
        }
        return fields
    }

    private static func isPrintableText(_ str: String) -> Bool {
        for scalar in str.unicodeScalars {
            if scalar.value < 0x20 && scalar.value != 0x09 && scalar.value != 0x0a && scalar.value != 0x0d {
                return false
            }
            if scalar.value == 0x7f || scalar == UnicodeScalar(0xFFFD) {
                return false
            }
        }
        return true
    }

    // MARK: - MessagePack 解析

    private static func decodeMsgpack(_ data: Data) throws -> Any {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { throw DecodeError.failed("MessagePack 数据为空") }
        var offset = 0

        func readByte() throws -> UInt8 {
            guard offset < bytes.count else { throw DecodeError.failed("MessagePack 数据截断") }
            defer { offset += 1 }
            return bytes[offset]
        }

        func readIntBE(_ count: Int) throws -> UInt64 {
            guard offset + count <= bytes.count else { throw DecodeError.failed("MessagePack 整数截断") }
            var val: UInt64 = 0
            for i in 0..<count {
                val = (val << 8) | UInt64(bytes[offset + i])
            }
            offset += count
            return val
        }

        func readData(_ count: Int) throws -> Data {
            guard count >= 0, offset + count <= bytes.count else { throw DecodeError.failed("MessagePack 字节串截断") }
            defer { offset += count }
            return Data(bytes[offset..<(offset + count)])
        }

        func parseValue(depth: Int) throws -> Any {
            guard depth < maxNestingDepth else {
                throw DecodeError.failed("MessagePack 嵌套层级过深")
            }
            let b = try readByte()
            switch b {
            case 0x00...0x7f:
                return Int(b)
            case 0xe0...0xff:
                return Int(Int8(bitPattern: b))
            case 0x80...0x8f:
                return try parseMap(count: Int(b & 0x0f), depth: depth + 1)
            case 0x90...0x9f:
                return try parseArray(count: Int(b & 0x0f), depth: depth + 1)
            case 0xa0...0xbf:
                let d = try readData(Int(b & 0x1f))
                return String(data: d, encoding: .utf8) ?? d.base64EncodedString()
            case 0xc0:
                return NSNull()
            case 0xc2:
                return false
            case 0xc3:
                return true
            case 0xc4:
                let d = try readData(Int(try readByte()))
                return d.base64EncodedString()
            case 0xc5:
                let d = try readData(Int(try readIntBE(2)))
                return d.base64EncodedString()
            case 0xc6:
                let d = try readData(Int(try readIntBE(4)))
                return d.base64EncodedString()
            case 0xca:
                let bits = UInt32(try readIntBE(4))
                return Double(Float(bitPattern: bits))
            case 0xcb:
                let bits = try readIntBE(8)
                return Double(bitPattern: bits)
            case 0xcc:
                return UInt64(try readByte())
            case 0xcd:
                return try readIntBE(2)
            case 0xce:
                return try readIntBE(4)
            case 0xcf:
                let v = try readIntBE(8)
                return v <= UInt64(Int64.max) ? Int64(v) : String(v)
            case 0xd0:
                return Int(Int8(bitPattern: try readByte()))
            case 0xd1:
                return Int(Int16(bitPattern: UInt16(try readIntBE(2))))
            case 0xd2:
                return Int(Int32(bitPattern: UInt32(try readIntBE(4))))
            case 0xd3:
                return Int64(bitPattern: try readIntBE(8))
            case 0xd9:
                let d = try readData(Int(try readByte()))
                return String(data: d, encoding: .utf8) ?? d.base64EncodedString()
            case 0xda:
                let d = try readData(Int(try readIntBE(2)))
                return String(data: d, encoding: .utf8) ?? d.base64EncodedString()
            case 0xdb:
                let d = try readData(Int(try readIntBE(4)))
                return String(data: d, encoding: .utf8) ?? d.base64EncodedString()
            case 0xdc:
                return try parseArray(count: Int(try readIntBE(2)), depth: depth + 1)
            case 0xdd:
                return try parseArray(count: Int(try readIntBE(4)), depth: depth + 1)
            case 0xde:
                return try parseMap(count: Int(try readIntBE(2)), depth: depth + 1)
            case 0xdf:
                return try parseMap(count: Int(try readIntBE(4)), depth: depth + 1)
            default:
                throw DecodeError.failed(String(format: "不支持的 MessagePack 标记 0x%02x", b))
            }
        }

        func parseArray(count: Int, depth: Int) throws -> [Any] {
            guard count >= 0, count <= bytes.count - offset else {
                throw DecodeError.failed("MessagePack 数组长度超出剩余字节")
            }
            var arr: [Any] = []
            arr.reserveCapacity(min(count, 1024))
            for _ in 0..<count {
                arr.append(try parseValue(depth: depth))
            }
            return arr
        }

        func parseMap(count: Int, depth: Int) throws -> [String: Any] {
            guard count >= 0, count <= (bytes.count - offset) / 2 else {
                throw DecodeError.failed("MessagePack Map 长度超出剩余字节")
            }
            var dict: [String: Any] = [:]
            dict.reserveCapacity(min(count, 1024))
            for _ in 0..<count {
                let k = try parseValue(depth: depth)
                let v = try parseValue(depth: depth)
                let keyStr = (k as? String) ?? String(describing: k)
                dict[keyStr] = v
            }
            return dict
        }

        return try parseValue(depth: 0)
    }

    // MARK: - PHP Serialize 解析 (N; / b: / i: / d: / s: / a: / O:)

    private static func decodePHPSerialized(_ data: Data) throws -> Any {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { throw DecodeError.failed("PHP 序列化数据为空") }
        var offset = 0

        func readUntil(_ sentinel: UInt8) throws -> String {
            let start = offset
            while offset < bytes.count && bytes[offset] != sentinel {
                offset += 1
            }
            guard offset < bytes.count else {
                throw DecodeError.failed("PHP 序列化格式截断")
            }
            let slice = Data(bytes[start..<offset])
            offset += 1 // skip sentinel
            return String(data: slice, encoding: .utf8) ?? ""
        }

        func expect(_ char: UInt8) throws {
            guard offset < bytes.count, bytes[offset] == char else {
                throw DecodeError.failed("PHP 序列化语法不匹配")
            }
            offset += 1
        }

        func readQuotedByteString() throws -> String {
            let lenStr = try readUntil(UInt8(ascii: ":"))
            guard let byteLen = Int(lenStr), byteLen >= 0 else {
                throw DecodeError.failed("无效的 PHP 字符串长度")
            }
            try expect(UInt8(ascii: "\""))
            guard offset + byteLen <= bytes.count else {
                throw DecodeError.failed("PHP 字符串内容越界")
            }
            let slice = Data(bytes[offset..<(offset + byteLen)])
            offset += byteLen
            try expect(UInt8(ascii: "\""))
            return String(data: slice, encoding: .utf8) ?? slice.base64EncodedString()
        }

        func parseValue(depth: Int) throws -> Any {
            guard depth < maxNestingDepth else {
                throw DecodeError.failed("PHP 序列化嵌套层级过深")
            }
            guard offset < bytes.count else { throw DecodeError.failed("PHP 序列化意外结束") }
            let kind = bytes[offset]
            offset += 1

            switch kind {
            case UInt8(ascii: "N"):
                try expect(UInt8(ascii: ";"))
                return NSNull()
            case UInt8(ascii: "b"):
                try expect(UInt8(ascii: ":"))
                let val = try readUntil(UInt8(ascii: ";"))
                return val == "1"
            case UInt8(ascii: "i"):
                try expect(UInt8(ascii: ":"))
                let val = try readUntil(UInt8(ascii: ";"))
                guard let parsed = Int64(val) else {
                    throw DecodeError.failed("无效的 PHP 整数值：\(val)")
                }
                return parsed
            case UInt8(ascii: "d"):
                try expect(UInt8(ascii: ":"))
                let val = try readUntil(UInt8(ascii: ";"))
                switch val.uppercased() {
                case "INF": return Double.infinity
                case "-INF": return -Double.infinity
                case "NAN": return Double.nan
                default:
                    guard let parsed = Double(val) else {
                        throw DecodeError.failed("无效的 PHP 浮点值：\(val)")
                    }
                    return parsed
                }
            case UInt8(ascii: "s"):
                try expect(UInt8(ascii: ":"))
                let str = try readQuotedByteString()
                try expect(UInt8(ascii: ";"))
                return str
            case UInt8(ascii: "a"):
                try expect(UInt8(ascii: ":"))
                let countStr = try readUntil(UInt8(ascii: ":"))
                guard let count = Int(countStr), count >= 0, count <= bytes.count - offset else {
                    throw DecodeError.failed("无效的 PHP 数组大小")
                }
                try expect(UInt8(ascii: "{"))
                var pairs: [(Any, Any)] = []
                pairs.reserveCapacity(min(count, 1024))
                for _ in 0..<count {
                    let k = try parseValue(depth: depth + 1)
                    let v = try parseValue(depth: depth + 1)
                    pairs.append((k, v))
                }
                try expect(UInt8(ascii: "}"))

                // 连续 0..<count 整型键转为 JSON 数组
                let isSequentialArray = pairs.enumerated().allSatisfy { idx, pair in
                    (pair.0 as? Int64) == Int64(idx)
                }
                if isSequentialArray {
                    return pairs.map(\.1)
                } else {
                    var dict: [String: Any] = [:]
                    for (k, v) in pairs {
                        dict[(k as? String) ?? String(describing: k)] = v
                    }
                    return dict
                }
            case UInt8(ascii: "O"):
                try expect(UInt8(ascii: ":"))
                let className = try readQuotedByteString()
                try expect(UInt8(ascii: ":"))
                let propCountStr = try readUntil(UInt8(ascii: ":"))
                guard let count = Int(propCountStr), count >= 0, count <= bytes.count - offset else {
                    throw DecodeError.failed("无效的 PHP 对象属性数")
                }
                try expect(UInt8(ascii: "{"))
                var dict: [String: Any] = ["__class": className]
                for _ in 0..<count {
                    let k = try parseValue(depth: depth + 1)
                    let v = try parseValue(depth: depth + 1)
                    var prop = (k as? String) ?? String(describing: k)
                    if prop.hasPrefix("\0"), let lastNull = prop.lastIndex(of: "\0"), lastNull > prop.startIndex {
                        prop = String(prop[prop.index(after: lastNull)...])
                    }
                    dict[prop] = v
                }
                try expect(UInt8(ascii: "}"))
                return dict
            default:
                throw DecodeError.failed("不支持的 PHP 序列化类型 '\(UnicodeScalar(kind))'")
            }
        }

        return try parseValue(depth: 0)
    }
}
