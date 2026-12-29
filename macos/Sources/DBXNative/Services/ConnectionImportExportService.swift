import CommonCrypto
import CryptoKit
import Foundation

// MARK: - 1. ~/.ssh/config 解析器

struct SSHConfigHost: Identifiable, Hashable, Sendable {
    var id: String { alias }
    let alias: String
    let hostName: String
    let port: UInt16
    let user: String?
    let identityFile: String?
}

enum SSHConfigParser {
    static func loadDefaultHosts() -> [SSHConfigHost] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let configURL = home.appendingPathComponent(".ssh/config")
        var visited = Set<String>()
        return parseFile(at: configURL, sshDir: home.appendingPathComponent(".ssh"), visited: &visited)
    }

    static func parse(content: String) -> [SSHConfigHost] {
        var visited = Set<String>()
        let sshDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        return parseContent(content, sshDir: sshDir, visited: &visited)
    }

    private static func parseFile(at url: URL, sshDir: URL, visited: inout Set<String>) -> [SSHConfigHost] {
        let canonical = url.standardizedFileURL.path
        guard !visited.contains(canonical) else { return [] }
        visited.insert(canonical)
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return parseContent(content, sshDir: sshDir, visited: &visited)
    }

    private static func parseContent(_ content: String, sshDir: URL, visited: inout Set<String>) -> [SSHConfigHost] {
        struct Draft {
            var aliases: [String]
            var hostName: String?
            var port: UInt16?
            var user: String?
            var identityFile: String?
        }

        var results: [SSHConfigHost] = []
        var seenAliases = Set<String>()
        var current: Draft?

        func flushCurrent() {
            guard let draft = current else { return }
            for alias in draft.aliases {
                guard !alias.isEmpty,
                      !alias.contains("*"),
                      !alias.contains("?"),
                      !alias.hasPrefix("!"),
                      !seenAliases.contains(alias)
                else { continue }
                seenAliases.insert(alias)
                results.append(SSHConfigHost(
                    alias: alias,
                    hostName: draft.hostName ?? alias,
                    port: draft.port ?? 22,
                    user: draft.user,
                    identityFile: draft.identityFile
                ))
            }
            current = nil
        }

        for rawLine in content.components(separatedBy: .newlines) {
            let trimmed = stripComment(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let (key, value) = splitKeyValue(trimmed)
            let lowerKey = key.lowercased()
            guard !value.isEmpty else { continue }

            switch lowerKey {
            case "include":
                let patterns = value.split(whereSeparator: \.isWhitespace).map(String.init)
                for pattern in patterns {
                    let expandedURL: URL
                    if pattern.hasPrefix("/") {
                        expandedURL = URL(fileURLWithPath: pattern)
                    } else if pattern.hasPrefix("~/") {
                        let rel = String(pattern.dropFirst(2))
                        expandedURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(rel)
                    } else {
                        expandedURL = sshDir.appendingPathComponent(pattern)
                    }
                    if pattern.contains("*") {
                        let parent = expandedURL.deletingLastPathComponent()
                        let filePattern = expandedURL.lastPathComponent
                        if let files = try? FileManager.default.contentsOfDirectory(
                            at: parent,
                            includingPropertiesForKeys: nil,
                            options: [.skipsHiddenFiles]
                        ) {
                            for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                                if matchesSimpleGlob(file.lastPathComponent, pattern: filePattern) {
                                    for h in parseFile(at: file, sshDir: sshDir, visited: &visited) where !seenAliases.contains(h.alias) {
                                        seenAliases.insert(h.alias)
                                        results.append(h)
                                    }
                                }
                            }
                        }
                    } else {
                        for h in parseFile(at: expandedURL, sshDir: sshDir, visited: &visited) where !seenAliases.contains(h.alias) {
                            seenAliases.insert(h.alias)
                            results.append(h)
                        }
                    }
                }
            case "host":
                flushCurrent()
                let aliases = value.split(whereSeparator: \.isWhitespace).map(String.init)
                current = Draft(aliases: aliases)
            case "hostname":
                if current?.hostName == nil {
                    current?.hostName = unquote(value)
                }
            case "port":
                if current?.port == nil, let p = UInt16(unquote(value)) {
                    current?.port = p
                }
            case "user":
                if current?.user == nil {
                    current?.user = unquote(value)
                }
            case "identityfile":
                if current?.identityFile == nil {
                    current?.identityFile = unquote(value)
                }
            default:
                break
            }
        }
        flushCurrent()
        return results
    }

    private static func stripComment(_ line: String) -> String {
        var inQuotes = false
        var out = ""
        for ch in line {
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "#" && !inQuotes {
                break
            }
            out.append(ch)
        }
        return out
    }

    private static func splitKeyValue(_ line: String) -> (String, String) {
        if let eqIdx = line.firstIndex(of: "=") {
            let k = line[..<eqIdx].trimmingCharacters(in: .whitespaces)
            let v = line[line.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)
            if !k.contains(" ") && !k.contains("\t") {
                return (k, v)
            }
        }
        if let wsIdx = line.firstIndex(where: { $0 == " " || $0 == "\t" }) {
            let k = String(line[..<wsIdx])
            let v = line[wsIdx...].trimmingCharacters(in: .whitespaces)
            return (k, v)
        }
        return (line, "")
    }

    private static func unquote(_ s: String) -> String {
        if s.count >= 2 && s.hasPrefix("\"") && s.hasSuffix("\"") {
            return String(s.dropFirst().dropLast())
        }
        return s
    }

    private static func matchesSimpleGlob(_ text: String, pattern: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: pattern)
            .replacingOccurrences(of: "\\*", with: ".*")
            .replacingOccurrences(of: "\\?", with: ".")
        return text.range(of: "^\(escaped)$", options: .regularExpression) != nil
    }
}

