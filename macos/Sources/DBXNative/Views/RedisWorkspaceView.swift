import AppKit
import SwiftUI

private enum RedisDetailTab: String, CaseIterable, Identifiable {
    case detail = "键详情"
    case cli = "命令行"
    case monitor = "实时监控"
    case pubsub = "Pub/Sub"
    case memory = "内存分析"
    case lua = "Lua 脚本"
    case advancedTypes = "高级类型"
    case slowlog = "慢日志"
    case admin = "集群与配置"
    case serverInfo = "服务器信息"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .detail: "key.fill"
        case .cli: "terminal"
        case .monitor: "waveform.path.ecg"
        case .pubsub: "antenna.radiowaves.left.and.right"
        case .memory: "memorychip"
        case .lua: "scroll"
        case .advancedTypes: "square.stack.3d.up"
        case .slowlog: "clock.arrow.circlepath"
        case .admin: "server.rack"
        case .serverInfo: "gauge.with.dots.needle.67percent"
        }
    }

    static let primaryTabs: [RedisDetailTab] = [.detail, .cli, .advancedTypes]
    static let opsStreamTabs: [RedisDetailTab] = [.monitor, .pubsub, .lua]
    static let opsPerfTabs: [RedisDetailTab] = [.memory, .slowlog]
    static let opsAdminTabs: [RedisDetailTab] = [.admin, .serverInfo]

    var isOpsTab: Bool {
        !Self.primaryTabs.contains(self)
    }
}

private enum RedisStringViewFormat: String, CaseIterable, Identifiable {
    case utf8 = "UTF-8"
    case json = "JSON 视图"
    case hex = "Hex"
    case base64 = "Base64"

    var id: String { rawValue }
}

private enum RedisKeyTypeFilter: String, CaseIterable, Identifiable {
    case all = "全部 Key 类型"
    case string = "String"
    case hash = "Hash"
    case list = "List"
    case set = "Set"
    case zset = "ZSet"
    case stream = "Stream"

    var id: String { rawValue }
}

private struct RedisVisibleTreeRow: Identifiable {
    enum Kind {
        case folder(path: String, name: String, leafCount: Int, descendantKeys: [String], isExpanded: Bool)
        case key(item: RedisKeyItem, displayName: String)
    }

    let id: String
    let depth: Int
    let kind: Kind
}

private final class RedisTrieNode {
    var segment: String
    var fullPath: String
    var children: [String: RedisTrieNode] = [:]
    var items: [RedisKeyItem] = []

    init(segment: String, fullPath: String) {
        self.segment = segment
        self.fullPath = fullPath
    }

    var totalKeyCount: Int {
        items.count + children.values.reduce(0) { $0 + $1.totalKeyCount }
    }

    func collectDescendantKeys(into result: inout [String]) {
        for item in items {
            result.append(item.id)
        }
        for child in children.values {
            child.collectDescendantKeys(into: &result)
        }
    }
}

private struct RedisJSONFormattedView: View {
    let text: String
    let wordWrap: Bool
    let prettyJSON: (String) -> String?
    let highlightLine: (String) -> AttributedString

    @State private var lines: [String] = []

