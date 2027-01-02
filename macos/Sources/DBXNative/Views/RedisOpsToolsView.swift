import AppKit
import SwiftUI

// MARK: - 1. Redis Pub/Sub 实时发布订阅面板

struct RedisPubSubView: View {
    @Bindable var appState: AppState

    @State private var channelsInput: String = ""
    @State private var patternsInput: String = "*"
    @State private var isListening: Bool = false
    @State private var sessionID: String = "pubsub-\(UUID().uuidString)"
    @State private var messages: [RedisPubSubMessage] = []
    @State private var errorText: String? = nil
    @State private var pollTask: Task<Void, Never>? = nil

    @State private var publishChannel: String = ""
    @State private var publishPayload: String = ""
    @State private var publishHint: String? = nil
    @State private var discoveredChannels: [String] = []
    @State private var isDiscoveringChannels: Bool = false

    private var connectionID: String? {
        appState.selectedProfileID
    }

    var body: some View {
        VStack(spacing: 0) {
            // 订阅配置栏
            HStack(spacing: 8) {
                TextField("频道（逗号分隔，如 news,events）", text: $channelsInput)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .disabled(isListening)

                TextField("模式（PSUBSCRIBE，如 *）", text: $patternsInput)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 180)
                    .disabled(isListening)

                if isListening {
                    Button(role: .destructive) {
                        stopListening()
                    } label: {
                        Label("停止监听", systemImage: "stop.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                } else {
                    Button {
                        Task { await startListening() }
                    } label: {
                        Label("开始订阅", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(connectionID == nil)
                }

                Button {
                    Task { await discoverActiveChannels() }
                } label: {
                    Label(isDiscoveringChannels ? "探测中…" : "发现频道", systemImage: "sparkle.magnifyingglass")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(connectionID == nil || isDiscoveringChannels)
                .help("执行 PUBSUB CHANNELS * 与 PUBSUB SHARDCHANNELS * 发现当前活跃频道")

                Button("清空") {
                    messages.removeAll()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(messages.isEmpty)
            }
            .padding(10)
            .background(.bar)

            if !discoveredChannels.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Text("活跃频道 (\(discoveredChannels.count)):")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(discoveredChannels, id: \.self) { ch in
                            Button(ch) {
                                if !isListening {
                                    let existing = channelsInput.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                                    if !existing.contains(ch) {
                                        channelsInput = channelsInput.trimmingCharacters(in: .whitespaces).isEmpty ? ch : "\(channelsInput),\(ch)"
                                    }
                                }
                                publishChannel = ch
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                }
                .background(.bar.opacity(0.6))
            }

            if let errorText {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(errorText)
                        .font(.caption)
                        .foregroundStyle(.red)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.08))
            }

            Divider()

            // 消息流列表
            if messages.isEmpty {
                ContentUnavailableView(
                    isListening ? "正在实时监听频道消息…" : "尚未开启 Pub/Sub 监听",
                    systemImage: "antenna.radiowaves.left.and.right",
                    description: Text(isListening ? "等待新消息到达，或在下方直接 PUBLISH 发送测试消息。" : "输入频道名或模式（如 *），点击「开始订阅」。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(messages) { msg in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(msg.channel)
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                            if let pat = msg.pattern, !pat.isEmpty {
                                Text("模式: \(pat)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(formatTimestamp(msg.timestampMs))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Text(msg.payload)
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(4)
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.inset)
            }

            Divider()

            // 底部快速 PUBLISH 发送栏
            HStack(spacing: 8) {
                Text("PUBLISH")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                TextField("目标频道", text: $publishChannel)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 150)
                TextField("消息内容…", text: $publishPayload)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .onSubmit {
                        Task { await sendPublish() }
                    }
                Button("发送") {
                    Task { await sendPublish() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(publishChannel.trimmingCharacters(in: .whitespaces).isEmpty || publishPayload.isEmpty)

                if let publishHint {
                    Text(publishHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(10)
            .background(.bar)
        }
        .onDisappear {
            stopListening()
        }
    }

    private func startListening() async {
        guard let connID = connectionID else { return }
        errorText = nil
        let channels = channelsInput.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let patterns = patternsInput.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let sid = "pubsub-\(UUID().uuidString)"
        sessionID = sid

        do {
            try await appState.backend.redisPubSubSubscribe(
                connectionId: connID,
                sessionId: sid,
                channels: channels,
                patterns: patterns
            )
            isListening = true
            pollTask?.cancel()
            pollTask = Task { @MainActor in
                while !Task.isCancelled && isListening {
                    let batch = await appState.backend.redisPubSubPoll(sessionId: sid)
                    if !batch.isEmpty {
                        messages.insert(contentsOf: batch.reversed(), at: 0)
                        if messages.count > 500 {
                            messages.removeLast(messages.count - 500)
                        }
                    }
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
            }
        } catch {
            errorText = appState.formatError(error)
            isListening = false
        }
    }

    private func stopListening() {
        isListening = false
        pollTask?.cancel()
        pollTask = nil
        let sid = sessionID
        let backend = appState.backend
        Task { await backend.redisPubSubUnsubscribe(sessionId: sid) }
    }

    private static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private func sendPublish() async {
        guard let connID = connectionID else { return }
        if appState.isReadOnlyConnection(connID) {
            errorText = "当前连接为只读模式，禁止执行 PUBLISH。"
            return
        }
        let ch = publishChannel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ch.isEmpty else { return }
        let escapedCh = escapeRedisArg(ch)
        let escapedPayload = escapeRedisArg(publishPayload)
        do {
            let dbIdx = appState.currentRedisDBIndex
            let res = try await appState.backend.executeRedisCommand(
                connectionId: connID,
                dbIndex: dbIdx,
                command: "PUBLISH \(escapedCh) \(escapedPayload)"
            )
            publishHint = "已投递 (\(res.trimmingCharacters(in: .whitespacesAndNewlines)))"
            publishPayload = ""
        } catch {
            errorText = appState.formatError(error)
        }
    }

    private func discoverActiveChannels() async {
        guard let connID = connectionID else { return }
        isDiscoveringChannels = true
        defer { isDiscoveringChannels = false }
        var found: [String] = []
        var seen = Set<String>()
        for cmd in ["PUBSUB CHANNELS *", "PUBSUB SHARDCHANNELS *"] {
            if let raw = try? await appState.backend.executeRedisCommand(
                connectionId: connID,
                dbIndex: appState.currentRedisDBIndex,
                command: cmd
            ) {
                if let data = raw.data(using: .utf8),
                   let arr = try? JSONSerialization.jsonObject(with: data) as? [String]
                {
                    for ch in arr where !ch.isEmpty && seen.insert(ch).inserted {
                        found.append(ch)
                    }
                } else {
                    for line in raw.components(separatedBy: .newlines) {
                        let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !t.isEmpty && t != "[]" && !t.hasPrefix("(") && seen.insert(t).inserted {
                            found.append(t)
                        }
                    }
                }
            }
        }
        discoveredChannels = found.sorted()
        if found.isEmpty {
            publishHint = "当前未发现活跃订阅频道"
        }
    }

    private func formatTimestamp(_ ms: UInt64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0)
        return Self.timestampFormatter.string(from: date)
    }
}

// MARK: - 2. Redis 大 Key / 内存分析（MEMORY USAGE 扫描排行）

struct RedisMemoryKeyEntry: Identifiable {
    let id = UUID()
    let key: String
    let keyRawBase64: String?
    let keyType: String
    let ttl: Int64
    let memoryBytes: Int64
}

struct RedisMemoryAnalysisView: View {
    @Bindable var appState: AppState
    var onJumpToKey: (RedisKeyItem) -> Void

    @State private var scanPattern: String = "*"
    @State private var scanLimit: Int = 500
    @State private var isScanning: Bool = false
    @State private var scannedCount: Int = 0
    @State private var results: [RedisMemoryKeyEntry] = []
    @State private var errorText: String? = nil
    @State private var scanTask: Task<Void, Never>? = nil

    private var maxBytes: Int64 {
        max(1, results.first?.memoryBytes ?? 1)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TextField("匹配模式（如 * 或 cache:*）", text: $scanPattern)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 190)
                    .disabled(isScanning)

                Picker("采样上限", selection: $scanLimit) {
                    Text("200 Keys").tag(200)
                    Text("500 Keys").tag(500)
                    Text("1000 Keys").tag(1000)
                }
                .controlSize(.small)
                .frame(width: 115)
                .disabled(isScanning)

                if isScanning {
                    Button(role: .destructive) {
                        scanTask?.cancel()
                        isScanning = false
                    } label: {
                        Label("停止", systemImage: "stop.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    ProgressView().controlSize(.small)
                    Text("已扫描 \(scannedCount) 个…")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Button {
                        startScan()
                    } label: {
                        Label("开始扫描大 Key", systemImage: "chart.bar.doc.horizontal")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                Spacer()

                if !results.isEmpty {
                    let totalBytes = results.reduce(0) { $0 + $1.memoryBytes }
                    Text("采样总占用：\(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .memory))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(10)
            .background(.bar)

            if let errorText {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    Text(errorText).font(.caption).foregroundStyle(.red)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.08))
            }

            Divider()

            if results.isEmpty {
                ContentUnavailableView(
                    isScanning ? "正在执行 MEMORY USAGE 采样…" : "大 Key 与内存占用分析",
                    systemImage: "memorychip",
                    description: Text("基于 SCAN + MEMORY USAGE 扫描当前库并按内存占用从高到低排序，点击任意项可直达键详情。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if !prefixMemorySummaries.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            Text("前缀聚合 Top:")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(prefixMemorySummaries, id: \.prefix) { item in
                                HStack(spacing: 4) {
                                    Text(item.prefix)
                                        .font(.caption2.monospaced().weight(.medium))
                                    Text("\(item.count)键 · \(ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .memory))")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.accentColor.opacity(0.08), in: Capsule())
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                    }
                    .background(.bar.opacity(0.55))
                    Divider()
                }
                List(Array(results.enumerated()), id: \.element.id) { idx, item in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            Text("#\(idx + 1)")
                                .font(.caption.bold().monospacedDigit())
                                .foregroundStyle(idx < 3 ? Color.orange : Color.secondary)
                                .frame(width: 28, alignment: .trailing)

                            Text(item.keyType.uppercased())
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))

                            Text(item.key)
                                .font(.system(size: 12, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Spacer()

                            Text(ByteCountFormatter.string(fromByteCount: item.memoryBytes, countStyle: .memory))
                                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                                .foregroundStyle(item.memoryBytes >= 1024 * 1024 ? Color.red : Color.primary)
                        }

                        GeometryReader { geo in
                            let ratio = min(1.0, max(0.02, Double(item.memoryBytes) / Double(maxBytes)))
                            ZStack(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.12))
                                RoundedRectangle(cornerRadius: 3)
                                    .fill((item.memoryBytes >= 1024 * 1024 ? Color.red : Color.accentColor).opacity(0.7))
                                    .frame(width: geo.size.width * ratio)
                            }
                        }
                        .frame(height: 5)
                    }
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        onJumpToKey(RedisKeyItem(
                            key: item.key,
                            keyRawBase64: item.keyRawBase64,
                            keyType: item.keyType,
                            ttl: item.ttl,
                            valuePreview: ""
                        ))
                    }
                }
                .listStyle(.inset)
            }
        }
        .onDisappear {
            scanTask?.cancel()
        }
    }

    private func startScan() {
        guard let connID = appState.selectedProfileID else { return }
        let dbIdx = appState.currentRedisDBIndex
        let pat = scanPattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "*" : scanPattern
        let limit = scanLimit

        isScanning = true
        scannedCount = 0
        results = []
        errorText = nil

        scanTask?.cancel()
        scanTask = Task { @MainActor in
            defer { isScanning = false }
            var cursor: UInt64 = 0
            var collected: [RedisKeyItem] = []
            var seen = Set<String>()

            do {
                repeat {
                    try Task.checkCancellation()
                    let page = try await appState.backend.scanRedisKeys(
                        connectionId: connID,
                        dbIndex: dbIdx,
                        cursor: cursor,
                        pattern: pat,
                        count: 100
                    )
                    for k in page.keys where seen.insert(k.id).inserted {
                        collected.append(k)
                        if collected.count >= limit { break }
                    }
                    cursor = page.nextCursor
                    if collected.count >= limit { break }
                } while cursor != 0

                let batchSize = 200
                var entries: [RedisMemoryKeyEntry] = []
                var idx = 0
                while idx < collected.count {
                    try Task.checkCancellation()
                    let end = min(idx + batchSize, collected.count)
                    let slice = Array(collected[idx..<end])
                    let rawKeys: [String] = slice.map { k in
                        if let b64 = k.keyRawBase64, !b64.isEmpty { return b64 }
                        return Data(k.key.utf8).base64EncodedString()
                    }
                    let memMap = (try? await appState.backend.redisMemoryUsageBatch(
                        connectionId: connID,
                        dbIndex: dbIdx,
                        keysRawBase64: rawKeys
                    )) ?? [:]
                    for (k, rawKey) in zip(slice, rawKeys) {
                        let memBytes = Int64(clamping: (memMap[rawKey] ?? nil) ?? 0)
                        entries.append(RedisMemoryKeyEntry(
                            key: k.key,
                            keyRawBase64: k.keyRawBase64,
                            keyType: k.keyType,
                            ttl: k.ttl,
                            memoryBytes: max(0, memBytes)
                        ))
                    }
                    scannedCount = end
                    results = entries.sorted { $0.memoryBytes > $1.memoryBytes }
                    idx = end
                }
            } catch is CancellationError {
                // Stopped by user
            } catch {
                errorText = appState.formatError(error)
            }
        }
    }

    private var prefixMemorySummaries: [(prefix: String, count: Int, bytes: Int64)] {
        let sep = appState.selectedProfile?.redisKeySeparator ?? ":"
        var map: [String: (count: Int, bytes: Int64)] = [:]
        for item in results {
            let prefix: String
            if let range = item.key.range(of: sep) {
                prefix = String(item.key[..<range.lowerBound]) + sep + "*"
            } else {
                prefix = "(无前缀)"
            }
            let prev = map[prefix] ?? (0, 0)
            map[prefix] = (prev.count + 1, prev.bytes + item.memoryBytes)
        }
        return map.map { (prefix: $0.key, count: $0.value.count, bytes: $0.value.bytes) }
            .sorted { $0.bytes > $1.bytes }
            .prefix(8)
            .map { $0 }
    }
}

// MARK: - 3. Redis Lua 脚本执行面板

struct RedisLuaScriptView: View {
    @Bindable var appState: AppState

    @State private var scriptText: String = "return redis.call('GET', KEYS[1])"
    @State private var keysInput: String = ""
    @State private var argsInput: String = ""
    @State private var outputText: String = ""
    @State private var isRunning: Bool = false
    @State private var elapsedMs: Int = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Menu("示例模板") {
                    Button("读取单个 Key") {
                        scriptText = "return redis.call('GET', KEYS[1])"
                        keysInput = "my:key"
                        argsInput = ""
                    }
                    Button("原子递增并设置过期时间") {
                        scriptText = """
                        local v = redis.call('INCR', KEYS[1])
                        if v == 1 then
                          redis.call('EXPIRE', KEYS[1], tonumber(ARGV[1]))
                        end
                        return v
                        """
                        keysInput = "rate:limit:1001"
                        argsInput = "60"
                    }
                    Button("安全对比删除分布式锁") {
                        scriptText = """
                        if redis.call('GET', KEYS[1]) == ARGV[1] then
                          return redis.call('DEL', KEYS[1])
                        else
                          return 0
                        end
                        """
                        keysInput = "lock:order:1"
                        argsInput = "token-uuid"
                    }
                }
                .controlSize(.small)

                Spacer()

                if elapsedMs > 0 {
                    Text("\(elapsedMs) ms")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Button {
                    Task { await runLua() }
                } label: {
                    Label(isRunning ? "执行中…" : "执行 EVAL", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isRunning || scriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(10)
            .background(.bar)

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("KEYS").font(.caption.bold().monospaced()).frame(width: 44, alignment: .trailing)
                    TextField("逗号分隔，如 key1, key2", text: $keysInput)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .font(.system(size: 11.5, design: .monospaced))
                    Text("ARGV").font(.caption.bold().monospaced()).frame(width: 44, alignment: .trailing)
                    TextField("逗号分隔，如 arg1, arg2", text: $argsInput)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .font(.system(size: 11.5, design: .monospaced))
                }

                TextEditor(text: $scriptText)
                    .font(.system(size: 12.5, design: .monospaced))
                    .frame(minHeight: 150)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))

                Text("执行结果")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                ScrollView {
                    Text(outputText.isEmpty ? "点击右上角「执行 EVAL」运行 Lua 脚本" : outputText)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(outputText.isEmpty ? .tertiary : .primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(minHeight: 110, maxHeight: .infinity)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))
            }
            .padding(12)
        }
    }

    private func runLua() async {
        guard let connID = appState.selectedProfileID else { return }
        if appState.isReadOnlyConnection(connID) {
            outputText = "错误：当前连接已开启只读保护模式，禁止执行 EVAL Lua 脚本。"
            return
        }
        isRunning = true
        defer { isRunning = false }
        let start = Date()
        let keys = keysInput.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let args = argsInput.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let escapedScript = escapeRedisArg(scriptText)
        let keyArgs = keys.map(escapeRedisArg).joined(separator: " ")
        let valArgs = args.map(escapeRedisArg).joined(separator: " ")
        let tail = [keyArgs, valArgs].filter { !$0.isEmpty }.joined(separator: " ")
        let cmd = "EVAL \(escapedScript) \(keys.count)\(tail.isEmpty ? "" : " \(tail)")"
        do {
            outputText = try await appState.backend.executeRedisCommand(
                connectionId: connID,
                dbIndex: appState.currentRedisDBIndex,
                command: cmd
            )
            elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
        } catch {
            outputText = "执行失败：\n\(appState.formatError(error))"
        }
    }
}

// MARK: - 4. Redis 高级数据类型工具（Stream / HyperLogLog / Geo / Bitmap）

struct RedisAdvancedTypesView: View {
    @Bindable var appState: AppState

    @State private var streamKey: String = ""
    @State private var streamField: String = "event"
    @State private var streamValue: String = ""

    @State private var hllKey: String = ""
    @State private var hllElement: String = ""

    @State private var geoKey: String = ""
    @State private var geoLng: String = "116.4074"
    @State private var geoLat: String = "39.9042"
    @State private var geoMember: String = "beijing"

    @State private var bitmapKey: String = ""
    @State private var bitmapOffset: String = "0"
    @State private var bitmapValue: String = "1"

    @State private var toolOutput: String = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Stream
                GroupBox("Stream（消息流 XADD / XRANGE）") {
                    VStack(spacing: 8) {
                        HStack(spacing: 8) {
                            TextField("Stream Key", text: $streamKey).textFieldStyle(.roundedBorder)
                            TextField("Field", text: $streamField).textFieldStyle(.roundedBorder).frame(width: 110)
                            TextField("Value", text: $streamValue).textFieldStyle(.roundedBorder)
                            Button("XADD *") {
                                Task { await runStreamAdd() }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(streamKey.isEmpty || streamField.isEmpty)
                            Button("XRANGE") {
                                Task { await runRaw("XRANGE \(escapeRedisArg(streamKey)) - + COUNT 20") }
                            }
                            .buttonStyle(.bordered)
                            .disabled(streamKey.isEmpty)
                        }
                    }
                    .padding(6)
                }

                // HyperLogLog
                GroupBox("HyperLogLog（基数统计 PFADD / PFCOUNT）") {
                    HStack(spacing: 8) {
                        TextField("HLL Key", text: $hllKey).textFieldStyle(.roundedBorder)
                        TextField("新增元素（支持空格分隔多个）", text: $hllElement).textFieldStyle(.roundedBorder)
                        Button("PFADD") {
                            let items = hllElement.split(separator: " ").map { escapeRedisArg(String($0)) }.joined(separator: " ")
                            Task { await runRaw("PFADD \(escapeRedisArg(hllKey)) \(items)", isWrite: true) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(hllKey.isEmpty || hllElement.isEmpty)
                        Button("PFCOUNT") {
                            Task { await runRaw("PFCOUNT \(escapeRedisArg(hllKey))") }
                        }
                        .buttonStyle(.bordered)
                        .disabled(hllKey.isEmpty)
                    }
                    .padding(6)
                }

                // Geo
                GroupBox("Geo（地理位置 GEOADD / GEOPOS）") {
                    HStack(spacing: 8) {
                        TextField("Geo Key", text: $geoKey).textFieldStyle(.roundedBorder)
                        TextField("经度", text: $geoLng).textFieldStyle(.roundedBorder).frame(width: 85)
                        TextField("纬度", text: $geoLat).textFieldStyle(.roundedBorder).frame(width: 85)
                        TextField("成员名", text: $geoMember).textFieldStyle(.roundedBorder).frame(width: 110)
                        Button("GEOADD") {
                            let lngStr = geoLng.trimmingCharacters(in: .whitespacesAndNewlines)
                            let latStr = geoLat.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard let lng = Double(lngStr), let lat = Double(latStr),
                                  lng >= -180 && lng <= 180 && lat >= -85.05112878 && lat <= 85.05112878
                            else {
                                toolOutput = "请输入有效的经度（-180 ~ 180）和纬度（-85.05 ~ 85.05）。"
                                return
                            }
                            Task { await runRaw("GEOADD \(escapeRedisArg(geoKey)) \(lng) \(lat) \(escapeRedisArg(geoMember))", isWrite: true) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(geoKey.isEmpty || geoMember.isEmpty)
                        Button("GEOPOS") {
                            Task { await runRaw("GEOPOS \(escapeRedisArg(geoKey)) \(escapeRedisArg(geoMember))") }
                        }
                        .buttonStyle(.bordered)
                        .disabled(geoKey.isEmpty || geoMember.isEmpty)
                    }
                    .padding(6)
                }

                // Bitmap
                GroupBox("Bitmap（位图 SETBIT / GETBIT / BITCOUNT）") {
                    HStack(spacing: 8) {
                        TextField("Bitmap Key", text: $bitmapKey).textFieldStyle(.roundedBorder)
                        TextField("偏移量 Offset", text: $bitmapOffset).textFieldStyle(.roundedBorder).frame(width: 100)
                        Picker("", selection: $bitmapValue) {
                            Text("0").tag("0")
                            Text("1").tag("1")
                        }
                        .labelsHidden()
                        .frame(width: 58)
                        Button("SETBIT") {
                            guard let offset = Int(bitmapOffset.trimmingCharacters(in: .whitespacesAndNewlines)), offset >= 0 else {
                                toolOutput = "偏移量 Offset 必须为非负整数。"
                                return
                            }
                            let bit = bitmapValue == "1" ? "1" : "0"
                            Task { await runRaw("SETBIT \(escapeRedisArg(bitmapKey)) \(offset) \(bit)", isWrite: true) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(bitmapKey.isEmpty)
                        Button("GETBIT") {
                            guard let offset = Int(bitmapOffset.trimmingCharacters(in: .whitespacesAndNewlines)), offset >= 0 else {
                                toolOutput = "偏移量 Offset 必须为非负整数。"
                                return
                            }
                            Task { await runRaw("GETBIT \(escapeRedisArg(bitmapKey)) \(offset)") }
                        }
                        .buttonStyle(.bordered)
                        .disabled(bitmapKey.isEmpty)
                        Button("BITCOUNT") {
                            Task { await runRaw("BITCOUNT \(escapeRedisArg(bitmapKey))") }
                        }
                        .buttonStyle(.bordered)
                        .disabled(bitmapKey.isEmpty)
                    }
                    .padding(6)
                }

                if !toolOutput.isEmpty {
                    GroupBox("返回输出") {
                        Text(toolOutput)
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(6)
                    }
                }
            }
            .padding(14)
        }
        .onAppear {
            if let k = appState.selectedRedisKey?.key {
                if streamKey.isEmpty { streamKey = k }
                if hllKey.isEmpty { hllKey = k }
                if geoKey.isEmpty { geoKey = k }
                if bitmapKey.isEmpty { bitmapKey = k }
            }
        }
    }

    private func runStreamAdd() async {
        guard let connID = appState.selectedProfileID else { return }
        if appState.isReadOnlyConnection(connID) {
            toolOutput = "只读保护模式已阻止写入。"
            return
        }
        do {
            try await appState.backend.redisStreamAdd(
                connectionId: connID,
                dbIndex: appState.currentRedisDBIndex,
                key: streamKey,
                keyRawBase64: nil,
                entryId: "*",
                field: streamField,
                value: streamValue,
                ttl: nil
            )
            toolOutput = "XADD 成功：已向 \(streamKey) 追加条目 (\(streamField)=\(streamValue))"
            await appState.loadRedisKeys(reset: true)
        } catch {
            toolOutput = "XADD 失败：\(appState.formatError(error))"
        }
    }

    private func runRaw(_ cmd: String, isWrite: Bool = false) async {
        guard let connID = appState.selectedProfileID else { return }
        if isWrite && appState.isReadOnlyConnection(connID) {
            toolOutput = "只读保护模式已阻止写入。"
            return
        }
        do {
            toolOutput = try await appState.backend.executeRedisCommand(
                connectionId: connID,
                dbIndex: appState.currentRedisDBIndex,
                command: cmd
            )
            if isWrite {
                await appState.loadRedisKeys(reset: true)
            }
        } catch {
            toolOutput = "执行失败：\(appState.formatError(error))"
        }
    }
}

private func escapeRedisArg(_ raw: String) -> String {
    let escaped = raw
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
        .replacingOccurrences(of: "\n", with: "\\n")
        .replacingOccurrences(of: "\r", with: "\\r")
    return "\"\(escaped)\""
}

// MARK: - 5. Redis Live MONITOR 实时命令监控流 (M4-02)

struct RedisMonitorView: View {
    @Bindable var appState: AppState

    @State private var isRunning: Bool = false
    @State private var isPaused: Bool = false
    @State private var filterText: String = ""
    @State private var sessionID: String = "monitor-\(UUID().uuidString)"
    @State private var events: [RedisMonitorMessage] = []
    @State private var errorText: String? = nil
    @State private var pollTask: Task<Void, Never>? = nil
    @State private var showMonitorConfirm: Bool = false

    private var filteredEvents: [RedisMonitorMessage] {
        let kw = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { return events }
        return events.filter { $0.rawLine.localizedCaseInsensitiveContains(kw) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if isRunning {
                    Button(role: .destructive) {
                        stopMonitor()
                    } label: {
                        Label("停止监控", systemImage: "stop.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)

                    Button {
                        isPaused.toggle()
                    } label: {
                        Label(isPaused ? "恢复刷新" : "暂停", systemImage: isPaused ? "play.fill" : "pause.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button {
                        showMonitorConfirm = true
                    } label: {
                        Label("开启 Live MONITOR", systemImage: "waveform.path.ecg")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(appState.selectedProfileID == nil)
                    .alert(
                        appState.selectedProfile?.environment == .prod ? "[PROD] 确认开启 Live MONITOR？" : "确认开启 Live MONITOR？",
                        isPresented: $showMonitorConfirm
                    ) {
                        Button("取消", role: .cancel) {}
                        Button("确认开启", role: .destructive) {
                            Task { await startMonitor() }
                        }
                    } message: {
                        let prefix = appState.selectedProfile?.environment == .prod ? "⚠️ 当前为生产环境 (PROD)！\n" : ""
                        Text("\(prefix)Redis MONITOR 会将服务端处理的每一条命令实时回传，高并发下可能显著增加 CPU 与内存开销（约降低吞吐 30%~50%）。请仅在排障时短时间开启。")
                    }
                }

                TextField("按命令或 Key 关键词过滤…", text: $filterText)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(maxWidth: 260)

                Spacer()

                Text("共 \(filteredEvents.count) 条")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                Button("复制全部") {
                    let text = filteredEvents.map(\.rawLine).joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(filteredEvents.isEmpty)

                Button("清空") {
                    events.removeAll()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(events.isEmpty)
            }
            .padding(10)
            .background(.bar)

            if let errorText {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    Text(errorText).font(.caption).foregroundStyle(.red)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.08))
            }

            Divider()

            if filteredEvents.isEmpty {
                ContentUnavailableView(
                    isRunning ? "正在实时监听 Redis 命令流…" : "Redis Live MONITOR",
                    systemImage: "waveform.path.ecg",
                    description: Text(isRunning
                        ? "等待新命令到达（注意：高并发生产实例请谨慎长时间开启 MONITOR）。"
                        : "点击「开启 Live MONITOR」实时查看 Redis 服务端执行的每一条命令。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filteredEvents) { ev in
                    Text(ev.rawLine)
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(3)
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
            }
        }
        .onDisappear {
            stopMonitor()
        }
    }

    private func startMonitor() async {
        guard let connID = appState.selectedProfileID else { return }
        errorText = nil
        do {
            try await appState.backend.redisMonitorStart(connectionId: connID, sessionId: sessionID)
            isRunning = true
            isPaused = false
            pollTask?.cancel()
            pollTask = Task { @MainActor in
                while !Task.isCancelled && isRunning {
                    let batch = await appState.backend.redisMonitorPoll(sessionId: sessionID)
                    if !batch.isEmpty && !isPaused {
                        events.append(contentsOf: batch)
                        if events.count > 2000 {
                            events.removeFirst(events.count - 2000)
                        }
                    }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
        } catch {
            errorText = appState.formatError(error)
            isRunning = false
        }
    }

    private func stopMonitor() {
        isRunning = false
        pollTask?.cancel()
        pollTask = nil
        let sid = sessionID
        Task {
            await appState.backend.redisMonitorStop(sessionId: sid)
        }
    }
}

// MARK: - 6. Redis Cluster 拓扑 / ACL / CONFIG 管理面板 (M4-05 & M4-06)

struct RedisClusterAndAdminView: View {
    @Bindable var appState: AppState

    private enum AdminSubTab: String, CaseIterable, Identifiable {
        case cluster = "Cluster 拓扑"
        case acl = "ACL 权限"
        case config = "CONFIG 参数"

        var id: String { rawValue }
    }

    @State private var subTab: AdminSubTab = .cluster
    @State private var clusterInfoText: String = ""
    @State private var clusterNodesText: String = ""
    @State private var aclWhoami: String = ""
    @State private var aclRules: [String] = []
    @State private var configPairs: [(key: String, value: String)] = []
    @State private var configSearch: String = ""
    @State private var editConfigKey: String = ""
    @State private var editConfigValue: String = ""
    @State private var isLoading: Bool = false
    @State private var statusNotice: String? = nil

    private var filteredConfigPairs: [(key: String, value: String)] {
        let kw = configSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { return configPairs }
        return configPairs.filter {
            $0.key.localizedCaseInsensitiveContains(kw) || $0.value.localizedCaseInsensitiveContains(kw)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("", selection: $subTab) {
                    ForEach(AdminSubTab.allCases) { t in
                        Text(t.rawValue).tag(t)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 280)

                Button {
                    Task { await reloadCurrentTab() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isLoading || appState.selectedProfileID == nil)

                if isLoading {
                    ProgressView().controlSize(.small)
                }
                if let statusNotice {
                    Text(statusNotice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
            }
            .padding(10)
            .background(.bar)

            Divider()

            switch subTab {
            case .cluster:
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        GroupBox("CLUSTER INFO") {
                            Text(clusterInfoText.isEmpty ? "（未开启集群模式或无权限执行 CLUSTER INFO）" : clusterInfoText)
                                .font(.system(size: 11.5, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                        }
                        GroupBox("CLUSTER NODES（节点与 Slot 分布）") {
                            Text(clusterNodesText.isEmpty ? "（暂无节点拓扑数据）" : clusterNodesText)
                                .font(.system(size: 11.5, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                        }
                    }
                    .padding(12)
                }
            case .acl:
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("当前登录用户 (ACL WHOAMI)：")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(aclWhoami.isEmpty ? "—" : aclWhoami)
                            .font(.caption.monospaced().weight(.semibold))
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    if aclRules.isEmpty {
                        ContentUnavailableView("暂无 ACL 列表", systemImage: "person.badge.key", description: Text("点击刷新获取 ACL LIST（需要 Redis 6+ 且具备 ACL 权限）。"))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        List(aclRules, id: \.self) { rule in
                            Text(rule)
                                .font(.system(size: 11.5, design: .monospaced))
                                .textSelection(.enabled)
                        }
                        .listStyle(.inset(alternatesRowBackgrounds: true))
                    }
                }
            case .config:
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        TextField("搜索配置项（如 maxmemory / save / timeout）…", text: $configSearch)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        if !editConfigKey.isEmpty {
                            Text(editConfigKey)
                                .font(.caption.monospaced().weight(.semibold))
                                .foregroundStyle(.blue)
                            TextField("新值", text: $editConfigValue)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                                .frame(width: 160)
                            Button("CONFIG SET") {
                                Task { await applyConfigSet() }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(appState.selectedProfile?.isReadOnly == true)
                        }
                    }
                    .padding(10)
                    .background(.bar.opacity(0.6))
                    Divider()
                    List(filteredConfigPairs, id: \.key) { pair in
                        HStack {
                            Text(pair.key)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .frame(width: 240, alignment: .leading)
                                .textSelection(.enabled)
                            Text(pair.value)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if appState.selectedProfile?.isReadOnly != true {
                                Button("修改") {
                                    editConfigKey = pair.key
                                    editConfigValue = pair.value
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                    }
                    .listStyle(.inset(alternatesRowBackgrounds: true))
                }
            }
        }
        .task(id: subTab) {
            await reloadCurrentTab()
        }
    }

    private func reloadCurrentTab() async {
        guard let connID = appState.selectedProfileID else { return }
        let dbIdx = appState.currentRedisDBIndex
        isLoading = true
        statusNotice = nil
        defer { isLoading = false }
        switch subTab {
        case .cluster:
            clusterInfoText = (try? await appState.backend.executeRedisCommand(connectionId: connID, dbIndex: dbIdx, command: "CLUSTER INFO")) ?? ""
            clusterNodesText = (try? await appState.backend.executeRedisCommand(connectionId: connID, dbIndex: dbIdx, command: "CLUSTER NODES")) ?? ""
            statusNotice = clusterNodesText.isEmpty ? "当前实例可能为单机/哨兵模式" : "已加载集群节点拓扑"
        case .acl:
            aclWhoami = ((try? await appState.backend.executeRedisCommand(connectionId: connID, dbIndex: dbIdx, command: "ACL WHOAMI")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if let raw = try? await appState.backend.executeRedisCommand(connectionId: connID, dbIndex: dbIdx, command: "ACL LIST") {
                if let data = raw.data(using: .utf8),
                   let arr = try? JSONSerialization.jsonObject(with: data) as? [String]
                {
                    aclRules = arr
                } else {
                    aclRules = raw.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                }
            } else {
                aclRules = []
            }
            statusNotice = "共 \(aclRules.count) 条 ACL 规则"
        case .config:
            if let raw = try? await appState.backend.executeRedisCommand(connectionId: connID, dbIndex: dbIdx, command: "CONFIG GET *") {
                var pairs: [(String, String)] = []
                if let data = raw.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                {
                    pairs = obj.map { ($0.key, "\($0.value)") }.sorted { $0.0 < $1.0 }
                } else if let data = raw.data(using: .utf8),
                          let arr = try? JSONSerialization.jsonObject(with: data) as? [Any]
                {
                    var i = 0
                    while i + 1 < arr.count {
                        pairs.append(("\(arr[i])", "\(arr[i + 1])"))
                        i += 2
                    }
                    pairs.sort { $0.0 < $1.0 }
                }
                configPairs = pairs
                statusNotice = "共 \(pairs.count) 项配置参数"
            } else {
                configPairs = []
                statusNotice = "CONFIG GET 失败或无权限"
            }
        }
    }

    private func applyConfigSet() async {
        guard let connID = appState.selectedProfileID, !editConfigKey.isEmpty else { return }
        guard !appState.isReadOnlyConnection(connID) else { return }
        do {
            _ = try await appState.backend.executeRedisCommand(
                connectionId: connID,
                dbIndex: appState.currentRedisDBIndex,
                command: "CONFIG SET \(escapeRedisArg(editConfigKey)) \(escapeRedisArg(editConfigValue))"
            )
            statusNotice = "已更新配置 \(editConfigKey)"
            editConfigKey = ""
            editConfigValue = ""
            await reloadCurrentTab()
        } catch {
            statusNotice = "CONFIG SET 失败：\(appState.formatError(error))"
        }
    }
}

// MARK: - 7. Redis Stream 消费者组与 Pending 检视弹窗 (M4-04)

struct RedisStreamGroupsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState
    let key: String
    let keyRawBase64: String?

    @State private var groups: [RedisStreamGroupInfo] = []
    @State private var selectedGroupName: String? = nil
    @State private var consumers: [RedisStreamConsumerInfo] = []
    @State private var pendingEntries: [RedisStreamPendingEntryInfo] = []
    @State private var isLoading: Bool = false
    @State private var errorText: String? = nil

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Stream 消费者组与 Pending — \(key)", systemImage: "person.3.sequence.fill")
                    .font(.headline)
                Spacer()
                Button("刷新") { Task { await loadGroups() } }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.small)
            }
            .padding(12)
            .background(.bar)
            Divider()

            if let errorText {
                Text(errorText).font(.caption).foregroundStyle(.red).padding(8)
            }

            HSplitView {
                VStack(alignment: .leading, spacing: 6) {
                    Text("消费者组 (XINFO GROUPS)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.top, 8)
                    if groups.isEmpty {
                        ContentUnavailableView("暂无消费者组", systemImage: "tray")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        List(groups, selection: $selectedGroupName) { g in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(g.name).font(.callout.monospaced().weight(.semibold))
                                HStack(spacing: 8) {
                                    Text("消费者: \(g.consumers)")
                                    Text("Pending: \(g.pending)").foregroundStyle(g.pending > 0 ? .orange : .secondary)
                                    if let lag = g.lag {
                                        Text("Lag: \(lag)")
                                    }
                                }
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                Text("Last ID: \(g.lastDeliveredId)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                            }
                            .tag(g.name)
                        }
                        .listStyle(.inset)
                    }
                }
                .frame(minWidth: 260)

                VStack(alignment: .leading, spacing: 8) {
                    if let gName = selectedGroupName {
                        Text("组「\(gName)」消费者 (\(consumers.count)) 与 Pending 消息 (\(pendingEntries.count))")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.top, 8)
                        GroupBox("消费者 (XINFO CONSUMERS)") {
                            if consumers.isEmpty {
                                Text("暂无消费者").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                ForEach(consumers) { c in
                                    HStack {
                                        Text(c.name).font(.caption.monospaced().weight(.medium))
                                        Spacer()
                                        Text("Pending: \(c.pending)").font(.caption2.monospacedDigit())
                                        Text("Idle: \(c.idleMs) ms").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 10)

                        Text("Pending 列表 (XPENDING)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                        List(pendingEntries) { p in
                            HStack {
                                Text(p.id).font(.caption.monospaced().weight(.semibold))
                                Text(p.consumer).font(.caption.monospaced()).foregroundStyle(.blue)
                                Spacer()
                                Text("投递 \(p.deliveries) 次 · 空闲 \(p.idleMs) ms")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .listStyle(.inset)
                    } else {
                        ContentUnavailableView("请选择左侧消费者组", systemImage: "sidebar.left")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(minWidth: 360)
            }
        }
        .frame(minWidth: 720, minHeight: 460)
        .task { await loadGroups() }
        .onChange(of: selectedGroupName) { _, newGroup in
            if let g = newGroup {
                Task { await loadGroupDetail(group: g) }
            }
        }
    }

    private func loadGroups() async {
        guard let connID = appState.selectedProfileID else { return }
        isLoading = true
        errorText = nil
        defer { isLoading = false }
        do {
            groups = try await appState.backend.redisGetStreamGroups(
                connectionId: connID,
                dbIndex: appState.currentRedisDBIndex,
                key: key,
                keyRawBase64: keyRawBase64
            )
            if selectedGroupName == nil, let first = groups.first?.name {
                selectedGroupName = first
                await loadGroupDetail(group: first)
            }
        } catch {
            errorText = appState.formatError(error)
        }
    }

    private func loadGroupDetail(group: String) async {
        guard let connID = appState.selectedProfileID else { return }
        let dbIdx = appState.currentRedisDBIndex
        do {
            consumers = try await appState.backend.redisGetStreamConsumers(
                connectionId: connID,
                dbIndex: dbIdx,
                key: key,
                keyRawBase64: keyRawBase64,
                group: group
            )
            let pending = try await appState.backend.redisGetStreamPending(
                connectionId: connID,
                dbIndex: dbIdx,
                key: key,
                keyRawBase64: keyRawBase64,
                group: group,
                cursor: nil,
                consumer: nil
            )
            pendingEntries = pending.entries
        } catch {
            errorText = appState.formatError(error)
        }
    }
}

// MARK: - 8. 集合单个元素解码预览弹窗 (M4-06)

struct RedisElementDecoderRequest: Identifiable {
    let id = UUID()
    let title: String
    let valueText: String
    let rawBase64: String?
}

struct RedisElementDecoderSheet: View {
    @Environment(\.dismiss) private var dismiss
    let request: RedisElementDecoderRequest

    @State private var decoder: RedisValueDecoder = .none

    private var renderedText: String {
        if decoder == .none {
            if let data = request.valueText.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data),
               let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
               let str = String(data: pretty, encoding: .utf8)
            {
                return str
            }
            return request.valueText
        }
        let input: String = {
            switch decoder {
            case .gzip, .zlib, .deflate, .protobuf, .msgpack:
                if let b64 = request.rawBase64, !b64.isEmpty { return b64 }
                return request.valueText
            default:
                return request.valueText
            }
        }()
        switch decoder.decode(input) {
        case .success(let decoded): return decoded
        case .failure(let err): return "解码失败：\(err.localizedDescription)"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Label("元素解码预览 — \(request.title)", systemImage: "wand.and.stars")
                    .font(.headline)
                Spacer()
                Picker("解码器", selection: $decoder) {
                    ForEach(RedisValueDecoder.allCases) { d in
                        Text(d.rawValue).tag(d)
                    }
                }
                .frame(width: 170)
                .controlSize(.small)
                Button("复制") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(renderedText, forType: .string)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.small)
            }
            .padding(12)
            .background(.bar)
            Divider()
            ScrollView {
                Text(renderedText)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
        .frame(minWidth: 560, minHeight: 380)
    }
}