// MARK: - 2. 加密完整备份 (.dbxbackup)

struct ConnectionSecretBundle: Codable, Sendable {
    var password: String = ""
    var sshPassword: String = ""
    var sshPassphrase: String = ""
    var redisSentinelPassword: String = ""
}

struct EncryptedConnectionBackupPayload: Codable, Sendable {
    var version: Int = 1
    var exportedAt: Date
    var groups: [ConnectionGroup]
    var profiles: [ConnectionProfile]
    var credentials: [String: ConnectionSecretBundle]
    var savedQueries: [SavedQueryItem]
    var sqlSnippets: [SQLSnippet]
    var pinnedTables: [PinnedTableEntry]
}

struct EncryptedBackupEnvelope: Codable, Sendable {
    var magic: String = "DBX-NATIVE-BACKUP"
    var version: Int = 1
    var kdf: String = "pbkdf2-hmac-sha256"
    var iterations: UInt32 = 200_000
    var saltBase64: String
    var ciphertextBase64: String
}

enum EncryptedBackupError: LocalizedError {
    case emptyPassphrase
    case invalidFormat
    case keyDerivationFailed
    case decryptionFailed

    var errorDescription: String? {
        switch self {
        case .emptyPassphrase:
            "主口令不能为空。"
        case .invalidFormat:
            "备份文件格式无效，请选择有效的 .dbxbackup 加密备份文件。"
        case .keyDerivationFailed:
            "密钥派生失败，请重试。"
        case .decryptionFailed:
            "解密失败：主口令错误或备份文件已损坏。"
        }
    }
}

enum EncryptedBackupCrypto {
    private static let defaultIterations: UInt32 = 200_000

    static func encrypt(payload: EncryptedConnectionBackupPayload, passphrase: String) throws -> Data {
        guard !passphrase.isEmpty else { throw EncryptedBackupError.emptyPassphrase }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let plaintext = try encoder.encode(payload)

        var salt = Data(count: 16)
        let status = salt.withUnsafeMutableBytes { buf in
            SecRandomCopyBytes(kSecRandomDefault, 16, buf.baseAddress!)
        }
        guard status == errSecSuccess else { throw EncryptedBackupError.keyDerivationFailed }

        let key = try deriveKey(passphrase: passphrase, salt: salt, iterations: defaultIterations)
        let sealed = try AES.GCM.seal(plaintext, using: key)
        guard let combined = sealed.combined else {
            throw EncryptedBackupError.keyDerivationFailed
        }

        let envelope = EncryptedBackupEnvelope(
            iterations: defaultIterations,
            saltBase64: salt.base64EncodedString(),
            ciphertextBase64: combined.base64EncodedString()
        )
        let envEncoder = JSONEncoder()
        envEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try envEncoder.encode(envelope)
    }

