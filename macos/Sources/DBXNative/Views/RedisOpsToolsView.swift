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

                Button("清空") {
                    messages.removeAll()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(messages.isEmpty)
            }
            .padding(10)
            .background(.bar)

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

                var entries: [RedisMemoryKeyEntry] = []
                for keyItem in collected {
                    try Task.checkCancellation()
                    let cmd = "MEMORY USAGE \(escapeRedisArg(keyItem.key))"
                    let raw = (try? await appState.backend.executeRedisCommand(
                        connectionId: connID,
                        dbIndex: dbIdx,
                        command: cmd
                    ))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
                    let bytes = Int64(raw) ?? 0
                    entries.append(RedisMemoryKeyEntry(
                        key: keyItem.key,
                        keyRawBase64: keyItem.keyRawBase64,
                        keyType: keyItem.keyType,
                        ttl: keyItem.ttl,
                        memoryBytes: max(0, bytes)
                    ))
                    scannedCount += 1
                    if scannedCount % 20 == 0 || scannedCount == collected.count {
                        results = entries.sorted { $0.memoryBytes > $1.memoryBytes }
                    }
                }
                results = entries.sorted { $0.memoryBytes > $1.memoryBytes }
            } catch is CancellationError {
                // Stopped by user
            } catch {
                errorText = appState.formatError(error)
            }
        }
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