    var body: some View {
        Group {
            if wordWrap {
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                            HStack(alignment: .top, spacing: 10) {
                                Text("\(idx + 1)")
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 34, alignment: .trailing)
                                Text(highlightLine(line))
                                    .font(.system(size: 12.5, design: .monospaced))
                                    .multilineTextAlignment(.leading)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .padding(12)
                }
            } else {
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                            HStack(alignment: .top, spacing: 10) {
                                Text("\(idx + 1)")
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 34, alignment: .trailing)
                                Text(highlightLine(line))
                                    .font(.system(size: 12.5, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .padding(12)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .onAppear {
            lines = (prettyJSON(text) ?? text).components(separatedBy: "\n")
        }
        .onChange(of: text) { _, newValue in
            lines = (prettyJSON(newValue) ?? newValue).components(separatedBy: "\n")
        }
    }
}

/// DBX 风格 Redis 工作区：多库标签栏、冒号分组折叠键树、键详情多视图（UTF-8/JSON/Hex/Base64）、命令行与慢日志
struct RedisWorkspaceView: View {
    @Bindable var appState: AppState

    // 左侧键浏览器状态
    @State private var fuzzyMatch: Bool = false
    @State private var onlyNoExpiration: Bool = false
    @State private var keyTypeFilter: RedisKeyTypeFilter = .all
    @State private var isTreeView: Bool = true
    @State private var expandedFolders: Set<String> = []
    @State private var checkedKeys: Set<String> = []
    @State private var showBatchDeleteAlert: Bool = false
    @State private var showBatchTTLSheet: Bool = false
    @State private var batchTTLInput: String = "3600"
    @State private var serverInfoSearch: String = ""

    // 右侧工作区页签与详情视图状态
    @State private var activeRightTab: RedisDetailTab = .detail
    @State private var selectedDecoder: RedisValueDecoder = .none
    @State private var cachedDecodedResult: Result<String, Error> = .success("")
    @State private var stringViewFormat: RedisStringViewFormat = .utf8
    @State private var wordWrap: Bool = true

    // 新建键、重命名、TTL 与集合编辑状态
    @State private var newKeyName: String = ""
    @State private var newKeyType: String = "string"
    @State private var newKeyField: String = ""
    @State private var newKeyScore: String = "0"
    @State private var newKeyValue: String = ""
    @State private var newKeyTTL: String = "-1"

    @State private var memberField: String = ""
    @State private var memberValue: String = ""
    @State private var collectionJSONPreview: Bool = false

    @State private var showRenamePopover: Bool = false
    @State private var renameInput: String = ""
    @State private var showTTLPopover: Bool = false
    @State private var showDeleteKeyAlert: Bool = false
    @State private var showFlushDBAlert: Bool = false

    @State private var editingListIndex: Int64?
    @State private var editingListValue: String = ""
    @State private var cliHistoryCursor: Int? = nil
    @State private var showRawSlowlogJSON: Bool = false
    @State private var cachedFilteredKeys: [RedisKeyItem] = []
    @State private var cachedVisibleTreeRows: [RedisVisibleTreeRow] = []
    @State private var cachedTrieRoot: RedisTrieNode? = nil
    @State private var cachedParsedRedisInfo: [String: String] = [:]
    @State private var cachedParsedSlowlog: [ParsedSlowlogEntry]? = nil

    // M4 新增交互状态
    @State private var searchByValueMode: Bool = false
    @State private var valueSearchInput: String = ""
    @State private var batchTTLUseExpireAt: Bool = false
    @State private var batchExpireAtDate: Date = Date().addingTimeInterval(3600)
    @State private var pendingDeletePatternPrefix: String? = nil
    @State private var pendingRenamePrefix: String? = nil
    @State private var renamePrefixNewInput: String = ""
    @State private var showMoveKeyPopover: Bool = false
    @State private var moveTargetDBIndex: Int = 0
    @State private var showCopyKeyPopover: Bool = false
    @State private var copyTargetKeyInput: String = ""
    @State private var collectionFilterQuery: String = ""
    @State private var zsetSortDesc: Bool = false
    @State private var streamNewestFirst: Bool = false
    @State private var showStreamGroupsSheet: Bool = false
    @State private var showStreamTrimPopover: Bool = false
    @State private var streamTrimMaxLenInput: String = "1000"
    @State private var elementDecoderRequest: RedisElementDecoderRequest? = nil
    @State private var editingHashOldField: String? = nil
    @State private var editingHashNewField: String = ""
    @State private var editingHashNewValue: String = ""
    @State private var editingHashTTLField: String? = nil
    @State private var editingHashTTLInput: String = "3600"
    @State private var editingZSetOrigMember: String? = nil
    @State private var editingZSetOrigScore: String = ""
    @State private var editingZSetNewMember: String = ""
    @State private var editingZSetNewScore: String = ""
    @State private var hllAddInput: String = ""
    @State private var pendingDangerousCLICommand: String? = nil
    @State private var pendingKeySwitchTarget: RedisKeyItem? = nil

    private func requestSelectRedisKey(_ item: RedisKeyItem) {
        if hasUnsavedStringChanges, appState.selectedRedisKey?.id != item.id {
            pendingKeySwitchTarget = item
            return
        }
        Task { await appState.selectRedisKey(item) }
    }

    private var isReadOnlyRedis: Bool {
        appState.selectedProfile?.isReadOnly == true
    }

    private func isDangerousRedisCLICommand(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let parts = trimmed.split(whereSeparator: { $0.isWhitespace }).map { $0.uppercased() }
        guard let cmd = parts.first else { return false }
        if ["FLUSHDB", "FLUSHALL", "SHUTDOWN", "DEBUG", "SLAVEOF", "REPLICAOF", "FAILOVER"].contains(cmd) {
            return true
        }
        if cmd == "KEYS", parts.count >= 2, parts[1] == "*" || parts[1] == "\"*\"" || parts[1] == "'*'" {
            return true
        }
        if cmd == "CONFIG", parts.count >= 2, parts[1] == "RESETSTAT" || parts[1] == "SET" {
            return true
        }
        if appState.selectedProfile?.environment == .prod, ["DEL", "UNLINK"].contains(cmd) {
            return true
        }
        return false
    }

    private func submitRedisCLI() {
        let cmd = appState.redisCLIInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return }
        if isDangerousRedisCLICommand(cmd) {
            pendingDangerousCLICommand = cmd
            return
        }
        cliHistoryCursor = nil
        Task { await appState.runRedisCLI() }
    }

    private static let jsonBoolRegex = try? NSRegularExpression(pattern: #":\s*(\btrue\b|\bfalse\b|\bnull\b)"#)
    private static let jsonNumberRegex = try? NSRegularExpression(pattern: #":\s*(-?\d+(\.\d+)?)"#)
    private static let jsonStringRegex = try? NSRegularExpression(pattern: #"\"([^\"\\]|\\.)*\""#)
    private static let jsonKeyRegex = try? NSRegularExpression(pattern: #"^\s*(\"([^\"\\]|\\.)*\")\s*:"#)

    private var activeKeySeparator: String {
        let sep = appState.selectedProfile?.redisKeySeparator ?? ":"
        return sep.isEmpty ? ":" : sep
    }

    private func redisDBDisplayName(_ dbName: String) -> String {
        guard let aliases = appState.selectedProfile?.redisDBAliases, !aliases.isEmpty else { return dbName }
        let idxKey = dbName.replacingOccurrences(of: "db", with: "", options: [.caseInsensitive, .anchored])
        if let alias = aliases[idxKey], !alias.isEmpty {
            return "\(dbName) (\(alias))"
        }
        return dbName
    }

    private var openedDBs: [String] {
        guard let connID = appState.selectedProfileID else { return [] }
        return appState.openedRedisDatabases[connID] ?? []
    }

    private var effectiveScanPattern: String? {
        let trimmed = appState.redisPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "*" }
        if fuzzyMatch && !trimmed.contains("*") && !trimmed.contains("?") {
            return "*\(trimmed)*"
        }
        return trimmed
    }

    private var filteredKeys: [RedisKeyItem] {
        cachedFilteredKeys
    }

    private var isSearchActive: Bool {
        let trimmed = appState.redisPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != "*"
    }

    private var visibleTreeRows: [RedisVisibleTreeRow] {
        cachedVisibleTreeRows
    }

    private func rebuildKeyTreeCache() {
        let filtered = appState.redisKeys.filter { item in
            if onlyNoExpiration && item.ttl >= 0 {
                return false
            }
            if keyTypeFilter != .all && item.keyType.lowercased() != keyTypeFilter.rawValue.lowercased() {
                return false
            }
            return true
        }
        cachedFilteredKeys = filtered

        guard isTreeView else {
            cachedTrieRoot = nil
            cachedVisibleTreeRows = filtered.map {
                RedisVisibleTreeRow(id: "leaf::\($0.id)", depth: 0, kind: .key(item: $0, displayName: $0.key))
            }
            return
        }

        let sep = activeKeySeparator
        let root = RedisTrieNode(segment: "", fullPath: "")
        for item in filtered {
            let parts = item.key.components(separatedBy: sep)
            if parts.count <= 1 {
                root.items.append(item)
            } else {
                var current = root
                for segment in parts.dropLast() {
                    let nextPath = current.fullPath.isEmpty ? segment : "\(current.fullPath)\(sep)\(segment)"
                    if let existing = current.children[segment] {
                        current = existing
                    } else {
                        let created = RedisTrieNode(segment: segment, fullPath: nextPath)
                        current.children[segment] = created
                        current = created
                    }
                }
                current.items.append(item)
            }
        }
        cachedTrieRoot = root
        rebuildVisibleTreeRowsFromTrie()
    }

    private func rebuildVisibleTreeRowsFromTrie() {
        guard isTreeView, let root = cachedTrieRoot else {
            cachedVisibleTreeRows = cachedFilteredKeys.map {
                RedisVisibleTreeRow(id: "leaf::\($0.id)", depth: 0, kind: .key(item: $0, displayName: $0.key))
            }
            return
        }

        let sep = activeKeySeparator
        var output: [RedisVisibleTreeRow] = []
        func flatten(node: RedisTrieNode, depth: Int) {
            let sortedChildren = node.children.values.sorted {
                $0.segment.localizedCaseInsensitiveCompare($1.segment) == .orderedAscending
            }
            for child in sortedChildren {
                let expanded = expandedFolders.contains(child.fullPath)
                var descendants: [String] = []
                child.collectDescendantKeys(into: &descendants)
                output.append(
                    RedisVisibleTreeRow(
                        id: "folder::\(child.fullPath)",
                        depth: depth,
                        kind: .folder(
                            path: child.fullPath,
                            name: child.segment,
                            leafCount: descendants.count,
                            descendantKeys: descendants,
                            isExpanded: expanded
                        )
                    )
                )
                if expanded {
                    flatten(node: child, depth: depth + 1)
                }
            }
            let sortedItems = node.items.sorted {
                $0.key.localizedCaseInsensitiveCompare($1.key) == .orderedAscending
            }
            for item in sortedItems {
                let leafName = item.key.components(separatedBy: sep).last ?? item.key
                output.append(
                    RedisVisibleTreeRow(
                        id: "leaf::\(item.id)",
                        depth: depth,
                        kind: .key(item: item, displayName: leafName)
                    )
                )
            }
        }

        flatten(node: root, depth: 0)
        cachedVisibleTreeRows = output
    }

    private func refreshParsedRedisInfo() {
        var map: [String: String] = [:]
        for line in appState.redisServerInfoRaw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"),
                  let colon = trimmed.firstIndex(of: ":")
            else { continue }
            let k = String(trimmed[..<colon])
            let v = String(trimmed[trimmed.index(after: colon)...])
            map[k] = v
        }
        cachedParsedRedisInfo = map
    }

    private func refreshParsedSlowlog() {
        cachedParsedSlowlog = parseSlowlogEntries(from: appState.redisSlowlogText)
    }

    private var hasUnsavedStringChanges: Bool {
        guard let detail = appState.redisValueDetail else { return false }
        return appState.redisValueText != detail.valueText
    }

    var body: some View {
        Group {
            if let connID = appState.selectedProfileID,
               let currentDB = appState.selectedDatabase,
               !openedDBs.isEmpty {
                VStack(spacing: 0) {
                    dbTabBar(connectionID: connID, currentDB: currentDB)
                    Divider()

                    if let err = appState.errorMessage, !err.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                            Text(err)
                                .font(.system(size: 12))
                                .foregroundStyle(.red)
                                .textSelection(.enabled)
                                .lineLimit(2)
                            Spacer()
                            Button {
                                appState.errorMessage = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.red.opacity(0.08))
                        Divider()
                    }

                    HSplitView {
                        keyBrowserPane
                        rightWorkspacePane
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ContentUnavailableView(
                    "未打开 Redis 数据库",
                    systemImage: "cylinder",
                    description: Text("请双击左侧列表中的 Redis 数据库（如 db0）以浏览键空间。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .sheet(isPresented: $appState.showNewRedisKeySheet) {
            newRedisKeySheet
        }
        .alert("删除 Redis 键", isPresented: $showDeleteKeyAlert) {
            Button("取消", role: .cancel) {}
            Button("确认删除", role: .destructive) {
                Task { await appState.deleteSelectedRedisKey() }
            }
        } message: {
            Text("确认永久删除键「\(appState.selectedRedisKey?.key ?? "")」吗？此操作不可恢复。")
        }
        .alert("批量删除 Redis 键", isPresented: $showBatchDeleteAlert) {
            Button("取消", role: .cancel) {}
            Button("确认删除 (\(checkedKeys.count))", role: .destructive) {
                let targets = Array(checkedKeys)
                checkedKeys.removeAll()
                Task { await appState.deleteRedisKeys(targets) }
            }
        } message: {
            Text("确认永久删除已勾选的 \(checkedKeys.count) 个 Redis 键吗？此操作不可恢复。")
        }
        .sheet(isPresented: $showBatchTTLSheet) {
            VStack(spacing: 0) {
                HStack {
                    Label("批量设置 TTL（已选 \(checkedKeys.count) 个键）", systemImage: "clock.badge.checkmark")
                        .font(.title3.weight(.semibold))
                    Spacer()
                }
                .padding(18)

                Form {
                    Picker("过期方式", selection: $batchTTLUseExpireAt) {
                        Text("按秒数 (EXPIRE / PERSIST)").tag(false)
                        Text("指定到期时间 (EXPIREAT)").tag(true)
                    }
                    .pickerStyle(.segmented)

                    if batchTTLUseExpireAt {
                        DatePicker("到期时间", selection: $batchExpireAtDate, in: Date()..., displayedComponents: [.date, .hourAndMinute])
                    } else {
                        TextField("过期时间（秒，-1 表示永不过期）", text: $batchTTLInput)
                    }
                }
                .formStyle(.grouped)

                Divider()

                HStack {
                    Spacer()
                    Button("取消") {
                        showBatchTTLSheet = false
                    }
                    .keyboardShortcut(.cancelAction)
                    Button("应用") {
                        let targets = Array(checkedKeys)
                        showBatchTTLSheet = false
                        if batchTTLUseExpireAt {
                            let ts = Int64(batchExpireAtDate.timeIntervalSince1970)
                            Task { await appState.batchUpdateRedisExpireAt(keys: targets, expireAt: ts) }
                        } else {
                            guard let ttl = Int64(batchTTLInput.trimmingCharacters(in: .whitespaces)) else { return }
                            Task { await appState.batchUpdateRedisTTL(keys: targets, ttl: ttl) }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!batchTTLUseExpireAt && Int64(batchTTLInput.trimmingCharacters(in: .whitespaces)) == nil)
                }
                .padding(14)
            }
            .frame(width: 430, height: 245)
        }
        .alert(
            "当前键存在未保存的修改",
            isPresented: Binding(
                get: { pendingKeySwitchTarget != nil },
                set: { if !$0 { pendingKeySwitchTarget = nil } }
            ),
            presenting: pendingKeySwitchTarget
        ) { targetItem in
            Button("取消", role: .cancel) { pendingKeySwitchTarget = nil }
            Button("放弃修改并切换", role: .destructive) {
                pendingKeySwitchTarget = nil
                Task { await appState.selectRedisKey(targetItem) }
            }
            if !isReadOnlyRedis {
                Button("保存并切换") {
                    pendingKeySwitchTarget = nil
                    Task {
                        await appState.saveCurrentRedisString()
                        await appState.selectRedisKey(targetItem)
                    }
                }
            }
        } message: { targetItem in
            Text("键「\(appState.selectedRedisKey?.key ?? "")」的内容尚未保存，切换到「\(targetItem.key)」将丢失未保存的编辑。")
        }
        .alert(
            appState.selectedProfile?.environment == .prod ? "[PROD] 高危 Redis 命令确认" : "高危 Redis 命令确认",
            isPresented: Binding(
                get: { pendingDangerousCLICommand != nil },
                set: { if !$0 { pendingDangerousCLICommand = nil } }
            ),
            presenting: pendingDangerousCLICommand
        ) { cmd in
            Button("取消", role: .cancel) { pendingDangerousCLICommand = nil }
            Button("确认执行", role: .destructive) {
                pendingDangerousCLICommand = nil
                cliHistoryCursor = nil
                Task { await appState.runRedisCLI() }
            }
        } message: { cmd in
            let prefix = appState.selectedProfile?.environment == .prod ? "⚠️ 当前连接为生产环境 (PROD)！\n" : ""
            Text("\(prefix)即将执行高危命令：\(cmd)\n该操作可能导致数据丢失或阻塞服务，确定要继续吗？")
        }
        .alert(
            "按前缀服务端删除全部键",
            isPresented: Binding(
                get: { pendingDeletePatternPrefix != nil },
                set: { if !$0 { pendingDeletePatternPrefix = nil } }
            ),
            presenting: pendingDeletePatternPrefix
        ) { pattern in
            Button("取消", role: .cancel) { pendingDeletePatternPrefix = nil }
            Button("确认删除 \(pattern)", role: .destructive) {
                pendingDeletePatternPrefix = nil
                Task { await appState.deleteRedisKeysByPattern(pattern) }
            }
        } message: { pattern in
            Text("将在服务端通过 SCAN + DEL 批量删除匹配「\(pattern)」的全部键（包括尚未加载到前端列表的键）。此操作不可撤销。")
        }
        .sheet(isPresented: Binding(
            get: { pendingRenamePrefix != nil },
            set: { if !$0 { pendingRenamePrefix = nil } }
        )) {
            let oldPrefix = pendingRenamePrefix ?? ""
            VStack(spacing: 0) {
                HStack {
                    Label("批量重命名前缀", systemImage: "pencil.line")
                        .font(.headline)
                    Spacer()
                }
                .padding(16)
                Form {
                    LabeledContent("原前缀") {
                        Text(oldPrefix).font(.callout.monospaced())
                    }
                    TextField("新前缀", text: $renamePrefixNewInput)
                }
                .formStyle(.grouped)
                Divider()
                HStack {
                    Spacer()
                    Button("取消") { pendingRenamePrefix = nil }
                        .keyboardShortcut(.cancelAction)
                    Button("重命名已加载键") {
                        let newP = renamePrefixNewInput
                        pendingRenamePrefix = nil
                        Task { await appState.batchRenameRedisPrefix(oldPrefix: oldPrefix, newPrefix: newP, keys: appState.redisKeys) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(renamePrefixNewInput.isEmpty || renamePrefixNewInput == oldPrefix)
                }
                .padding(14)
            }
            .frame(width: 400, height: 210)
        }
        .sheet(isPresented: $showStreamGroupsSheet) {
            if let item = appState.selectedRedisKey {
                RedisStreamGroupsSheet(appState: appState, key: item.key, keyRawBase64: item.keyRawBase64)
            }
        }
        .sheet(item: $elementDecoderRequest) { req in
            RedisElementDecoderSheet(request: req)
        }
        .alert("清空当前 Redis 库", isPresented: $showFlushDBAlert) {
            Button("取消", role: .cancel) {}
            Button("确认清空 (FLUSHDB)", role: .destructive) {
                checkedKeys.removeAll()
                Task { await appState.flushCurrentRedisDB() }
            }
        } message: {
            Text("确认清空「\(appState.selectedDatabase ?? "db0")」中的所有键吗？此操作不可恢复。")
        }
        .onAppear {
            rebuildKeyTreeCache()
            refreshParsedRedisInfo()
            refreshParsedSlowlog()
        }
        .onChange(of: appState.redisKeyListRevision) { _, _ in
            rebuildKeyTreeCache()
        }
        .onChange(of: onlyNoExpiration) { _, _ in
            rebuildKeyTreeCache()
        }
        .onChange(of: keyTypeFilter) { _, _ in
            rebuildKeyTreeCache()
        }
        .onChange(of: isTreeView) { _, _ in
            rebuildKeyTreeCache()
        }
        .onChange(of: expandedFolders) { _, _ in
            rebuildVisibleTreeRowsFromTrie()
        }
        .onChange(of: appState.redisServerInfoRaw) { _, _ in
            refreshParsedRedisInfo()
        }
        .onChange(of: appState.redisSlowlogText) { _, _ in
            refreshParsedSlowlog()
        }
        .onChange(of: appState.selectedDatabase) { _, _ in
            checkedKeys.removeAll()
        }
        .onChange(of: appState.selectedProfileID) { _, _ in
            checkedKeys.removeAll()
        }
        .onChange(of: appState.selectedRedisKey?.key) { _, _ in
            selectedDecoder = .none
            autoSelectStringViewerFormat()
            refreshDecodedDisplayResult()
        }
        .onChange(of: appState.redisValueDetail?.valueText) { _, _ in
            autoSelectStringViewerFormat()
            refreshDecodedDisplayResult()
        }
        .onChange(of: appState.redisValueDetail?.rawBase64) { _, _ in
            refreshDecodedDisplayResult()
        }
        .onChange(of: appState.redisValueText) { _, _ in
            refreshDecodedDisplayResult()
        }
        .onChange(of: selectedDecoder) { _, _ in
            refreshDecodedDisplayResult()
        }
    }

    private func autoSelectStringViewerFormat() {
        guard let keyItem = appState.selectedRedisKey,
              keyItem.keyType.lowercased() == "string"
        else { return }
        if appState.redisValueDetail?.isBinary == true {
            stringViewFormat = .hex
            return
        }
        if isValidJSONString(appState.redisValueText) {
            stringViewFormat = .json
        } else {
            stringViewFormat = .utf8
        }
    }

    // MARK: - 顶部 Redis 数据库标签栏

    private func dbTabBar(connectionID: String, currentDB: String) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(openedDBs, id: \.self) { dbName in
                    let isActive = dbName == currentDB
                    HStack(spacing: 6) {
                        Button {
                            checkedKeys.removeAll()
                            Task { await appState.openRedisDatabase(connectionID: connectionID, database: dbName) }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "cylinder")
                                    .font(.caption)
                                    .foregroundStyle(isActive ? Color.accentColor : .secondary)
                                Text(redisDBDisplayName(dbName))
                                    .font(.callout.weight(isActive ? .semibold : .regular))
                                    .foregroundStyle(.primary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            checkedKeys.removeAll()
                            appState.closeRedisDatabase(connectionID: connectionID, database: dbName)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.secondary)
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("关闭 \(dbName)")
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(
                        isActive ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 6)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(isActive ? Color.accentColor.opacity(0.35) : Color.clear, lineWidth: 1)
                    )
                }
            }
            .padding(.horizontal, 12)
        }
        .frame(height: 36)
        .background(.bar)
    }

    // MARK: - 左侧键树浏览器

    private var keyBrowserPane: some View {
        VStack(spacing: 0) {
            // 顶部统计与快捷操作栏
            HStack(spacing: 10) {
                Text("已加载 \(filteredKeys.count) / 共 \(appState.redisKeys.count) 个 key")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer()

                let allVisibleChecked = !filteredKeys.isEmpty && filteredKeys.allSatisfy { checkedKeys.contains($0.id) }
                Button {
                    if allVisibleChecked {
                        for item in filteredKeys {
                            checkedKeys.remove(item.id)
                        }
                    } else {
                        for item in filteredKeys {
                            checkedKeys.insert(item.id)
                        }
                    }
                } label: {
                    Text(allVisibleChecked ? "取消全选" : "全选")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.plain)
                .disabled(filteredKeys.isEmpty)

                if !checkedKeys.isEmpty {
                    Button {
                        batchTTLInput = "3600"
                        showBatchTTLSheet = true
                    } label: {
                        Image(systemName: "clock.badge.checkmark")
                            .font(.system(size: 13))
                            .foregroundStyle(.orange)
                    }
                    .buttonStyle(.plain)
                    .disabled(isReadOnlyRedis)
                    .help(isReadOnlyRedis ? "只读连接已禁用此操作" : "批量修改已勾选 \(checkedKeys.count) 个键的 TTL")

                    Button {
                        showBatchDeleteAlert = true
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 13))
                            .foregroundStyle(isReadOnlyRedis ? Color.secondary : Color.red)
                    }
                    .buttonStyle(.plain)
                    .disabled(isReadOnlyRedis)
                    .help(isReadOnlyRedis ? "只读连接已禁用此操作" : "删除已勾选的 \(checkedKeys.count) 个键")
                }

                Button {
                    let vq = valueSearchInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    if searchByValueMode && !vq.isEmpty {
                        Task { await appState.searchRedisKeysByValue(valueQuery: vq, reset: true) }
                    } else {
                        Task { await appState.loadRedisKeys(reset: true, patternOverride: effectiveScanPattern) }
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13))
                }
                .buttonStyle(.plain)
                .help("刷新键列表")

                Button {
                    newKeyName = ""
                    newKeyType = "string"
                    newKeyField = ""
                    newKeyScore = "0"
                    newKeyValue = ""
                    newKeyTTL = "-1"
                    appState.showNewRedisKeySheet = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .medium))
                }
                .buttonStyle(.plain)
                .disabled(isReadOnlyRedis)
                .help(isReadOnlyRedis ? "只读连接已禁用此操作" : "新建键 (String / Hash / List / Set / ZSet)")

                Button(role: .destructive) {
                    showFlushDBAlert = true
                } label: {
                    Image(systemName: "trash.slash")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .disabled(isReadOnlyRedis)
                .help(isReadOnlyRedis ? "只读连接已禁用此操作" : "清空当前库 (FLUSHDB)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(.bar)

            // 搜索模式（按键名 / 按值）+ 模糊 + 仅无过期
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: searchByValueMode ? "doc.text.magnifyingglass" : "magnifyingglass")
                        .font(.system(size: 12.5))
                        .foregroundStyle(searchByValueMode ? Color.accentColor : .secondary)
                    if searchByValueMode {
                        TextField("按值内容搜索（回车扫描）…", text: $valueSearchInput)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12.5))
                            .onSubmit {
                                Task { await appState.searchRedisKeysByValue(valueQuery: valueSearchInput, reset: true) }
                            }
                        if !valueSearchInput.isEmpty {
                            Button {
                                valueSearchInput = ""
                                Task { await appState.loadRedisKeys(reset: true, patternOverride: effectiveScanPattern) }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    } else {
                        TextField("匹配模式（如 user:*）", text: $appState.redisPattern)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12.5))
                            .onSubmit {
                                Task { await appState.loadRedisKeys(reset: true, patternOverride: effectiveScanPattern) }
                            }
                        if !appState.redisPattern.isEmpty && appState.redisPattern != "*" {
                            Button {
                                appState.redisPattern = "*"
                                Task { await appState.loadRedisKeys(reset: true, patternOverride: "*") }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 9)
                .frame(height: 27)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))

                Toggle(isOn: $searchByValueMode) {
                    Text("搜值")
                        .font(.system(size: 12, weight: .medium))
                }
                .toggleStyle(.button)
                .controlSize(.regular)
                .help("切换按 Value 内容扫描搜索 Key")

                Toggle(isOn: $fuzzyMatch) {
                    Text("模糊")
                        .font(.system(size: 12, weight: .medium))
                }
                .toggleStyle(.button)
                .controlSize(.regular)

                Toggle(isOn: $onlyNoExpiration) {
                    Text("仅无过期")
                        .font(.system(size: 12, weight: .medium))
                }
                .toggleStyle(.button)
                .controlSize(.regular)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .background(.bar)

            // 类型过滤 + 树形 / 列表切换
            HStack(spacing: 8) {
                Menu {
                    Picker("", selection: $keyTypeFilter) {
                        ForEach(RedisKeyTypeFilter.allCases) { f in
                            Text(f.rawValue).tag(f)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.inline)
                } label: {
                    HStack(spacing: 4) {
                        Text(keyTypeFilter.rawValue)
                            .font(.caption.weight(.medium))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                Spacer()

                Picker("", selection: $isTreeView) {
                    Text("树形").tag(true)
                    Text("列表").tag(false)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 108)
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 7)
            .background(.bar)

            Divider()

            // 扁平化键树列表
            if visibleTreeRows.isEmpty {
                let isCursorPending = appState.redisKeys.isEmpty && appState.redisNextCursor != 0
                ContentUnavailableView(
                    isCursorPending
                        ? "当前批次未命中匹配键（游标未结束）"
                        : (appState.redisKeys.isEmpty ? "当前库暂无键" : "无匹配结果"),
                    systemImage: "key",
                    description: Text(
                        isCursorPending
                            ? "Redis SCAN 尚未扫完整个键空间，点击下方「加载更多」继续向后扫描。"
                            : (appState.redisKeys.isEmpty ? "点击右上角 + 新建键或调整扫描模式" : "尝试清除过滤条件")
                    )
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(visibleTreeRows) { row in
                            treeRowView(row)
                        }
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 6)
                }
                .background(Color(nsColor: .textBackgroundColor))
            }

            Divider()

            // 底部获取更多 / 重新扫描按钮栏
            HStack(spacing: 8) {
                Button {
                    let vq = valueSearchInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    if searchByValueMode && !vq.isEmpty {
                        Task { await appState.searchRedisKeysByValue(valueQuery: vq, reset: false) }
                    } else {
                        Task { await appState.loadRedisKeys(reset: false, patternOverride: effectiveScanPattern) }
                    }
                } label: {
                    Text(appState.redisNextCursor == 0 ? "已全部扫描" : "加载更多")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(appState.redisNextCursor == 0 || appState.isBusy)

                Button {
                    let vq = valueSearchInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    if searchByValueMode && !vq.isEmpty {
                        Task { await appState.searchRedisKeysByValue(valueQuery: vq, reset: true) }
                    } else {
                        Task { await appState.loadRedisKeys(reset: true, patternOverride: effectiveScanPattern) }
                    }
                } label: {
                    Text("重新扫描")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(appState.isBusy)
            }
            .padding(8)
            .background(.bar)
        }
        .frame(minWidth: 310, idealWidth: 370, maxWidth: 480)
    }

    @ViewBuilder
    private func treeRowView(_ row: RedisVisibleTreeRow) -> some View {
        switch row.kind {
        case .folder(let path, let name, let leafCount, let descendantKeys, let isExpanded):
            let allChecked = !descendantKeys.isEmpty && descendantKeys.allSatisfy { checkedKeys.contains($0) }
            HStack(spacing: 6) {
                Toggle("", isOn: Binding(
                    get: { allChecked },
                    set: { checked in
                        if checked {
                            checkedKeys.formUnion(descendantKeys)
                        } else {
                            checkedKeys.subtract(descendantKeys)
                        }
                    }
                ))
                .labelsHidden()
                .toggleStyle(.checkbox)
                .controlSize(.small)

                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 10)

                Image(systemName: "folder.fill")
                    .font(.callout)
                    .foregroundStyle(.yellow)

                Text(name)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text("(\(leafCount))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                Spacer()
            }
            .padding(.leading, CGFloat(row.depth) * 14 + 4)
            .padding(.trailing, 6)
            .frame(height: 26)
            .contentShape(Rectangle())
            .onTapGesture {
                if expandedFolders.contains(path) {
                    expandedFolders.remove(path)
                } else {
                    expandedFolders.insert(path)
                }
            }
            .contextMenu {
                let prefixWithSep = path + activeKeySeparator
                Button {
                    pendingRenamePrefix = prefixWithSep
                    renamePrefixNewInput = prefixWithSep
                } label: {
                    Label("批量重命名前缀「\(prefixWithSep)」…", systemImage: "pencil.line")
                }
                Button(role: .destructive) {
                    pendingDeletePatternPrefix = prefixWithSep + "*"
                } label: {
                    Label("服务端删除「\(prefixWithSep)*」全部键…", systemImage: "trash.slash")
                }
            }

        case .key(let item, let displayName):
            let isSelected = appState.selectedRedisKey?.id == item.id
            let isChecked = checkedKeys.contains(item.id)
            HStack(spacing: 6) {
                Toggle("", isOn: Binding(
                    get: { isChecked },
                    set: { checked in
                        if checked {
                            checkedKeys.insert(item.id)
                        } else {
                            checkedKeys.remove(item.id)
                        }
                    }
                ))
                .labelsHidden()
                .toggleStyle(.checkbox)
                .controlSize(.small)

                Image(systemName: "key.fill")
                    .font(.caption)
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)

                Text(displayName)
                    .font(.callout.monospaced())
                    .fontWeight(isSelected ? .semibold : .regular)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 6)

                typeBadge(item.keyType)
                ttlBadge(item.ttl)
            }
            .padding(.leading, CGFloat(row.depth) * 14 + 4)
            .padding(.trailing, 6)
            .frame(height: 26)
            .background(
                isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
                in: RoundedRectangle(cornerRadius: 5)
            )
            .contentShape(Rectangle())
            .onTapGesture {
                requestSelectRedisKey(item)
            }
        }
    }

    private func typeBadge(_ typeName: String) -> some View {
        let lower = typeName.lowercased()
        let tint: Color = switch lower {
        case "string": .green
        case "hash": .blue
        case "list": .purple
        case "set": .orange
        case "zset": .indigo
        default: .secondary
        }
        return Text(lower)
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.14), in: Capsule())
            .foregroundStyle(tint)
    }

    private func formattedTTL(_ ttl: Int64) -> String {
        guard ttl >= 0 else { return "永不过期" }
        if ttl < 60 {
            return "\(ttl)秒"
        }
        if ttl < 3600 {
            let m = ttl / 60
            let s = ttl % 60
            return s > 0 ? "\(m)分钟 \(s)秒" : "\(m)分钟"
        }
        if ttl < 86400 {
            let h = ttl / 3600
            let m = (ttl % 3600) / 60
            return m > 0 ? "\(h)小时 \(m)分钟" : "\(h)小时"
        }
        let d = ttl / 86400
        let remAfterDays = ttl % 86400
        let h = remAfterDays / 3600
        if h > 0 {
            return "\(d)天 \(h)小时"
        }
        let m = (remAfterDays % 3600) / 60
        if m > 0 {
            return "\(d)天 \(m)分钟"
        }
        return "\(d)天"
    }

    private func ttlBadge(_ ttl: Int64) -> some View {
        let isPersistent = ttl < 0
        let isExpiringSoon = ttl >= 0 && ttl < 600
        let label = formattedTTL(ttl)
        let fg: Color = isPersistent ? .orange : (isExpiringSoon ? .red : .secondary)
        let bg: Color = isPersistent
            ? Color.orange.opacity(0.13)
            : (isExpiringSoon ? Color.red.opacity(0.08) : Color.secondary.opacity(0.08))
        let border: Color = isPersistent
            ? Color.orange.opacity(0.28)
            : (isExpiringSoon ? Color.red.opacity(0.45) : Color.primary.opacity(0.12))
        return Text(label)
            .font(.system(size: 10.5, weight: .medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(bg, in: Capsule())
            .overlay(Capsule().stroke(border, lineWidth: 0.75))
            .foregroundStyle(fg)
    }

    // MARK: - 右侧多模式工作区（键详情 / 命令行 / 慢日志）

    private func selectRedisRightTab(_ tab: RedisDetailTab) {
        activeRightTab = tab
        if tab == .slowlog {
            Task { await appState.loadRedisSlowlog() }
        } else if tab == .serverInfo {
            Task { await appState.loadRedisServerInfo() }
        }
    }

    private var rightWorkspacePane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    ForEach(RedisDetailTab.primaryTabs) { tab in
                        let isSelected = activeRightTab == tab
                        Button {
                            selectRedisRightTab(tab)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: tab.systemImage)
                                    .font(.system(size: 11.5))
                                Text(tab.rawValue)
                                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                            }
                            .padding(.horizontal, 9)
                            .frame(height: 24)
                            .background(
                                isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 6))
                            .foregroundStyle(isSelected ? Color.accentColor : .primary)
                        }
                        .buttonStyle(.plain)
                    }

                    Divider()
                        .frame(height: 14)
                        .padding(.horizontal, 2)

                    Menu {
                        Section("实时流与脚本") {
                            ForEach(RedisDetailTab.opsStreamTabs) { tab in
                                Button {
                                    selectRedisRightTab(tab)
                                } label: {
                                    HStack {
                                        Label(tab.rawValue, systemImage: tab.systemImage)
                                        if activeRightTab == tab {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }

                        Section("性能与诊断") {
                            ForEach(RedisDetailTab.opsPerfTabs) { tab in
                                Button {
                                    selectRedisRightTab(tab)
                                } label: {
                                    HStack {
                                        Label(tab.rawValue, systemImage: tab.systemImage)
                                        if activeRightTab == tab {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }

                        Section("服务器与集群") {
                            ForEach(RedisDetailTab.opsAdminTabs) { tab in
                                Button {
                                    selectRedisRightTab(tab)
                                } label: {
                                    HStack {
                                        Label(tab.rawValue, systemImage: tab.systemImage)
                                        if activeRightTab == tab {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: activeRightTab.isOpsTab ? activeRightTab.systemImage : "wrench.and.screwdriver")
                                .font(.system(size: 11))
                            Text(activeRightTab.isOpsTab ? activeRightTab.rawValue : "运维与诊断")
                                .font(.system(size: 11.5, weight: activeRightTab.isOpsTab ? .semibold : .regular))
                        }
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                        .background(
                            activeRightTab.isOpsTab ? Color.accentColor.opacity(0.14) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 6))
                        .foregroundStyle(activeRightTab.isOpsTab ? Color.accentColor : .primary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("实时监控、Pub/Sub、Lua 脚本、内存分析、慢日志与服务器信息")
                }

                Spacer(minLength: 4)

                if let profile = appState.activeProfile,
                   profile.environment != .none || profile.isReadOnly {
                    ConnectionEnvironmentBadgesView(profile: profile)
                }

                Menu {
                    Button {
                        Task { await appState.exportRedisKeysJSON() }
                    } label: {
                        Label("导出当前已加载 Keys (JSON)…", systemImage: "square.and.arrow.up")
                    }
                    Button {
                        Task { await appState.importRedisKeysJSON() }
                    } label: {
                        Label("从 JSON 批量导入 Keys…", systemImage: "square.and.arrow.down")
                    }
                } label: {
                    Label("导入/导出", systemImage: "arrow.up.arrow.down.circle")
                        .font(.system(size: 11))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("批量导入或导出当前库 Redis 键 (JSON)")
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(.bar)

            Divider()

            switch activeRightTab {
            case .detail:
                keyDetailPane
            case .cli:
                cliPane
            case .monitor:
                RedisMonitorView(appState: appState)
            case .pubsub:
                RedisPubSubView(appState: appState)
            case .memory:
                RedisMemoryAnalysisView(appState: appState) { jumpedKey in
                    activeRightTab = .detail
                    Task { await appState.selectRedisKey(jumpedKey) }
                }
            case .lua:
                RedisLuaScriptView(appState: appState)
            case .advancedTypes:
                RedisAdvancedTypesView(appState: appState)
            case .slowlog:
                slowlogPane
            case .admin:
                RedisClusterAndAdminView(appState: appState)
            case .serverInfo:
                serverInfoPane
            }
        }
        .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Redis 服务器信息仪表盘

    private var serverInfoPane: some View {
        let info = cachedParsedRedisInfo
        let hits = Double(info["keyspace_hits"] ?? "0") ?? 0
        let misses = Double(info["keyspace_misses"] ?? "0") ?? 0
        let hitRate = (hits + misses) > 0 ? String(format: "%.1f%%", (hits / (hits + misses)) * 100.0) : "—"
        let uptimeDays = info["uptime_in_days"].map { "\($0) 天" } ?? "—"

        let filteredLines: [String] = {
            let q = serverInfoSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let all = appState.redisServerInfoRaw.components(separatedBy: .newlines)
            guard !q.isEmpty else { return all }
            return all.filter { $0.lowercased().contains(q) }
        }()

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Redis 服务器状态 (INFO)")
                    .font(.callout.weight(.semibold))
                Spacer()
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("过滤指标…", text: $serverInfoSearch)
                        .textFieldStyle(.plain)
                        .font(.caption)
                }
                .padding(.horizontal, 8)
                .frame(width: 170, height: 24)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))

                Button {
                    Task { await appState.loadRedisServerInfo() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                redisMetricCard(title: "Redis 版本", value: info["redis_version"] ?? "—", icon: "server.rack", tint: .blue)
                redisMetricCard(title: "运行时长", value: uptimeDays, icon: "clock", tint: .green)
                redisMetricCard(title: "已连接客户端", value: info["connected_clients"] ?? "—", icon: "person.2", tint: .indigo)
                redisMetricCard(title: "已用内存 / 峰值", value: "\(info["used_memory_human"] ?? "—") / \(info["used_memory_peak_human"] ?? "—")", icon: "memorychip", tint: .orange)
                redisMetricCard(title: "缓存命中率", value: hitRate, icon: "target", tint: .teal)
                redisMetricCard(title: "实时 QPS", value: info["instantaneous_ops_per_sec"].map { "\($0) ops/s" } ?? "—", icon: "bolt.fill", tint: .purple)
            }
            .padding(12)

            Divider()

            ScrollView {
                Text(filteredLines.joined(separator: "\n"))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func redisMetricCard(title: String, value: String, icon: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.caption)
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .font(.system(size: 14, weight: .semibold).monospacedDigit())
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.16), lineWidth: 1))
    }

    // MARK: - 键详情标签页

    private var keyDetailPane: some View {
        Group {
            if let keyItem = appState.selectedRedisKey {
                let kind = keyItem.keyType.lowercased()
                VStack(spacing: 0) {
                    // 键名 + 快捷动作按钮栏
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Text(keyItem.key)
                                .font(.headline.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)

                            Spacer()

                            Button {
                                Task { await appState.selectRedisKey(keyItem) }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 12))
                                    .frame(width: 16, height: 16)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help("刷新键值")
                            .accessibilityLabel("刷新键值")

                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(keyItem.key, forType: .string)
                                appState.statusMessage = "已复制键名 \(keyItem.key)"
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .font(.system(size: 12))
                                    .frame(width: 16, height: 16)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help("复制键名")
                            .accessibilityLabel("复制键名")

                            Button {
                                renameInput = keyItem.key
                                showRenamePopover = true
                            } label: {
                                Image(systemName: "pencil")
                                    .font(.system(size: 12))
                                    .frame(width: 16, height: 16)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isReadOnlyRedis)
                            .help(isReadOnlyRedis ? "只读连接已禁用重命名键" : "重命名键")
                            .accessibilityLabel("重命名键")
                            .popover(isPresented: $showRenamePopover, arrowEdge: .bottom) {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("重命名键")
                                        .font(.caption.weight(.semibold))
                                    TextField("新键名", text: $renameInput)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 240)
                                        .onSubmit {
                                            let target = renameInput.trimmingCharacters(in: .whitespaces)
                                            guard !target.isEmpty else { return }
                                            showRenamePopover = false
                                            Task { await appState.renameSelectedRedisKey(to: target) }
                                        }
                                    HStack {
                                        Spacer()
                                        Button("取消") { showRenamePopover = false }
                                        Button("确认") {
                                            let target = renameInput
                                            showRenamePopover = false
                                            Task { await appState.renameSelectedRedisKey(to: target) }
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .disabled(renameInput.trimmingCharacters(in: .whitespaces).isEmpty)
                                    }
                                }
                                .padding(12)
                            }

                            Button(role: .destructive) {
                                showDeleteKeyAlert = true
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 12))
                                    .frame(width: 16, height: 16)
                                    .foregroundStyle(isReadOnlyRedis ? Color.secondary : Color.red)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isReadOnlyRedis)
                            .help(isReadOnlyRedis ? "只读连接已禁用删除键" : "删除键")
                            .accessibilityLabel("删除键")
                        }

                        // 类型 + 大小 + 可点击 TTL 徽标 + 复制/移动操作（统一 24pt 高度）
                        HStack(spacing: 8) {
                            Text(keyItem.keyType.uppercased())
                                .font(.system(size: 11, weight: .bold))
                                .padding(.horizontal, 9)
                                .frame(height: 24)
                                .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                                .foregroundStyle(.green)

                            if appState.redisValueDetail?.isBinary == true {
                                Text("二进制 (只读保护)")
                                    .font(.system(size: 11, weight: .bold))
                                    .padding(.horizontal, 9)
                                    .frame(height: 24)
                                    .background(Color.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 6))
                                    .foregroundStyle(.orange)
                            }

                            let byteSize: Int = {
                                if let tb = appState.redisValueDetail?.totalBytes {
                                    return Int(clamping: tb)
                                }
                                if let detail = appState.redisValueDetail,
                                   detail.isBinary,
                                   let b64 = detail.rawBase64,
                                   let raw = RedisValueDecoder.decodeStrictBase64(b64) {
                                    return raw.count
                                }
                                return appState.redisValueText.utf8.count
                            }()
                            Text("大小: \(formattedByteCount(byteSize))")
                                .font(.system(size: 11.5).monospacedDigit())
                                .padding(.horizontal, 9)
                                .frame(height: 24)
                                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                                .foregroundStyle(.secondary)

                            Button {
                                showTTLPopover = true
                            } label: {
                                HStack(spacing: 4) {
                                    Text(keyItem.ttl < 0 ? "永不过期" : "TTL: \(formattedTTL(keyItem.ttl))")
                                    Image(systemName: "pencil")
                                        .font(.system(size: 9.5))
                                }
                                .font(.system(size: 11.5).monospacedDigit())
                                .padding(.horizontal, 9)
                                .frame(height: 24)
                                .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(RoundedRectangle(cornerRadius: 6))
                                .foregroundStyle(.orange)
                            }
                            .buttonStyle(.plain)
                            .disabled(isReadOnlyRedis)
                            .help(isReadOnlyRedis ? "只读连接已禁用修改 TTL" : "点击修改过期时间 (TTL)")
                            .popover(isPresented: $showTTLPopover, arrowEdge: .bottom) {
                                let parsedTTL = Int64(appState.redisTTLInput.trimmingCharacters(in: .whitespaces))
                                let isValidTTL = parsedTTL != nil && (parsedTTL ?? -2) >= -1
                                VStack(alignment: .leading, spacing: 10) {
                                    Text("设置过期时间 TTL（秒，-1 为永不过期）")
                                        .font(.caption.weight(.semibold))
                                    TextField("-1", text: $appState.redisTTLInput)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 260)
                                        .onSubmit {
                                            guard isValidTTL else { return }
                                            showTTLPopover = false
                                            Task { await appState.updateCurrentRedisTTL() }
                                        }
                                    HStack(spacing: 6) {
                                        ForEach([("1 分钟", "60"), ("1 小时", "3600"), ("1 天", "86400"), ("永不过期", "-1")], id: \.0) { label, val in
                                            Button {
                                                appState.redisTTLInput = val
                                            } label: {
                                                Text(label)
                                                    .frame(maxWidth: .infinity)
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                        }
                                    }
                                    .frame(width: 260)
                                    HStack {
                                        Spacer()
                                        Button("取消") { showTTLPopover = false }
                                        Button("更新 TTL") {
                                            showTTLPopover = false
                                            Task { await appState.updateCurrentRedisTTL() }
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .disabled(!isValidTTL)
                                    }
                                }
                                .padding(14)
                            }

                            Button {
                                copyTargetKeyInput = keyItem.key + "_copy"
                                showCopyKeyPopover = true
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "plus.square.on.square")
                                        .font(.system(size: 11))
                                    Text("复制 Key")
                                        .font(.system(size: 11.5, weight: .medium))
                                }
                                .padding(.horizontal, 9)
                                .frame(height: 24)
                                .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(RoundedRectangle(cornerRadius: 6))
                                .foregroundStyle(isReadOnlyRedis ? Color.secondary : Color.primary)
                            }
                            .buttonStyle(.plain)
                            .disabled(isReadOnlyRedis)
                            .help(isReadOnlyRedis ? "只读连接已禁用复制 Key" : "复制为新 Key (COPY)")
                            .popover(isPresented: $showCopyKeyPopover, arrowEdge: .bottom) {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("复制键 (COPY)")
                                        .font(.caption.weight(.semibold))
                                    TextField("目标键名", text: $copyTargetKeyInput)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 240)
                                        .onSubmit {
                                            let dst = copyTargetKeyInput.trimmingCharacters(in: .whitespaces)
                                            guard !dst.isEmpty else { return }
                                            showCopyKeyPopover = false
                                            Task { await appState.copyCurrentRedisKey(to: dst) }
                                        }
                                    HStack {
                                        Spacer()
                                        Button("取消") { showCopyKeyPopover = false }
                                        Button("复制") {
                                            let dst = copyTargetKeyInput
                                            showCopyKeyPopover = false
                                            Task { await appState.copyCurrentRedisKey(to: dst) }
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .disabled(copyTargetKeyInput.trimmingCharacters(in: .whitespaces).isEmpty)
                                    }
                                }
                                .padding(12)
                            }

                            if appState.selectedProfile?.redisMode != .cluster {
                                Button {
                                    moveTargetDBIndex = Int(appState.currentRedisDBIndex == 0 ? 1 : 0)
                                    showMoveKeyPopover = true
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "arrow.right.doc.on.clipboard")
                                            .font(.system(size: 11))
                                        Text("移动库")
                                            .font(.system(size: 11.5, weight: .medium))
                                    }
                                    .padding(.horizontal, 9)
                                    .frame(height: 24)
                                    .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
                                    .contentShape(RoundedRectangle(cornerRadius: 6))
                                    .foregroundStyle(isReadOnlyRedis ? Color.secondary : Color.primary)
                                }
                                .buttonStyle(.plain)
                                .disabled(isReadOnlyRedis)
                                .help(isReadOnlyRedis ? "只读连接已禁用移动库" : "移动键到其它数据库 (MOVE)")
                                .popover(isPresented: $showMoveKeyPopover, arrowEdge: .bottom) {
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text("移动键到其它数据库 (MOVE)")
                                            .font(.caption.weight(.semibold))
                                        Picker("目标库", selection: $moveTargetDBIndex) {
                                            ForEach(0..<16, id: \.self) { i in
                                                Text(redisDBDisplayName("db\(i)")).tag(i)
                                            }
                                        }
                                        .frame(width: 200)
                                        HStack {
                                            Spacer()
                                            Button("取消") { showMoveKeyPopover = false }
                                            Button("移动") {
                                                let target = moveTargetDBIndex
                                                showMoveKeyPopover = false
                                                Task { await appState.moveCurrentRedisKey(toDB: target) }
                                            }
                                            .buttonStyle(.borderedProminent)
                                        }
                                    }
                                    .padding(12)
                                }
                            }

                            Spacer()
                        }
                    }
                    .padding(14)

                    Divider()

                    if kind == "string" || kind == "rejson-rl" || kind == "json" || kind == "bitmap" {
                        stringDetailContent
                    } else if kind == "hyperloglog" {
                        hyperLogLogDetailContent
                    } else {
                        collectionDetailContent(kind: kind)
                    }
                }
                .background(Color(nsColor: .windowBackgroundColor))
            } else {
                ContentUnavailableView("请选择一个 Redis 键", systemImage: "key")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func decoderInput(for decoder: RedisValueDecoder) -> String {
        switch decoder {
        case .gzip, .zlib, .deflate, .protobuf, .msgpack:
            if appState.redisValueDetail?.isBinary == true,
               let rawB64 = appState.redisValueDetail?.rawBase64,
               !rawB64.isEmpty {
                return rawB64
            }
            return appState.redisValueText
        case .none, .base64, .url, .unicode, .phpSerialize:
            return appState.redisValueText
        }
    }

    private func refreshDecodedDisplayResult() {
        if selectedDecoder == .none {
            cachedDecodedResult = .success(appState.redisValueText)
        } else {
            cachedDecodedResult = selectedDecoder.decode(decoderInput(for: selectedDecoder))
        }
    }

    private var decodedDisplayResult: Result<String, Error> {
        selectedDecoder == .none ? .success(appState.redisValueText) : cachedDecodedResult
    }

    private var stringDetailContent: some View {
        VStack(spacing: 0) {
            // 解码栏 + 自动换行开关
            HStack(spacing: 8) {
                Text("解码")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(RedisValueDecoder.allCases) { decoder in
                            let isSelected = selectedDecoder == decoder
                            Button {
                                selectedDecoder = decoder
                                refreshDecodedDisplayResult()
                                if decoder == .none {
                                    autoSelectStringViewerFormat()
                                } else if case .success(let decoded) = cachedDecodedResult,
                                          isValidJSONString(decoded) {
                                    stringViewFormat = .json
                                } else if stringViewFormat != .hex && stringViewFormat != .base64 {
                                    stringViewFormat = .utf8
                                }
                            } label: {
                                Text(decoder.rawValue)
                                    .font(.caption.weight(isSelected ? .semibold : .regular))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 5)
                                    )
                                    .foregroundStyle(isSelected ? Color.accentColor : .primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Toggle("自动换行", isOn: $wordWrap)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.caption)
                    .fixedSize()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(.bar)

            Divider()

            // 视图模式切换
            HStack(spacing: 8) {
                Text("视图")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ForEach(RedisStringViewFormat.allCases) { format in
                    let isSelected = stringViewFormat == format
                    Button {
                        stringViewFormat = format
                    } label: {
                        Text(format.rawValue)
                            .font(.caption.weight(isSelected ? .semibold : .regular))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 5)
                            )
                            .foregroundStyle(isSelected ? Color.accentColor : .primary)
                    }
                    .buttonStyle(.plain)
                }

                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(.bar)

            Divider()

            // 内容查看 / 编辑区
            Group {
                if selectedDecoder != .none {
                    switch decodedDisplayResult {
                    case .failure(let err):
                        ContentUnavailableView(
                            "\(selectedDecoder.rawValue) 解码失败",
                            systemImage: "exclamationmark.triangle",
                            description: Text(err.localizedDescription)
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(nsColor: .textBackgroundColor))

                    case .success(let decodedText):
                        switch stringViewFormat {
                        case .utf8:
                            ScrollView(wordWrap ? [.vertical] : [.vertical, .horizontal]) {
                                Text(decodedText)
                                    .font(.system(size: 12.5, design: .monospaced))
                                    .multilineTextAlignment(.leading)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: !wordWrap, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .topLeading)
                                    .padding(12)
                            }
                            .background(Color(nsColor: .textBackgroundColor))

                        case .json:
                            jsonFormattedViewer(text: decodedText)

                        case .hex:
                            ScrollView([.vertical, .horizontal]) {
                                Text(hexDump(of: decodedText))
                                    .font(.system(size: 12, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .topLeading)
                                    .padding(12)
                            }
                            .background(Color(nsColor: .textBackgroundColor))

                        case .base64:
                            ScrollView(.vertical) {
                                Text(decodedBase64Text(from: decodedText))
                                    .font(.system(size: 12.5, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .topLeading)
                                    .padding(12)
                            }
                            .background(Color(nsColor: .textBackgroundColor))
                        }
                    }
                } else {
                    let isBinary = appState.redisValueDetail?.isBinary == true
                    switch stringViewFormat {
                    case .utf8:
                        if isBinary {
                            ScrollView(wordWrap ? [.vertical] : [.vertical, .horizontal]) {
                                Text(appState.redisValueText)
                                    .font(.system(size: 12.5, design: .monospaced))
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: !wordWrap, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .topLeading)
                                    .padding(12)
                            }
                            .background(Color(nsColor: .textBackgroundColor))
                        } else {
                            TextEditor(text: $appState.redisValueText)
                                .font(.system(size: 12.5, design: .monospaced))
                                .scrollContentBackground(.hidden)
                                .padding(8)
                                .background(Color(nsColor: .textBackgroundColor))
                        }

                    case .json:
                        jsonFormattedViewer(text: appState.redisValueText)

                    case .hex:
                        ScrollView([.vertical, .horizontal]) {
                            let hexText: String = {
                                if let detail = appState.redisValueDetail,
                                   detail.isBinary,
                                   let raw = RedisValueDecoder.decodeStrictBase64(detail.rawBase64 ?? appState.redisValueText) {
                                    return hexDump(of: raw)
                                }
                                return hexDump(of: appState.redisValueText)
                            }()
                            Text(hexText)
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                                .padding(12)
                        }
                        .background(Color(nsColor: .textBackgroundColor))

                    case .base64:
                        ScrollView(.vertical) {
                            Text(decodedBase64Text(from: appState.redisValueDetail?.rawBase64 ?? appState.redisValueText))
                                .font(.system(size: 12.5, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                                .padding(12)
                        }
                        .background(Color(nsColor: .textBackgroundColor))
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            // 底部格式化 / 放弃 / 保存栏
            HStack(spacing: 10) {
                let isBinaryKey = appState.redisValueDetail?.isBinary == true
                let isTruncatedKey = appState.redisValueDetail?.truncated == true
                if selectedDecoder == .none {
                    Button("格式化 JSON") {
                        appState.formatRedisValueJSON()
                        if stringViewFormat != .utf8 {
                            stringViewFormat = .utf8
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBinaryKey || isTruncatedKey)

                    if stringViewFormat != .utf8 {
                        Button(isBinaryKey ? "查看 Base64 原文" : "切换为文本编辑") {
                            stringViewFormat = .utf8
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                } else {
                    Button(isBinaryKey ? "返回原始 Hex 视图" : "返回原始值编辑") {
                        selectedDecoder = .none
                        stringViewFormat = isBinaryKey ? .hex : .utf8
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if isTruncatedKey {
                    let totalLabel: String = {
                        if let bytes = appState.redisValueDetail?.totalBytes {
                            return ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .binary)
                        }
                        return ">64 KB"
                    }()
                    Label("仅预览前 64 KB（共 \(totalLabel)）", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                    Button("加载完整值") {
                        Task { await appState.loadFullRedisRawValue() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button("下载原文件…") {
                        Task { await appState.downloadCurrentRedisRawValue() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Spacer()

                Button("放弃") {
                    if let original = appState.redisValueDetail?.valueText {
                        appState.redisValueText = original
                    }
                }
                .buttonStyle(.bordered)
                .disabled(!hasUnsavedStringChanges || isBinaryKey || isTruncatedKey)

                Button {
                    Task { await appState.saveCurrentRedisString() }
                } label: {
                    Label("保存", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("s", modifiers: .command)
                .disabled(isReadOnlyRedis || !hasUnsavedStringChanges || isBinaryKey || isTruncatedKey)
                .help(isReadOnlyRedis ? "只读连接已禁用保存修改" : "保存当前键值修改")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    private var hyperLogLogDetailContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("HyperLogLog 基数估算 (PFCOUNT)") {
                VStack(alignment: .leading, spacing: 8) {
                    Text(appState.redisValueDetail?.totalCount.map { "\($0)" } ?? appState.redisValueText)
                        .font(.system(size: 28, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                    Text("HyperLogLog 为概率基数数据结构，支持通过 PFADD 追加元素，不支持直接查看原始元素明细。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
            HStack(spacing: 8) {
                TextField("输入要追加的元素（空格或逗号分隔，PFADD）…", text: $hllAddInput)
                    .textFieldStyle(.roundedBorder)
                Button("PFADD 追加") {
                    let raw = hllAddInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !raw.isEmpty, let item = appState.selectedRedisKey, let connID = appState.selectedProfileID else { return }
                    let elements = raw.split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init).filter { !$0.isEmpty }
                    guard !elements.isEmpty else { return }
                    hllAddInput = ""
                    Task {
                        let escapeArg: (String) -> String = { s in
                            s.replacingOccurrences(of: "\\", with: "\\\\")
                             .replacingOccurrences(of: "\"", with: "\\\"")
                        }
                        let escKey = escapeArg(item.key)
                        let args = elements.map { "\"\(escapeArg($0))\"" }.joined(separator: " ")
                        do {
                            _ = try await appState.backend.executeRedisCommand(connectionId: connID, dbIndex: appState.currentRedisDBIndex, command: "PFADD \"\(escKey)\" \(args)")
                            await appState.selectRedisKey(item)
                        } catch {
                            appState.errorMessage = appState.formatError(error)
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(hllAddInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || appState.selectedProfile?.isReadOnly == true)
            }
            Spacer()
        }
        .padding(16)
    }

    private func jsonFormattedViewer(text: String) -> some View {
        RedisJSONFormattedView(
            text: text,
            wordWrap: wordWrap,
            prettyJSON: prettyJSONString,
            highlightLine: highlightJSONLine
        )
    }

    private func collectionDetailContent(kind: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                collectionAddBar(kind: kind)
                if let detail = appState.redisValueDetail, detail.truncated {
                    if let total = detail.totalCount {
                        Text("已加载 \(detail.entries.count) / 共 \(total) 条")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.orange)
                    }
                    if kind == "stream", detail.streamNextCursor != nil {
                        Button("加载更多") {
                            Task { await appState.loadMoreRedisStream(newestFirst: streamNewestFirst, reset: false) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else if detail.nextCursor != nil {
                        Button("加载更多") {
                            Task {
                                await appState.loadMoreRedisCollection(
                                    filterQuery: collectionFilterQuery,
                                    sortDirection: kind == "zset" ? (zsetSortDesc ? "desc" : "asc") : nil,
                                    reset: false
                                )
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                Toggle("JSON 视图", isOn: $collectionJSONPreview)
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)

            // 集合内搜索 / ZSet 排序 / Stream 消费者组与裁剪工具条
            HStack(spacing: 8) {
                if kind == "hash" || kind == "list" || kind == "set" || kind == "zset" {
                    HStack(spacing: 4) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("集合内过滤（回车执行服务端筛选）…", text: $collectionFilterQuery)
                            .textFieldStyle(.plain)
                            .font(.caption)
                            .onSubmit {
                                Task {
                                    await appState.loadMoreRedisCollection(
                                        filterQuery: collectionFilterQuery,
                                        sortDirection: kind == "zset" ? (zsetSortDesc ? "desc" : "asc") : nil,
                                        reset: true
                                    )
                                }
                            }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))
                    .frame(maxWidth: 260)

                    if kind == "zset" {
                        Button {
                            zsetSortDesc.toggle()
                            Task {
                                await appState.loadMoreRedisCollection(
                                    filterQuery: collectionFilterQuery,
                                    sortDirection: zsetSortDesc ? "desc" : "asc",
                                    reset: true
                                )
                            }
                        } label: {
                            Label(zsetSortDesc ? "分值降序" : "分值升序", systemImage: zsetSortDesc ? "arrow.down" : "arrow.up")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                } else if kind == "stream" {
                    Button {
                        streamNewestFirst.toggle()
                        Task { await appState.loadMoreRedisStream(newestFirst: streamNewestFirst, reset: true) }
                    } label: {
                        Label(streamNewestFirst ? "最新优先 (XREVRANGE)" : "最旧优先 (XRANGE)", systemImage: "arrow.up.arrow.down")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        showStreamGroupsSheet = true
                    } label: {
                        Label("消费者组 / Pending", systemImage: "person.3.sequence.fill")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        showStreamTrimPopover = true
                    } label: {
                        Label("裁剪 (XTRIM)", systemImage: "scissors")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .popover(isPresented: $showStreamTrimPopover, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("XTRIM MAXLEN ~（保留最新 N 条）")
                                .font(.caption.weight(.semibold))
                            TextField("最大条数（如 1000）", text: $streamTrimMaxLenInput)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 180)
                            HStack {
                                Spacer()
                                Button("取消") { showStreamTrimPopover = false }
                                Button("执行裁剪", role: .destructive) {
                                    guard let n = UInt64(streamTrimMaxLenInput.trimmingCharacters(in: .whitespaces)) else { return }
                                    showStreamTrimPopover = false
                                    Task { await appState.trimRedisStream(maxLen: n, approximate: true) }
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(UInt64(streamTrimMaxLenInput.trimmingCharacters(in: .whitespaces)) == nil)
                            }
                        }
                        .padding(12)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 14)

            Divider()

            if !collectionJSONPreview {
                structuredCollectionEditor(kind: kind)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 14)
            } else {
                ScrollView([.vertical, .horizontal]) {
                    Text(appState.redisValueText)
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .padding(12)
                }
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .padding(14)
            }
        }
    }

    private func collectionAddBar(kind: String) -> some View {
        HStack(spacing: 8) {
            if kind == "hash" || kind == "zset" || kind == "stream" {
                TextField(
                    kind == "hash" ? "字段名 (Field)" : (kind == "zset" ? "分值 (Score)" : "消息 ID（默认 *）"),
                    text: $memberField
                )
                .textFieldStyle(.roundedBorder)
                .frame(width: 150)
            }
            TextField(
                kind == "hash" ? "字段值 (Value)" : (kind == "stream" ? "字段 JSON（如 {\"event\":\"login\",\"uid\":\"1\"}）" : "新增成员值 (Value)"),
                text: $memberValue
            )
            .textFieldStyle(.roundedBorder)
            if kind == "list" {
                Button("LPUSH") {
                    let v = memberValue
                    memberValue = ""
                    Task { await appState.pushRedisListItem(value: v, pushLeft: true) }
                }
                .buttonStyle(.bordered)
                .disabled(memberValue.isEmpty)
                .help("从列表左侧（头部）推入元素")

                Button("RPUSH") {
                    let v = memberValue
                    memberValue = ""
                    Task { await appState.pushRedisListItem(value: v, pushLeft: false) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(memberValue.isEmpty)
                .help("从列表右侧（尾部）追加元素")
            } else {
                Button("新增") {
                    let f = memberField
                    let v = memberValue
                    memberField = ""
                    memberValue = ""
                    Task {
                        switch kind {
                        case "hash":
                            await appState.setRedisHashField(field: f, value: v)
                        case "set":
                            await appState.addRedisSetMember(member: v)
                        case "zset":
                            await appState.addRedisZSetMember(member: v, score: Double(f) ?? 0)
                        case "stream":
                            await appState.addRedisStreamEntry(entryID: f.isEmpty ? "*" : f, fieldsJSON: v)
                        default:
                            break
                        }
                    }
                }
                .disabled(memberValue.isEmpty || (kind == "hash" && memberField.isEmpty))
            }
        }
    }

    @ViewBuilder
    private func structuredCollectionEditor(kind: String) -> some View {
        let entries = appState.redisValueDetail?.entries ?? []
        if entries.isEmpty {
            ContentUnavailableView("集合为空", systemImage: "tray")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(entries) { entry in
                    HStack(spacing: 10) {
                        if kind == "hash", let field = entry.field {
                            if editingHashOldField == field {
                                TextField("Field", text: $editingHashNewField)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.callout.monospaced())
                                    .frame(width: 150)
                                TextField("Value", text: $editingHashNewValue)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.callout.monospaced())
                                Button("保存") {
                                    let nf = editingHashNewField
                                    let nv = editingHashNewValue
                                    editingHashOldField = nil
                                    Task { await appState.updateRedisHashField(oldField: field, newField: nf, value: nv) }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                Button("取消") { editingHashOldField = nil }
                                    .controlSize(.small)
                            } else {
                                Text(field)
                                    .font(.callout.monospaced().weight(.semibold))
                                    .foregroundStyle(.blue)
                                    .frame(width: 170, alignment: .leading)
                                    .textSelection(.enabled)
                                Text(entry.value)
                                    .font(.callout.monospaced())
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                if let fTTL = entry.fieldTTL, fTTL >= 0 {
                                    Text("TTL \(fTTL)s")
                                        .font(.caption2.monospacedDigit())
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.orange.opacity(0.14), in: Capsule())
                                        .foregroundStyle(.orange)
                                }
                                Button {
                                    elementDecoderRequest = RedisElementDecoderRequest(
                                        title: "Hash[\(field)]",
                                        valueText: entry.value,
                                        rawBase64: entry.valueRawBase64
                                    )
                                } label: {
                                    Image(systemName: "wand.and.stars")
                                }
                                .buttonStyle(.plain)
                                .help("解码预览元素（GZip/JSON/Protobuf/Msgpack/Hex）")

                                Button {
                                    editingHashTTLField = field
                                    editingHashTTLInput = entry.fieldTTL.map { String($0) } ?? "3600"
                                } label: {
                                    Image(systemName: "clock")
                                }
                                .buttonStyle(.plain)
                                .help("设置字段级 TTL (Redis 7.4+ HEXPIRE)")
                                .popover(isPresented: Binding(
                                    get: { editingHashTTLField == field },
                                    set: { if !$0 { editingHashTTLField = nil } }
                                ), arrowEdge: .bottom) {
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text("字段「\(field)」TTL（秒，-1 为永不过期）")
                                            .font(.caption.weight(.semibold))
                                        TextField("3600", text: $editingHashTTLInput)
                                            .textFieldStyle(.roundedBorder)
                                            .frame(width: 180)
                                        HStack {
                                            Spacer()
                                            Button("取消") { editingHashTTLField = nil }
                                            Button("设置") {
                                                guard let t = Int64(editingHashTTLInput.trimmingCharacters(in: .whitespaces)) else { return }
                                                editingHashTTLField = nil
                                                Task { await appState.setRedisHashFieldTTL(field: field, ttl: t) }
                                            }
                                            .buttonStyle(.borderedProminent)
                                        }
                                    }
                                    .padding(12)
                                }

                                Button {
                                    editingHashOldField = field
                                    editingHashNewField = field
                                    editingHashNewValue = entry.value
                                } label: {
                                    Image(systemName: "pencil")
                                }
                                .buttonStyle(.plain)
                                .help("行内原子编辑字段名与值")
                                Button(role: .destructive) {
                                    Task { await appState.deleteRedisHashField(field: field) }
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.plain)
                            }
                        } else if kind == "list", let index = entry.index {
                            Text("[\(index)]")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 52, alignment: .leading)
                            if editingListIndex == index {
                                TextField("新值", text: $editingListValue)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.callout.monospaced())
                                Button("保存") {
                                    let val = editingListValue
                                    editingListIndex = nil
                                    Task { await appState.updateRedisListItem(index: index, value: val) }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                Button("取消") {
                                    editingListIndex = nil
                                }
                                .controlSize(.small)
                            } else {
                                Text(entry.value)
                                    .font(.callout.monospaced())
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button {
                                    elementDecoderRequest = RedisElementDecoderRequest(
                                        title: "List[\(index)]",
                                        valueText: entry.value,
                                        rawBase64: entry.valueRawBase64
                                    )
                                } label: {
                                    Image(systemName: "wand.and.stars")
                                }
                                .buttonStyle(.plain)
                                .help("解码预览元素")
                                Button {
                                    editingListIndex = index
                                    editingListValue = entry.value
                                } label: {
                                    Image(systemName: "pencil")
                                }
                                .buttonStyle(.plain)
                                Button(role: .destructive) {
                                    Task { await appState.removeRedisListItem(index: index) }
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.plain)
                            }
                        } else if kind == "zset" {
                            if editingZSetOrigMember == entry.value {
                                TextField("Score", text: $editingZSetNewScore)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.callout.monospacedDigit())
                                    .frame(width: 90)
                                TextField("Member", text: $editingZSetNewMember)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.callout.monospaced())
                                Button("保存") {
                                    let om = entry.value
                                    let os = editingZSetOrigScore
                                    let nm = editingZSetNewMember
                                    let ns = editingZSetNewScore
                                    editingZSetOrigMember = nil
                                    Task { await appState.updateRedisZSetMember(originalMember: om, expectedScore: os, member: nm, score: ns) }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                Button("取消") { editingZSetOrigMember = nil }
                                    .controlSize(.small)
                            } else {
                                let scoreStr = entry.score.map { String($0) } ?? "0"
                                Text(scoreStr)
                                    .font(.callout.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.orange)
                                    .frame(width: 90, alignment: .leading)
                                Text(entry.value)
                                    .font(.callout.monospaced())
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button {
                                    elementDecoderRequest = RedisElementDecoderRequest(
                                        title: "ZSet 成员",
                                        valueText: entry.value,
                                        rawBase64: entry.valueRawBase64
                                    )
                                } label: {
                                    Image(systemName: "wand.and.stars")
                                }
                                .buttonStyle(.plain)
                                .help("解码预览元素")
                                Button {
                                    editingZSetOrigMember = entry.value
                                    editingZSetOrigScore = scoreStr
                                    editingZSetNewMember = entry.value
                                    editingZSetNewScore = scoreStr
                                } label: {
                                    Image(systemName: "pencil")
                                }
                                .buttonStyle(.plain)
                                .help("行内原子编辑分值与成员")
                                Button(role: .destructive) {
                                    Task { await appState.removeRedisZSetMember(member: entry.value) }
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.plain)
                            }
                        } else if kind == "stream" {
                            if let entryID = entry.field, !entryID.isEmpty {
                                Text(entryID)
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .frame(width: 150, alignment: .leading)
                            }
                            Text(entry.value)
                                .font(.callout.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if let entryID = entry.field, !entryID.isEmpty {
                                Button(role: .destructive) {
                                    Task { await appState.deleteRedisStreamEntries([entryID]) }
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.plain)
                                .help("删除此 Stream 消息 (XDEL)")
                            }
                        } else {
                            Text(entry.value)
                                .font(.callout.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button {
                                elementDecoderRequest = RedisElementDecoderRequest(
                                    title: "Set 成员",
                                    valueText: entry.value,
                                    rawBase64: entry.valueRawBase64
                                )
                            } label: {
                                Image(systemName: "wand.and.stars")
                            }
                            .buttonStyle(.plain)
                            .help("解码预览元素")
                            Button(role: .destructive) {
                                Task { await appState.removeRedisSetMember(member: entry.value) }
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }

    // MARK: - 命令行标签页

    private var cliPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "terminal")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Redis 命令行（\(appState.selectedDatabase ?? "db0")）")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if !appState.redisCLIOutput.isEmpty {
                    Button("清空输出") {
                        appState.clearRedisCLIOutput()
                    }
                    .font(.caption)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.bar)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(appState.redisCLIOutput.isEmpty ? "输入 Redis 命令（例如：PING、INFO server、GET mykey）后回车执行…" : appState.redisCLIOutput)
                            .font(.callout.monospaced())
                            .foregroundStyle(appState.redisCLIOutput.isEmpty ? .tertiary : .primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                        Color.clear
                            .frame(height: 1)
                            .id("cli-bottom")
                    }
                }
                .background(Color(nsColor: .textBackgroundColor))
                .onChange(of: appState.redisCLIOutput) { _, _ in
                    proxy.scrollTo("cli-bottom", anchor: .bottom)
                }
            }

            Divider()

            let cliHints = matchingRedisCLISuggestions(for: appState.redisCLIInput)
            if !cliHints.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(cliHints, id: \.0) { cmd, syntax in
                            Button {
                                appState.redisCLIInput = cmd + " "
                            } label: {
                                HStack(spacing: 4) {
                                    Text(cmd)
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    Text(syntax)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                }
                .background(.bar.opacity(0.6))
                Divider()
            }

            HStack(spacing: 8) {
                Text("redis>")
                    .font(.callout.monospaced().weight(.semibold))
                    .foregroundStyle(.red)
                TextField("输入命令并按回车执行…", text: $appState.redisCLIInput)
                    .textFieldStyle(.plain)
                    .font(.callout.monospaced())
                    .onSubmit {
                        submitRedisCLI()
                    }
                    .onKeyPress(.upArrow) {
                        stepCLIHistory(up: true)
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        stepCLIHistory(up: false)
                        return .handled
                    }
                Button("执行") {
                    submitRedisCLI()
                }
                .disabled(appState.redisCLIInput.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    private func matchingRedisCLISuggestions(for input: String) -> [(String, String)] {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let upper = trimmed.uppercased()
        let catalog: [(String, String)] = [
            ("GET", "key"),
            ("SET", "key value [EX seconds]"),
            ("MGET", "key [key ...]"),
            ("DEL", "key [key ...]"),
            ("TTL", "key"),
            ("EXPIRE", "key seconds"),
            ("EXPIREAT", "key unix-timestamp"),
            ("PERSIST", "key"),
            ("TYPE", "key"),
            ("SCAN", "cursor [MATCH pattern] [COUNT count]"),
            ("HGETALL", "key"),
            ("HGET", "key field"),
            ("HSET", "key field value"),
            ("SLOWLOG GET", "[count]"),
            ("CONFIG GET", "parameter"),
            ("CONFIG SET", "parameter value"),
            ("CLIENT LIST", ""),
            ("MEMORY USAGE", "key"),
            ("CLUSTER INFO", ""),
            ("CLUSTER NODES", ""),
            ("INFO KEYSPACE", ""),
            ("INFO MEMORY", ""),
            ("ACL LIST", ""),
            ("HTTL", "key FIELDS num field"),
            ("HEXPIRE", "key seconds FIELDS num field"),
            ("LRANGE", "key start stop"),
            ("LPUSH", "key element [...]"),
            ("RPUSH", "key element [...]"),
            ("SMEMBERS", "key"),
            ("ZRANGE", "key start stop [WITHSCORES]"),
            ("XRANGE", "key - + [COUNT n]"),
            ("XINFO GROUPS", "key"),
            ("XPENDING", "key group"),
            ("JSON.GET", "key [$]"),
            ("JSON.SET", "key $ value"),
            ("FT.SEARCH", "index query"),
            ("EVAL_RO", "\"script\" numkeys [key ...]"),
            ("INFO", "[section]"),
            ("CLIENT LIST", ""),
            ("SLOWLOG GET", "20"),
            ("MEMORY USAGE", "key"),
            ("CONFIG GET", "*"),
            ("ACL LIST", ""),
            ("CLUSTER NODES", ""),
            ("CLUSTER INFO", ""),
            ("PUBSUB CHANNELS", "*"),
            ("PUBSUB SHARDCHANNELS", "*"),
            ("MOVE", "key db"),
            ("COPY", "source destination [REPLACE]")
        ]
        return catalog.filter { $0.0.hasPrefix(upper) }.prefix(8).map { $0 }
    }

    // MARK: - 慢日志标签页

    private struct ParsedSlowlogEntry: Identifiable {
        let id: Int64
        let timeText: String
        let durationMicros: Int64
        let durationText: String
        let commandName: String
        let commandLine: String
        let clientAddr: String
        let clientName: String

        var durationColor: Color {
            if durationMicros >= 100_000 { return .red }
            if durationMicros >= 10_000 { return .orange }
            return .secondary
        }
    }

    private static let slowlogTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df
    }()

    private func parseSlowlogEntries(from raw: String) -> [ParsedSlowlogEntry]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("["),
              let data = trimmed.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [Any]
        else { return nil }

        func toInt64(_ v: Any?) -> Int64? {
            if let n = v as? NSNumber { return n.int64Value }
            if let s = v as? String { return Int64(s) }
            return nil
        }

        func formatDuration(_ us: Int64) -> String {
            if us >= 1_000_000 {
                return String(format: "%.2f s", Double(us) / 1_000_000.0)
            } else if us >= 1_000 {
                return String(format: "%.2f ms", Double(us) / 1_000.0)
            } else {
                return "\(us) µs"
            }
        }

        var entries: [ParsedSlowlogEntry] = []
        for item in array {
            guard let row = item as? [Any], row.count >= 4,
                  let id = toInt64(row[0]),
                  let ts = toInt64(row[1]),
                  let duration = toInt64(row[2])
            else { continue }

            let argv: [String]
            if let args = row[3] as? [Any] {
                argv = args.map { "\($0)" }
            } else {
                argv = ["\(row[3])"]
            }
            let cmdName = argv.first?.uppercased() ?? ""
            let cmdLine = argv.joined(separator: " ")
            let clientAddr = row.count > 4 ? (row[4] as? String ?? "") : ""
            let clientName = row.count > 5 ? (row[5] as? String ?? "") : ""
            let dateStr = Self.slowlogTimeFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))

            entries.append(
                ParsedSlowlogEntry(
                    id: id,
                    timeText: dateStr,
                    durationMicros: duration,
                    durationText: formatDuration(duration),
                    commandName: cmdName,
                    commandLine: cmdLine,
                    clientAddr: clientAddr,
                    clientName: clientName
                )
            )
        }
        return entries
    }

    private var slowlogPane: some View {
        let parsed = cachedParsedSlowlog
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("SLOWLOG GET 30")
                    .font(.caption.monospaced().weight(.medium))
                    .foregroundStyle(.secondary)
                if let parsed {
                    Text("共 \(parsed.count) 条")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                if parsed != nil {
                    Picker("", selection: $showRawSlowlogJSON) {
                        Text("表格").tag(false)
                        Text("原始 JSON").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(width: 120)
                }
                Button {
                    Task { await appState.loadRedisSlowlog() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.bar)

            Divider()

            if let parsed, !showRawSlowlogJSON {
                if parsed.isEmpty {
                    ContentUnavailableView(
                        "暂无慢日志记录",
                        systemImage: "checkmark.circle",
                        description: Text("当前 Redis 实例没有超过 slowlog-log-slower-than 阈值的慢查询。")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .textBackgroundColor))
                } else {
                    VStack(spacing: 0) {
                        HStack(spacing: 10) {
                            Text("ID")
                                .frame(width: 48, alignment: .trailing)
                            Text("执行时间")
                                .frame(width: 142, alignment: .leading)
                            Text("耗时")
                                .frame(width: 82, alignment: .trailing)
                            Text("命令")
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text("客户端")
                                .frame(width: 170, alignment: .leading)
                            Color.clear.frame(width: 24, height: 1)
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .frame(height: 28)
                        .background(.bar)

                        Divider()

                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(Array(parsed.enumerated()), id: \.element.id) { idx, entry in
                                    HStack(alignment: .top, spacing: 10) {
                                        Text("#\(entry.id)")
                                            .font(.system(size: 11.5).monospacedDigit())
                                            .foregroundStyle(.secondary)
                                            .frame(width: 48, alignment: .trailing)

                                        Text(entry.timeText)
                                            .font(.system(size: 11.5).monospacedDigit())
                                            .foregroundStyle(.primary)
                                            .frame(width: 142, alignment: .leading)

                                        Text(entry.durationText)
                                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                                            .foregroundStyle(entry.durationColor)
                                            .frame(width: 82, alignment: .trailing)

                                        Text(entry.commandLine)
                                            .font(.system(size: 12, design: .monospaced))
                                            .foregroundStyle(.primary)
                                            .textSelection(.enabled)
                                            .lineLimit(3)
                                            .help(entry.commandLine)
                                            .frame(maxWidth: .infinity, alignment: .leading)

                                        VStack(alignment: .leading, spacing: 1) {
                                            if !entry.clientAddr.isEmpty {
                                                Text(entry.clientAddr)
                                                    .font(.system(size: 11).monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                            if !entry.clientName.isEmpty {
                                                Text(entry.clientName)
                                                    .font(.system(size: 10.5))
                                                    .foregroundStyle(.tertiary)
                                                    .lineLimit(1)
                                            }
                                        }
                                        .frame(width: 170, alignment: .leading)

                                        Button {
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString(entry.commandLine, forType: .string)
                                            appState.statusMessage = "已复制慢日志命令"
                                        } label: {
                                            Image(systemName: "doc.on.doc")
                                                .font(.system(size: 11))
                                                .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                        .help("复制完整命令")
                                        .frame(width: 24)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(idx.isMultiple(of: 2) ? Color.clear : Color.secondary.opacity(0.04))

                                    Divider().opacity(0.4)
                                }
                            }
                        }
                        .background(Color(nsColor: .textBackgroundColor))
                    }
                }
            } else {
                ScrollView([.vertical, .horizontal]) {
                    Text(appState.redisSlowlogText.isEmpty ? "暂无慢日志记录（点击右上角刷新加载 SLOWLOG GET 30）" : appState.redisSlowlogText)
                        .font(.callout.monospaced())
                        .foregroundStyle(appState.redisSlowlogText.isEmpty ? .tertiary : .primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .padding(12)
                }
                .background(Color(nsColor: .textBackgroundColor))
            }
        }
    }

    private func stepCLIHistory(up: Bool) {
        let hist = appState.redisCLIHistory
        guard !hist.isEmpty else { return }
        if up {
            let next = cliHistoryCursor.map { max(0, $0 - 1) } ?? (hist.count - 1)
            cliHistoryCursor = next
            appState.redisCLIInput = hist[next]
        } else if let cur = cliHistoryCursor {
            if cur + 1 < hist.count {
                cliHistoryCursor = cur + 1
                appState.redisCLIInput = hist[cur + 1]
            } else {
                cliHistoryCursor = nil
                appState.redisCLIInput = ""
            }
        }
    }

    // MARK: - 格式化与编码辅助函数

    private func formattedByteCount(_ count: Int) -> String {
        if count < 1024 {
            return "\(count) B"
        } else if count < 1024 * 1024 {
            return String(format: "%.1f KB", Double(count) / 1024.0)
        } else {
            return String(format: "%.2f MB", Double(count) / (1024.0 * 1024.0))
        }
    }

    private func isValidJSONString(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")),
              let data = trimmed.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: data)) != nil
        else {
            return false
        }
        return true
    }

    private func prettyJSONString(_ text: String) -> String? {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else {
            return nil
        }
        return String(data: pretty, encoding: .utf8)
    }

    private static func adaptiveHighlightColor(
        light: (CGFloat, CGFloat, CGFloat),
        dark: (CGFloat, CGFloat, CGFloat)
    ) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let c = isDark ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1.0)
        })
    }

    private static let jsonKeyColor = adaptiveHighlightColor(light: (0.45, 0.14, 0.56), dark: (0.82, 0.62, 1.0))
    private static let jsonStringColor = adaptiveHighlightColor(light: (0.08, 0.50, 0.24), dark: (0.52, 0.91, 0.62))
    private static let jsonNumberColor = adaptiveHighlightColor(light: (0.10, 0.36, 0.72), dark: (0.48, 0.76, 1.0))
    private static let jsonBoolColor = adaptiveHighlightColor(light: (0.74, 0.28, 0.08), dark: (1.0, 0.68, 0.42))

    private func highlightJSONLine(_ line: String) -> AttributedString {
        var attr = AttributedString(line)
        let nsLine = line as NSString
        let range = NSRange(location: 0, length: nsLine.length)

        func apply(_ regex: NSRegularExpression?, color: Color, group: Int = 0) {
            guard let regex else { return }
            for match in regex.matches(in: line, range: range) {
                let r = match.range(at: group)
                guard r.location != NSNotFound,
                      let swiftRange = Range(r, in: line),
                      let s = AttributedString.Index(swiftRange.lowerBound, within: attr),
                      let e = AttributedString.Index(swiftRange.upperBound, within: attr)
                else { continue }
                attr[s..<e].foregroundColor = color
            }
        }

        apply(Self.jsonBoolRegex, color: Self.jsonBoolColor, group: 1)
        apply(Self.jsonNumberRegex, color: Self.jsonNumberColor, group: 1)
        apply(Self.jsonStringRegex, color: Self.jsonStringColor)
        apply(Self.jsonKeyRegex, color: Self.jsonKeyColor, group: 1)
        return attr
    }

    private func hexDump(of text: String) -> String {
        hexDump(of: Data(text.utf8))
    }

    private func hexDump(of data: Data) -> String {
        let bytes = Array(data)
        guard !bytes.isEmpty else { return "(空内容)" }
        var lines: [String] = []
        for offset in stride(from: 0, to: bytes.count, by: 16) {
            let chunk = Array(bytes[offset..<min(offset + 16, bytes.count)])
            let hexPart = chunk.map { String(format: "%02x", $0) }.joined(separator: " ")
                .padding(toLength: 47, withPad: " ", startingAt: 0)
            let asciiPart = chunk.map { byte -> String in
                (byte >= 0x20 && byte <= 0x7e) ? String(UnicodeScalar(byte)) : "."
            }.joined()
            lines.append(String(format: "%08x  %@  |%@|", offset, hexPart, asciiPart))
        }
        return lines.joined(separator: "\n")
    }

    private func decodedBase64Text(from text: String) -> String {
        guard let data = RedisValueDecoder.decodeStrictBase64(text),
              !data.isEmpty
        else {
            return "当前值不是有效的 Base64 编码内容。"
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        return "（非 UTF-8 二进制数据，共 \(data.count) 字节）\n\n" + hexDump(of: data)
    }

    // MARK: - 新建 Redis 键弹窗（支持 String / Hash / List / Set / ZSet）

    private var newRedisKeySheet: some View {
        VStack(spacing: 0) {
            HStack {
                Label("新建 Redis 键", systemImage: "key.fill")
                    .font(.title3.weight(.semibold))
                Spacer()
            }
            .padding(18)

            Form {
                TextField("键名 (Key)", text: $newKeyName, prompt: Text("例如：app:config:theme"))
                Picker("类型", selection: $newKeyType) {
                    Text("String").tag("string")
                    Text("Hash").tag("hash")
                    Text("List").tag("list")
                    Text("Set").tag("set")
                    Text("ZSet").tag("zset")
                }
                if newKeyType == "hash" {
                    TextField("初始字段 (Field)", text: $newKeyField, prompt: Text("例如：theme"))
                } else if newKeyType == "zset" {
                    TextField("初始分值 (Score)", text: $newKeyScore, prompt: Text("例如：100"))
                }
                TextField("过期时间 TTL（秒，-1 表示永不过期）", text: $newKeyTTL)
                VStack(alignment: .leading, spacing: 6) {
                    Text(newKeyType == "string" ? "键值 (Value)" : "初始元素值 (Value / Member)")
                        .font(.callout)
                    TextEditor(text: $newKeyValue)
                        .font(.body.monospaced())
                        .frame(height: 110)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                Button("取消") {
                    appState.showNewRedisKeySheet = false
                }
                .keyboardShortcut(.cancelAction)

                Button("创建") {
                    let parsed = Int64(newKeyTTL.trimmingCharacters(in: .whitespaces))
                    let ttl: Int64? = (parsed ?? -1) > 0 ? parsed : nil
                    let score = Double(newKeyScore.trimmingCharacters(in: .whitespaces)) ?? 0
                    Task {
                        await appState.createRedisKey(
                            key: newKeyName,
                            type: newKeyType,
                            value: newKeyValue,
                            field: newKeyField,
                            score: score,
                            ttl: ttl
                        )
                        appState.showNewRedisKeySheet = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(newKeyName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(14)
        }
        .frame(width: 460, height: 420)
    }
}