    static func decrypt(data: Data, passphrase: String) throws -> EncryptedConnectionBackupPayload {
        guard !passphrase.isEmpty else { throw EncryptedBackupError.emptyPassphrase }
        let envelope: EncryptedBackupEnvelope
        do {
            envelope = try JSONDecoder().decode(EncryptedBackupEnvelope.self, from: data)
        } catch {
            throw EncryptedBackupError.invalidFormat
        }
        guard envelope.magic == "DBX-NATIVE-BACKUP",
              let salt = Data(base64Encoded: envelope.saltBase64),
              let combined = Data(base64Encoded: envelope.ciphertextBase64)
        else {
            throw EncryptedBackupError.invalidFormat
        }

        let safeIterations = min(2_000_000, max(10_000, envelope.iterations))
        let key = try deriveKey(passphrase: passphrase, salt: salt, iterations: safeIterations)
        let plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            plaintext = try AES.GCM.open(box, using: key)
        } catch {
            throw EncryptedBackupError.decryptionFailed
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(EncryptedConnectionBackupPayload.self, from: plaintext)
    }

    private static func deriveKey(passphrase: String, salt: Data, iterations: UInt32) throws -> SymmetricKey {
        let passwordData = Data(passphrase.utf8)
        var derivedBytes = Data(count: 32)
        let result = derivedBytes.withUnsafeMutableBytes { derivedPtr in
            salt.withUnsafeBytes { saltPtr in
                passwordData.withUnsafeBytes { passPtr in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passPtr.bindMemory(to: Int8.self).baseAddress,
                        passwordData.count,
                        saltPtr.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        iterations,
                        derivedPtr.bindMemory(to: UInt8.self).baseAddress,
                        32
                    )
                }
            }
        }
        guard result == kCCSuccess else {
            throw EncryptedBackupError.keyDerivationFailed
        }
        return SymmetricKey(data: derivedBytes)
    }
}

// MARK: - 3. 第三方客户端配置导入 (TablePlus / Sequel Ace / Navicat / DBeaver)

enum ThirdPartyClientKind: String, CaseIterable, Identifiable, Sendable {
    case tablePlus = "TablePlus"
    case sequelAce = "Sequel Ace"
    case navicat = "Navicat"
    case dbeaver = "DBeaver"

    var id: String { rawValue }

    var fileHint: String {
        switch self {
        case .tablePlus:
            "Connections.plist（通常位于 ~/Library/Application Support/com.tinyapp.TablePlus/Data/）"
        case .sequelAce:
            "Favorites.plist（通常位于 ~/Library/Containers/com.sequel-ace.sequel-ace/Data/Library/Application Support/Sequel Ace/Data/）"
        case .navicat:
            "导出的 .ncx 连接文件（Navicat 菜单：文件 → 导出连接…）"
        case .dbeaver:
            "data-sources.json（通常位于 ~/Library/DBeaverData/workspace6/General/.dbeaver/）"
        }
    }

    var defaultDirectory: URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates: [String]
        switch self {
        case .tablePlus:
            candidates = [
                "Library/Application Support/com.tinyapp.TablePlus/Data",
                "Library/Application Support/com.tinyapp.TablePlus-setapp/Data",
            ]
        case .sequelAce:
            candidates = [
                "Library/Containers/com.sequel-ace.sequel-ace/Data/Library/Application Support/Sequel Ace/Data",
                "Library/Application Support/Sequel Pro/Data",
            ]
        case .navicat:
            candidates = ["Desktop", "Downloads"]
        case .dbeaver:
            candidates = [
                "Library/DBeaverData/workspace6/General/.dbeaver",
                "Library/DBeaverData/workspace6/.metadata",
            ]
        }
        for rel in candidates {
            let url = home.appendingPathComponent(rel)
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        return nil
    }
}

struct ImportedConnectionCandidate: Identifiable, Hashable, Sendable {
    let id: UUID = UUID()
    var isSelected: Bool = true
    let sourceClient: ThirdPartyClientKind
    let profile: ConnectionProfile
    let groupName: String?
}

enum ThirdPartyImportError: LocalizedError {
    case unsupportedOrEmpty(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedOrEmpty(let msg): msg
        }
    }
}

enum ThirdPartyConnectionImporter {
    static func parse(client: ThirdPartyClientKind, fileURL: URL) throws -> [ImportedConnectionCandidate] {
        let data = try Data(contentsOf: fileURL)
        let list: [ImportedConnectionCandidate]
        switch client {
        case .tablePlus:
            list = try parseTablePlus(data: data)
        case .sequelAce:
            list = try parseSequelAce(data: data)
        case .navicat:
            list = try parseNavicatNCX(data: data)
        case .dbeaver:
            list = try parseDBeaverJSON(data: data)
        }
        if list.isEmpty {
            throw ThirdPartyImportError.unsupportedOrEmpty("未在文件中识别到受支持的 MySQL / MariaDB / PostgreSQL / Redis 连接。")
        }
        return list
    }

    // MARK: TablePlus Connections.plist

    private static func parseTablePlus(data: Data) throws -> [ImportedConnectionCandidate] {
        let raw = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let entries = raw as? [[String: Any]] else {
            throw ThirdPartyImportError.unsupportedOrEmpty("无法解析 TablePlus Connections.plist。")
        }
        var out: [ImportedConnectionCandidate] = []
        for item in entries {
            let driverRaw = (item["Driver"] as? String ?? "").lowercased()
            guard let engine = mapEngine(driverRaw) else { continue }
            let name = nonEmpty(item["ConnectionName"] as? String)
                ?? nonEmpty(item["ServerAddress"] as? String)
                ?? "TablePlus \(engine.displayName)"
            let host = nonEmpty(item["ServerAddress"] as? String) ?? "127.0.0.1"
            let port = parsePort(item["ServerPort"], fallback: engine.defaultPort)
            let user = (item["User"] as? String) ?? (engine == .postgresql ? "postgres" : (engine == .redis ? "" : "root"))
            let database = (item["DatabaseName"] as? String) ?? (engine == .redis ? "0" : "")
            let useTLS = parseBool(item["UseTLS"]) || nonEmpty(item["TlsMode"] as? String)?.lowercased() == "required"
            let env = mapEnvironment(item["Enviroment"] as? String ?? item["Environment"] as? String)

            var ssh: SSHTunnelProfile?
            if parseBool(item["OverSSH"]), let sshHost = nonEmpty(item["sshAddress"] as? String) {
                ssh = SSHTunnelProfile(
                    enabled: true,
                    host: sshHost,
                    port: parsePort(item["sshPort"], fallback: 22),
                    username: nonEmpty(item["sshUser"] as? String) ?? "root",
                    privateKeyPath: (item["sshKeyPath"] as? String) ?? ""
                )
            }

            let profile = ConnectionProfile(
                name: name,
                engine: engine,
                host: host,
                port: port,
                username: user,
                database: database,
                useTLS: useTLS,
                sshTunnel: ssh,
                environment: env
            )
            let groupName = nonEmpty(item["GroupID"] as? String)
            out.append(ImportedConnectionCandidate(
                sourceClient: .tablePlus,
                profile: profile,
                groupName: groupName == nil ? "TablePlus 导入" : nil
            ))
        }
        return out
    }

    // MARK: Sequel Ace / Sequel Pro Favorites.plist

    private static func parseSequelAce(data: Data) throws -> [ImportedConnectionCandidate] {
        let raw = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let root = raw as? [String: Any] else {
            throw ThirdPartyImportError.unsupportedOrEmpty("无法解析 Sequel Ace Favorites.plist。")
        }

        var out: [ImportedConnectionCandidate] = []
        func walk(_ node: Any, folder: String?) {
            guard let dict = node as? [String: Any] else { return }
            if let children = dict["Children"] as? [Any] {
                let nextFolder = nonEmpty(dict["Name"] as? String) ?? folder
                for child in children {
                    walk(child, folder: nextFolder)
                }
                return
            }
            guard let host = nonEmpty(dict["host"] as? String) else { return }
            let name = nonEmpty(dict["name"] as? String) ?? host
            let port = parsePort(dict["port"], fallback: 3306)
            let user = (dict["user"] as? String) ?? "root"
            let database = (dict["database"] as? String) ?? ""
            let useTLS = parseBool(dict["useSSL"]) || parseBool(dict["sslEnabled"])
            let typeVal = parsePort(dict["type"], fallback: 0) // 2 = SSH in Sequel Ace
            var ssh: SSHTunnelProfile?
            if (typeVal == 2 || nonEmpty(dict["sshHost"] as? String) != nil),
               let sshHost = nonEmpty(dict["sshHost"] as? String)
            {
                ssh = SSHTunnelProfile(
                    enabled: true,
                    host: sshHost,
                    port: parsePort(dict["sshPort"], fallback: 22),
                    username: nonEmpty(dict["sshUser"] as? String) ?? "root",
                    privateKeyPath: (dict["sshKeyLocation"] as? String) ?? ""
                )
            }
            let profile = ConnectionProfile(
                name: name,
                engine: .mysql,
                host: host,
                port: port,
                username: user,
                database: database,
                useTLS: useTLS,
                sshTunnel: ssh
            )
            out.append(ImportedConnectionCandidate(
                sourceClient: .sequelAce,
                profile: profile,
                groupName: folder ?? "Sequel Ace 导入"
            ))
        }

        if let favoritesRoot = root["Favorites Root"] {
            walk(favoritesRoot, folder: nil)
        } else {
            walk(root, folder: nil)
        }
        return out
    }

    // MARK: Navicat .ncx XML

    private static func parseNavicatNCX(data: Data) throws -> [ImportedConnectionCandidate] {
        let delegate = NavicatNCXParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else {
            throw ThirdPartyImportError.unsupportedOrEmpty("无法解析 Navicat .ncx 文件。")
        }
        return delegate.candidates
    }

    private final class NavicatNCXParserDelegate: NSObject, XMLParserDelegate {
        var candidates: [ImportedConnectionCandidate] = []

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            guard elementName == "Connection" else { return }
            let connType = (attributeDict["ConnType"] ?? "MYSQL").lowercased()
            guard let engine = ThirdPartyConnectionImporter.mapEngine(connType) else { return }
            let host = ThirdPartyConnectionImporter.nonEmpty(attributeDict["Host"]) ?? "127.0.0.1"
            let name = ThirdPartyConnectionImporter.nonEmpty(attributeDict["ConnectionName"]) ?? host
            let port = ThirdPartyConnectionImporter.parsePort(attributeDict["Port"], fallback: engine.defaultPort)
            let user = attributeDict["UserName"] ?? (engine == .postgresql ? "postgres" : (engine == .redis ? "" : "root"))
            let database = attributeDict["Database"] ?? (engine == .redis ? "0" : "")
            let useTLS = ThirdPartyConnectionImporter.parseBool(attributeDict["SSL"])

            var ssh: SSHTunnelProfile?
            if ThirdPartyConnectionImporter.parseBool(attributeDict["SSH"]),
               let sshHost = ThirdPartyConnectionImporter.nonEmpty(attributeDict["SSH_Host"])
            {
                ssh = SSHTunnelProfile(
                    enabled: true,
                    host: sshHost,
                    port: ThirdPartyConnectionImporter.parsePort(attributeDict["SSH_Port"], fallback: 22),
                    username: ThirdPartyConnectionImporter.nonEmpty(attributeDict["SSH_UserName"]) ?? "root",
                    privateKeyPath: attributeDict["SSH_PrivateKey"] ?? ""
                )
            }

            let profile = ConnectionProfile(
                name: name,
                engine: engine,
                host: host,
                port: port,
                username: user,
                database: database,
                useTLS: useTLS,
                sshTunnel: ssh
            )
            candidates.append(ImportedConnectionCandidate(
                sourceClient: .navicat,
                profile: profile,
                groupName: "Navicat 导入"
            ))
        }
    }

    // MARK: DBeaver data-sources.json

    private static func parseDBeaverJSON(data: Data) throws -> [ImportedConnectionCandidate] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let connections = root["connections"] as? [String: Any]
        else {
            throw ThirdPartyImportError.unsupportedOrEmpty("无法解析 DBeaver data-sources.json。")
        }

        var out: [ImportedConnectionCandidate] = []
        for (_, rawValue) in connections {
            guard let conn = rawValue as? [String: Any] else { continue }
            let provider = (conn["provider"] as? String ?? conn["driver"] as? String ?? "").lowercased()
            guard let engine = mapEngine(provider) else { continue }
            let config = conn["configuration"] as? [String: Any] ?? [:]
            let host = nonEmpty(config["host"] as? String) ?? "127.0.0.1"
            let name = nonEmpty(conn["name"] as? String) ?? host
            let port = parsePort(config["port"], fallback: engine.defaultPort)
            let user = (config["user"] as? String) ?? (engine == .postgresql ? "postgres" : (engine == .redis ? "" : "root"))
            let database = (config["database"] as? String) ?? (engine == .redis ? "0" : "")
            let folder = nonEmpty(conn["folder"] as? String)
            let env = mapEnvironment(conn["type"] as? String)

            let handlers = config["handlers"] as? [String: Any] ?? [:]
            let sslHandler = handlers["ssl"] as? [String: Any] ?? handlers["mysql_ssl"] as? [String: Any]
            let useTLS = parseBool(sslHandler?["enabled"])

            var ssh: SSHTunnelProfile?
            if let sshHandler = handlers["ssh_tunnel"] as? [String: Any],
               parseBool(sshHandler["enabled"])
            {
                let props = sshHandler["properties"] as? [String: Any] ?? [:]
                if let sshHost = nonEmpty(props["host"] as? String) {
                    ssh = SSHTunnelProfile(
                        enabled: true,
                        host: sshHost,
                        port: parsePort(props["port"], fallback: 22),
                        username: nonEmpty(sshHandler["user"] as? String) ?? "root",
                        privateKeyPath: (props["keyPath"] as? String) ?? ""
                    )
                }
            }

            let profile = ConnectionProfile(
                name: name,
                engine: engine,
                host: host,
                port: port,
                username: user,
                database: database,
                useTLS: useTLS,
                sshTunnel: ssh,
                environment: env
            )
            out.append(ImportedConnectionCandidate(
                sourceClient: .dbeaver,
                profile: profile,
                groupName: folder ?? "DBeaver 导入"
            ))
        }
        return out.sorted { $0.profile.name.localizedCaseInsensitiveCompare($1.profile.name) == .orderedAscending }
    }

    // MARK: Helpers

    fileprivate static func mapEngine(_ raw: String) -> DatabaseEngine? {
        let s = raw.lowercased()
        if s.contains("mariadb") { return .mariadb }
        if s.contains("mysql") { return .mysql }
        if s.contains("postgres") || s.contains("pgsql") { return .postgresql }
        if s.contains("sqlite") { return .sqlite }
        if s.contains("redis") { return .redis }
        return nil
    }

    private static func mapEnvironment(_ raw: String?) -> ConnectionEnvironment {
        guard let s = raw?.lowercased() else { return .none }
        if s.contains("prod") || s.contains("live") { return .prod }
        if s.contains("stag") || s.contains("test") || s.contains("qa") || s.contains("uat") { return .staging }
        if s.contains("dev") || s.contains("local") { return .dev }
        return .none
    }

    fileprivate static func nonEmpty(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    fileprivate static func parsePort(_ raw: Any?, fallback: UInt16) -> UInt16 {
        if let n = raw as? Int, n > 0, n <= Int(UInt16.max) { return UInt16(n) }
        if let n = raw as? NSNumber, n.intValue > 0, n.intValue <= Int(UInt16.max) { return UInt16(n.intValue) }
        if let s = raw as? String, let p = UInt16(s.trimmingCharacters(in: .whitespacesAndNewlines)), p > 0 { return p }
        return fallback
    }

    fileprivate static func parseBool(_ raw: Any?) -> Bool {
        if let b = raw as? Bool { return b }
        if let n = raw as? NSNumber { return n.boolValue }
        if let s = raw as? String {
            let low = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return low == "true" || low == "1" || low == "yes"
        }
        return false
    }
}
