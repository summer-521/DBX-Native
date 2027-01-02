import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 原生密码输入框：关闭系统网站密码自动填充（避免弹出英文 "Passwords..." 浮窗）
private struct PlainSecureField: NSViewRepresentable {
    var placeholder: String
    @Binding var text: String

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSSecureTextField {
        let field = NSSecureTextField()
        field.placeholderString = placeholder
        field.delegate = context.coordinator
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.alignment = .right
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.contentType = nil
        field.stringValue = text
        return field
    }

    func updateNSView(_ nsView: NSSecureTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PlainSecureField
        init(_ parent: PlainSecureField) { self.parent = parent }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSSecureTextField else { return }
            parent.text = field.stringValue
        }
    }
}

/// 带显隐切换按钮的原生密码输入框
private struct RevealablePasswordField: View {
    var placeholder: String
    @Binding var text: String
    @State private var isRevealed: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            if isRevealed {
                TextField("", text: $text, prompt: Text(placeholder))
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(.trailing)
                    .frame(minWidth: 150)
            } else {
                PlainSecureField(placeholder: placeholder, text: $text)
                    .frame(minWidth: 150)
            }
            Button {
                isRevealed.toggle()
            } label: {
                Image(systemName: isRevealed ? "eye.slash" : "eye")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isRevealed ? "隐藏密码" : "显示密码")
            .accessibilityLabel(isRevealed ? "隐藏密码" : "显示密码")
        }
    }
}

struct ConnectionEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState

    @State private var name: String = ""
    @State private var engine: DatabaseEngine = .mysql
    @State private var host: String = "127.0.0.1"
    @State private var portText: String = "3306"
    @State private var username: String = "root"
    @State private var password: String = ""
    @State private var database: String = ""
    @State private var useTLS: Bool = false
    @State private var tlsMode: String = "require"
    @State private var tlsInsecure: Bool = false
    @State private var pgDisableSSL: Bool = false
    @State private var caCertPath: String = ""
    @State private var clientCertPath: String = ""
    @State private var clientKeyPath: String = ""
    @State private var legacyTLS: Bool = false
    @State private var selectedGroupID: String = ""
    @State private var environment: ConnectionEnvironment = .none
    @State private var isReadOnly: Bool = false
    @State private var uriInput: String = ""
    @State private var uriParseHint: String? = nil
    @State private var suppressEngineDefaults: Bool = false

    private var canTestOrSave: Bool {
        if engine.isLocalFile {
            return !database.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if engine == .redis {
            switch redisMode {
            case .standalone:
                return !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .cluster:
                return !redisNodes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .sentinel:
                return !redisNodes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && !redisSentinelMaster.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
        return !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // Redis 集群 / 哨兵配置
    @State private var redisMode: RedisConnectionMode = .standalone
    @State private var redisNodes: String = ""
    @State private var redisSentinelMaster: String = ""
    @State private var redisSentinelUsername: String = ""
    @State private var redisSentinelPassword: String = ""
    @State private var redisSentinelTLS: Bool = false
    @State private var redisKeySeparator: String = ":"
    @State private var redisDBAliasesText: String = ""

    // SSH 跳板机配置
    @State private var sshEnabled: Bool = false
    @State private var sshHost: String = ""
    @State private var sshPortText: String = "22"
    @State private var sshUsername: String = "root"
    @State private var sshPassword: String = ""
    @State private var sshPrivateKeyPath: String = ""
    @State private var sshPassphrase: String = ""
    @State private var sshProxyJump: String = ""
    @State private var sshConfigHosts: [SSHConfigHost] = []

    // HTTP 隧道配置
    @State private var httpTunnelEnabled: Bool = false
    @State private var httpTunnelMode: HTTPTunnelMode = .dbx
    @State private var httpTunnelURL: String = ""
    @State private var httpTunnelToken: String = ""

    // 高级连接参数
    @State private var connectTimeoutText: String = "10"
    @State private var keepaliveText: String = "0"
    @State private var initScript: String = ""
    @State private var extraParams: String = ""

    @State private var testResult: String?
    @State private var testFailed: Bool = false
    @State private var isTesting: Bool = false
    @State private var sshHostKeyPrompt: SSHHostKeyPrompt?
    @State private var visibleDatabases: [String]? = nil
    @State private var showSystemDatabases: Bool = false
    @State private var showVisibleDatabasesPicker: Bool = false

    @FocusState private var focusedField: Field?
    @State private var activeTab: EditorTab = .general

    private enum Field {
        case name, host
    }

    private enum EditorTab: String, CaseIterable, Identifiable {
        case general = "常规"
        case ssl = "SSL / TLS"
        case tunnel = "SSH 与隧道"
        case advanced = "高级"

        var id: String { rawValue }
    }

    private var isEditing: Bool {
        appState.editingProfile != nil
    }

    private func tabLabel(for tab: EditorTab) -> String {
        switch tab {
        case .general:
            return tab.rawValue
        case .ssl:
            return useTLS ? "\(tab.rawValue) •" : tab.rawValue
        case .tunnel:
            return (sshEnabled || httpTunnelEnabled) ? "\(tab.rawValue) •" : tab.rawValue
        case .advanced:
            let hasCustom = !extraParams.isEmpty || !initScript.isEmpty || (connectTimeoutText != "10" && !connectTimeoutText.isEmpty)
            return hasCustom ? "\(tab.rawValue) •" : tab.rawValue
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(isEditing ? "编辑数据库连接" : "新建数据库连接", systemImage: engine.systemImage)
                    .font(.title3.weight(.semibold))
                Spacer()
                if !engine.isLocalFile {
                    Picker("", selection: $activeTab) {
                        ForEach(EditorTab.allCases) { tab in
                            Text(tabLabel(for: tab)).tag(tab)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(width: 300)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 12)

            Divider()

            Form {
                if engine.isLocalFile || activeTab == .general {
                    if !isEditing {
                        Section("从连接串快速解析") {
                            HStack(spacing: 8) {
                                TextField(
                                    "连接串 URI",
                                    text: $uriInput,
                                    prompt: Text("mysql://user:pass@host:3306/db 或 postgres:// / redis://")
                                )
                                .onSubmit {
                                    parseConnectionURI()
                                }
                                Button("解析填入") {
                                    parseConnectionURI()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(uriInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                            if let uriParseHint {
                                Text(uriParseHint)
                                    .font(.caption)
                                    .foregroundStyle(uriParseHint.hasPrefix("已解析") ? .green : .orange)
                            }
                        }
                    }

                    Section("基本配置") {
                        Picker("数据库类型", selection: $engine) {
                            ForEach(DatabaseEngine.allCases) { item in
                                Label(item.displayName, systemImage: item.systemImage)
                                    .tag(item)
                            }
                        }
                        .onChange(of: engine) { _, newValue in
                            if newValue.isLocalFile {
                                activeTab = .general
                            }
                            if suppressEngineDefaults {
                                suppressEngineDefaults = false
                                return
                            }
                            guard !isEditing else { return }
                            portText = String(newValue.defaultPort)
                            if newValue == .postgresql && username == "root" {
                                username = "postgres"
                            } else if newValue == .redis {
                                username = ""
                                database = "0"
                            } else if newValue == .sqlite {
                                host = ""
                                username = ""
                                password = ""
                                useTLS = false
                                sshEnabled = false
                                if database == "0" { database = "" }
                            } else if host.isEmpty {
                                host = "127.0.0.1"
                                if username.isEmpty {
                                    username = newValue == .postgresql ? "postgres" : "root"
                                }
                            }
                        }

                        TextField("连接名称", text: $name, prompt: Text(engine == .sqlite ? "例如：本地应用 SQLite" : "例如：本地开发 MySQL"))
                            .focused($focusedField, equals: .name)
                        if !appState.connectionGroups.isEmpty {
                            Picker("分组", selection: $selectedGroupID) {
                                Text("无分组").tag("")
                                ForEach(appState.connectionGroups) { group in
                                    Text(group.name).tag(group.id)
                                }
                            }
                        }
                        if engine.isLocalFile {
                            HStack(spacing: 8) {
                                TextField("数据库文件", text: $database, prompt: Text("/path/to/app.db 或 :memory:"))
                                    .focused($focusedField, equals: .host)
                                Button("选择文件…") {
                                    pickSQLiteFile()
                                }
                                Button("新建…") {
                                    createSQLiteFile()
                                }
                            }
                            HStack(spacing: 8) {
                                Text("支持 .db / .sqlite / .sqlite3 文件，也可直接拖入主窗口打开")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("使用内存库 (:memory:)") {
                                    database = ":memory:"
                                    if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        name = "SQLite 内存库"
                                    }
                                }
                                .buttonStyle(.link)
                                .font(.caption)
                            }
                        } else {
                            if engine == .redis {
                                Picker("Redis 部署模式", selection: $redisMode) {
                                    ForEach(RedisConnectionMode.allCases) { mode in
                                        Text(mode.displayName).tag(mode)
                                    }
                                }
                                if redisMode == .cluster || redisMode == .sentinel {
                                    TextField(
                                        redisMode == .cluster ? "集群节点列表" : "哨兵节点列表",
                                        text: $redisNodes,
                                        prompt: Text(redisMode == .cluster ? "10.0.0.1:7000,10.0.0.2:7001" : "10.0.0.1:26379,10.0.0.2:26379")
                                    )
                                }
                                if redisMode == .sentinel {
                                    TextField("Master 名称", text: $redisSentinelMaster, prompt: Text("例如：mymaster"))
                                    TextField("Sentinel 用户名", text: $redisSentinelUsername, prompt: Text("ACL 用户名，无则留空"))
                                    LabeledContent("Sentinel 密码") {
                                        RevealablePasswordField(placeholder: "无密码可留空（存入钥匙串）", text: $redisSentinelPassword)
                                    }
                                    Toggle("Sentinel 节点独立启用 TLS", isOn: $redisSentinelTLS)
                                }
                            }
                            if engine != .redis || redisMode == .standalone {
                                HStack {
                                    TextField("主机地址", text: $host)
                                        .focused($focusedField, equals: .host)
                                    TextField("端口", text: $portText)
                                        .frame(width: 90)
                                }
                            }
                            TextField("用户名", text: $username)
                            LabeledContent("密码") {
                                RevealablePasswordField(placeholder: "将安全存入 macOS 钥匙串", text: $password)
                            }
                            if engine != .redis || redisMode != .cluster {
                                TextField(
                                    engine == .redis ? "库编号（0-15）" : "默认数据库",
                                    text: $database
                                )
                            }
                        }
                    }

                    Section("安全与环境标识") {
                        Picker("环境标识", selection: $environment) {
                            ForEach(ConnectionEnvironment.allCases) { env in
                                HStack(spacing: 6) {
                                    if env != .none {
                                        Circle()
                                            .fill(env.tintColor)
                                            .frame(width: 7, height: 7)
                                    }
                                    Text(env.displayName)
                                }
                                .tag(env)
                            }
                        }
                        .pickerStyle(.segmented)

                        Toggle("只读保护模式（阻止写入、修改与删除操作）", isOn: $isReadOnly)
                    }
                } else if activeTab == .ssl {
                    Section("TLS / SSL 加密") {
                        Toggle("启用 TLS / SSL 加密连接", isOn: $useTLS)
                        if !useTLS && engine == .postgresql {
                            Toggle("强制禁用 SSL (sslmode=disable)", isOn: $pgDisableSSL)
                        }
                        if useTLS {
                            if engine.isSQL {
                                Picker("TLS 校验模式", selection: $tlsMode) {
                                    Text("Require（仅加密，不校验证书）").tag("require")
                                    Text("Verify-CA（校验 CA 证书链）").tag("verify-ca")
                                    Text("Verify-Full（校验 CA 与主机名）").tag("verify-full")
                                }
                            }
                            if engine == .redis {
                                Toggle("跳过证书校验（允许自签名证书 #insecure）", isOn: $tlsInsecure)
                            }
                            HStack(spacing: 6) {
                                TextField("自定义 CA 证书 (PEM)", text: $caCertPath, prompt: Text("可选，留空使用系统根证书"))
                                Button("选择…") { pickCertFile(into: $caCertPath) }
                            }
                            HStack(spacing: 6) {
                                TextField("客户端证书 (mTLS Cert)", text: $clientCertPath, prompt: Text("可选，双向认证客户端证书"))
                                Button("选择…") { pickCertFile(into: $clientCertPath) }
                            }
                            HStack(spacing: 6) {
                                TextField("客户端私钥 (mTLS Key)", text: $clientKeyPath, prompt: Text("可选，双向认证客户端私钥"))
                                Button("选择…") { pickCertFile(into: $clientKeyPath) }
                            }
                            if engine == .postgresql {
                                Toggle("兼容旧版 TLS 协议 (legacy_tls)", isOn: $legacyTLS)
                            }
                        }
                    }
                } else if activeTab == .tunnel {
                    Section("SSH 跳板机隧道") {
                        Toggle("启用 SSH 隧道", isOn: $sshEnabled)
                            .onChange(of: sshEnabled) { _, on in
                                if on { httpTunnelEnabled = false }
                            }
                        if sshEnabled {
                            if !sshConfigHosts.isEmpty {
                                HStack {
                                    Text("从 ~/.ssh/config 快速填入")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Menu("选择 SSH 主机 (\(sshConfigHosts.count))") {
                                        ForEach(sshConfigHosts) { item in
                                            Button {
                                                sshHost = item.hostName
                                                sshPortText = String(item.port)
                                                if let user = item.user, !user.isEmpty {
                                                    sshUsername = user
                                                }
                                                if let keyPath = item.identityFile, !keyPath.isEmpty {
                                                    sshPrivateKeyPath = keyPath
                                                }
                                            } label: {
                                                Text("\(item.alias)  (\(item.user.map { "\($0)@" } ?? "")\(item.hostName):\(item.port))")
                                            }
                                        }
                                    }
                                    .controlSize(.small)
                                }
                            }
                            HStack {
                                TextField("SSH 主机", text: $sshHost, prompt: Text("例如：bastion.example.com"))
                                TextField("端口", text: $sshPortText)
                                    .frame(width: 80)
                            }
                            TextField("SSH 用户名", text: $sshUsername)
                            LabeledContent("SSH 密码") {
                                RevealablePasswordField(placeholder: "可选（使用私钥或 SSH Agent 时留空）", text: $sshPassword)
                            }
                            HStack {
                                TextField("私钥文件路径", text: $sshPrivateKeyPath, prompt: Text("例如：~/.ssh/id_ed25519"))
                                Button("选择…") {
                                    pickPrivateKeyFile()
                                }
                            }
                            if !sshPrivateKeyPath.isEmpty {
                                LabeledContent("私钥口令") {
                                    RevealablePasswordField(placeholder: "无口令或已加入 SSH Agent 可留空", text: $sshPassphrase)
                                }
                            }
                            TextField("ProxyJump 多跳链", text: $sshProxyJump, prompt: Text("可选，例如：ops@jump1:22,jump2"))
                            Text("提示：支持 ~/.ssh/config 自动解析多跳 ProxyJump、SSH Agent 免密与 PAM keyboard-interactive。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Section("HTTP 隧道") {
                        Toggle("启用 HTTP 隧道", isOn: $httpTunnelEnabled)
                            .onChange(of: httpTunnelEnabled) { _, on in
                                if on { sshEnabled = false }
                            }
                        if httpTunnelEnabled {
                            Picker("隧道协议", selection: $httpTunnelMode) {
                                ForEach(HTTPTunnelMode.allCases) { m in
                                    Text(m.displayName).tag(m)
                                }
                            }
                            TextField("隧道端点 URL", text: $httpTunnelURL, prompt: Text("https://example.com/ntunnel_mysql.php"))
                            if httpTunnelMode == .dbx {
                                LabeledContent("访问令牌 Token") {
                                    RevealablePasswordField(placeholder: "可选（存入钥匙串）", text: $httpTunnelToken)
                                }
                            }
                        }
                    }
                } else if activeTab == .advanced {
                    if engine == .redis {
                        Section("Redis 显示偏好") {
                            TextField("Key 树分隔符", text: $redisKeySeparator, prompt: Text(":"))
                            TextField("库别名（如 0=缓存,1=会话）", text: $redisDBAliasesText, prompt: Text("0=Cache,1=Session"))
                        }
                    }

                    Section("高级连接选项") {
                        HStack(spacing: 12) {
                            TextField("连接超时 (秒)", text: $connectTimeoutText, prompt: Text("10"))
                            TextField("保活心跳 (秒)", text: $keepaliveText, prompt: Text("0 表示默认"))
                        }
                        TextField("自定义 URL 参数", text: $extraParams, prompt: Text("例如：application_name=DBX&timezone=UTC"))
                        if engine.isSQL {
                            TextField("初始化 SQL (init_script)", text: $initScript, prompt: Text("可选，分号分隔，建连后自动执行"))
                        }
                    }
                }
            }
            .formStyle(.grouped)

            if let testResult {
                HStack(spacing: 6) {
                    Image(systemName: testFailed ? "xmark.circle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(testFailed ? .red : .green)
                    Text(testResult)
                        .font(.callout)
                        .foregroundStyle(testFailed ? .red : .secondary)
                        .lineLimit(3)
                        .textSelection(.enabled)
                    Spacer()
                    if testFailed {
                        Button("复制") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(testResult, forType: .string)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
            }

            Divider()

            HStack {
                Button {
                    if !uriInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && uriParseHint == nil {
                        parseConnectionURI()
                    }
                    Task { await runTest() }
                } label: {
                    if isTesting {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("测试连接")
                    }
                }
                .disabled(isTesting || !canTestOrSave)

                if !engine.isLocalFile {
                    Button {
                        showVisibleDatabasesPicker = true
                    } label: {
                        if let list = visibleDatabases {
                            Text("数据库 (\(list.count))")
                        } else {
                            Text("数据库")
                        }
                    }
                    .disabled(isTesting || !canTestOrSave)
                    .help("选择要在侧边栏显示的数据库")
                }

                Spacer()

                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)

                if !isEditing {
                    Button("仅保存") {
                        saveCurrentProfile(autoConnect: false)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!canTestOrSave)

                    Button("保存并连接") {
                        saveCurrentProfile(autoConnect: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canTestOrSave)
                } else {
                    Button("保存") {
                        saveCurrentProfile(autoConnect: false)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canTestOrSave)
                }
            }
            .padding(16)
        }
        .frame(width: 580, height: 560)
        .onChange(of: host) { _, _ in testResult = nil }
        .onChange(of: portText) { _, _ in testResult = nil }
        .onChange(of: username) { _, _ in testResult = nil }
        .onChange(of: password) { _, _ in testResult = nil }
        .onChange(of: useTLS) { _, _ in testResult = nil }
        .onChange(of: sshHost) { _, _ in testResult = nil }
        .onAppear {
            sshConfigHosts = SSHConfigParser.loadDefaultHosts()
            if let existing = appState.editingProfile {
                name = existing.name
                engine = existing.engine
                host = existing.host
                portText = String(existing.port)
                username = existing.username
                password = KeychainService.loadPassword(account: existing.id)
                database = existing.database
                useTLS = existing.useTLS
                pgDisableSSL = !existing.useTLS && existing.tlsMode == "disable"
                tlsMode = existing.tlsMode == "disable" ? "require" : existing.tlsMode
                tlsInsecure = existing.tlsInsecure
                caCertPath = existing.caCertPath
                clientCertPath = existing.clientCertPath
                clientKeyPath = existing.clientKeyPath
                legacyTLS = existing.legacyTLS
                connectTimeoutText = String(existing.connectTimeoutSeconds > 0 ? existing.connectTimeoutSeconds : 10)
                keepaliveText = String(max(0, existing.keepaliveSeconds))
                initScript = existing.initScript
                extraParams = existing.extraParams
                visibleDatabases = existing.visibleDatabases
                showSystemDatabases = existing.showSystemDatabases
                selectedGroupID = existing.groupID ?? ""
                environment = existing.environment
                isReadOnly = existing.isReadOnly
                redisMode = existing.redisMode
                redisNodes = existing.redisNodes
                redisSentinelMaster = existing.redisSentinelMaster
                redisSentinelUsername = existing.redisSentinelUsername
                redisSentinelTLS = existing.redisSentinelTLS ?? existing.useTLS
                redisSentinelPassword = KeychainService.loadPassword(account: "\(existing.id)::redis_sentinel")
                redisKeySeparator = existing.redisKeySeparator.isEmpty ? ":" : existing.redisKeySeparator
                redisDBAliasesText = existing.redisDBAliases
                    .sorted(by: { (Int($0.key) ?? 0) < (Int($1.key) ?? 0) })
                    .map { "\($0.key)=\($0.value)" }
                    .joined(separator: ",")
                if let ssh = existing.sshTunnel {
                    sshEnabled = ssh.enabled
                    sshHost = ssh.host
                    sshPortText = String(ssh.port)
                    sshUsername = ssh.username
                    sshPrivateKeyPath = ssh.privateKeyPath
                    sshProxyJump = ssh.proxyJump
                    sshPassword = KeychainService.loadPassword(account: "\(existing.id)::ssh")
                    sshPassphrase = KeychainService.loadPassword(account: "\(existing.id)::ssh_passphrase")
                }
                if let ht = existing.httpTunnel {
                    httpTunnelEnabled = ht.enabled
                    httpTunnelMode = ht.mode
                    httpTunnelURL = ht.url
                    httpTunnelToken = KeychainService.loadPassword(account: "\(existing.id)::http_tunnel_token")
                }
            } else {
                selectedGroupID = appState.creatingConnectionGroupID ?? ""
            }
            focusedField = .name
        }
        .sheet(isPresented: $showVisibleDatabasesPicker) {
            let draftProfile = buildProfile()
            let canReuseExisting = appState.editingProfile != nil
                && appState.connectedIDs.contains(draftProfile.id)
                && !(appState.databasesByConnection[draftProfile.id] ?? []).isEmpty
                && appState.editingProfile?.engine == draftProfile.engine
                && appState.editingProfile?.host == draftProfile.host
                && appState.editingProfile?.port == draftProfile.port
                && appState.editingProfile?.username == draftProfile.username
            VisibleDatabasesSheet(
                appState: appState,
                connection: draftProfile,
                initialVisibleDatabases: visibleDatabases,
                initialShowSystemDatabases: showSystemDatabases,
                customLoader: canReuseExisting ? nil : {
                    try await appState.probeDatabases(
                        profile: draftProfile,
                        password: password,
                        sshPassword: sshPassword,
                        sshPassphrase: sshPassphrase,
                        redisSentinelPassword: (engine == .redis && redisMode == .sentinel) ? redisSentinelPassword : nil
                    )
                },
                onSaveOverride: { selected, showSys in
                    visibleDatabases = selected
                    showSystemDatabases = showSys
                }
            )
        }
        .alert(
            sshHostKeyPrompt?.isChanged == true ? "SSH 主机指纹已变更" : "确认 SSH 主机指纹",
            isPresented: Binding(
                get: { sshHostKeyPrompt != nil },
                set: { if !$0 { sshHostKeyPrompt = nil } }
            ),
            presenting: sshHostKeyPrompt
        ) { prompt in
            Button("取消", role: .cancel) {
                sshHostKeyPrompt = nil
                testFailed = true
                testResult = "已取消：未信任 SSH 主机指纹"
            }
            Button(
                prompt.isChanged ? "更新指纹并重试" : "信任并重试",
                role: prompt.isChanged ? .destructive : nil
            ) {
                sshHostKeyPrompt = nil
                do {
                    try appState.trustSSHHostKey(prompt)
                    Task { await runTest() }
                } catch {
                    testFailed = true
                    testResult = "保存 SSH 主机指纹失败：\(appState.formatError(error))"
                }
            }
        } message: { prompt in
            if let prev = prompt.previousFingerprint {
                Text("警告：服务器 \(prompt.host):\(prompt.port)（\(prompt.algorithm)）的主机指纹已发生变化，可能存在中间人攻击。\n原指纹：\(prev)\n新指纹：\(prompt.fingerprint)")
            } else {
                Text("首次连接 SSH 主机 \(prompt.host):\(prompt.port)（\(prompt.algorithm)）。\nSHA-256 指纹：\(prompt.fingerprint)\n确认信任并保存该指纹后重新测试连接吗？")
            }
        }
    }

    private func pickCertFile(into binding: Binding<String>) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        if panel.runModal() == .OK, let url = panel.url {
            binding.wrappedValue = url.path
        }
    }

    private func pickSQLiteFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [
            UTType(filenameExtension: "db") ?? .data,
            UTType(filenameExtension: "sqlite") ?? .data,
            UTType(filenameExtension: "sqlite3") ?? .data,
            .database,
            .data,
        ]
        if panel.runModal() == .OK, let url = panel.url {
            database = url.path
            if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                name = url.deletingPathExtension().lastPathComponent
            }
        }
    }

    private func createSQLiteFile() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "local.sqlite"
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [
            UTType(filenameExtension: "sqlite") ?? .data,
            UTType(filenameExtension: "db") ?? .data,
            UTType(filenameExtension: "sqlite3") ?? .data,
        ]
        if panel.runModal() == .OK, let url = panel.url {
            database = url.path
            if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                name = url.deletingPathExtension().lastPathComponent
            }
        }
    }

    private func pickPrivateKeyFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        if panel.runModal() == .OK, let url = panel.url {
            sshPrivateKeyPath = url.path
        }
    }

    private func buildProfile() -> ConnectionProfile {
        let ssh: SSHTunnelProfile? = sshEnabled
            ? SSHTunnelProfile(
                enabled: true,
                host: sshHost,
                port: UInt16(sshPortText) ?? 22,
                username: sshUsername,
                privateKeyPath: sshPrivateKeyPath,
                proxyJump: sshProxyJump.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            : nil
        let http: HTTPTunnelProfile? = httpTunnelEnabled
            ? HTTPTunnelProfile(
                enabled: true,
                mode: httpTunnelMode,
                url: httpTunnelURL.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            : nil
        let profileID = appState.editingProfile?.id ?? UUID().uuidString
        let trimmedDB = database.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultName: String = {
            if engine.isLocalFile {
                if trimmedDB.caseInsensitiveCompare(":memory:") == .orderedSame {
                    return "SQLite 内存库"
                }
                let base = URL(fileURLWithPath: trimmedDB).deletingPathExtension().lastPathComponent
                return base.isEmpty ? "SQLite" : base
            }
            return "\(engine.displayName) @ \(host)"
        }()
        let effectiveTLSMode = (!useTLS && engine == .postgresql && pgDisableSSL) ? "disable" : tlsMode
        return ConnectionProfile(
            id: profileID,
            name: name.isEmpty ? defaultName : name,
            engine: engine,
            host: engine.isLocalFile ? "" : host,
            port: engine.isLocalFile ? 0 : (UInt16(portText) ?? engine.defaultPort),
            username: engine.isLocalFile ? "" : username,
            database: trimmedDB,
            useTLS: engine.isLocalFile ? false : useTLS,
            sshTunnel: engine.isLocalFile ? nil : ssh,
            httpTunnel: engine.isLocalFile ? nil : http,
            groupID: selectedGroupID.isEmpty ? nil : selectedGroupID,
            environment: environment,
            isReadOnly: isReadOnly,
            redisMode: engine == .redis ? redisMode : .standalone,
            redisNodes: engine == .redis ? redisNodes : "",
            redisSentinelMaster: engine == .redis ? redisSentinelMaster : "",
            redisSentinelUsername: engine == .redis ? redisSentinelUsername : "",
            redisSentinelTLS: (engine == .redis && redisMode == .sentinel) ? redisSentinelTLS : nil,
            redisKeySeparator: engine == .redis ? (redisKeySeparator.isEmpty ? ":" : redisKeySeparator) : ":",
            redisDBAliases: engine == .redis ? Self.parseRedisDBAliases(redisDBAliasesText) : [:],
            tlsMode: effectiveTLSMode,
            tlsInsecure: tlsInsecure,
            caCertPath: caCertPath.trimmingCharacters(in: .whitespacesAndNewlines),
            clientCertPath: clientCertPath.trimmingCharacters(in: .whitespacesAndNewlines),
            clientKeyPath: clientKeyPath.trimmingCharacters(in: .whitespacesAndNewlines),
            legacyTLS: legacyTLS,
            connectTimeoutSeconds: max(3, Int(connectTimeoutText.trimmingCharacters(in: .whitespaces)) ?? 10),
            keepaliveSeconds: max(0, Int(keepaliveText.trimmingCharacters(in: .whitespaces)) ?? 0),
            initScript: initScript,
            extraParams: extraParams.trimmingCharacters(in: .whitespacesAndNewlines),
            visibleDatabases: visibleDatabases,
            showSystemDatabases: showSystemDatabases
        )
    }

    private static func parseRedisDBAliases(_ raw: String) -> [String: String] {
        var result: [String: String] = [:]
        for part in raw.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == ";" }) {
            let pair = part.split(separator: "=", maxSplits: 1)
            if pair.count == 2 {
                let k = pair[0].trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "db", with: "", options: [.caseInsensitive, .anchored])
                let v = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !k.isEmpty && !v.isEmpty {
                    result[k] = v
                }
            }
        }
        return result
    }

    private func saveCurrentProfile(autoConnect: Bool) {
        if !uriInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && uriParseHint == nil {
            parseConnectionURI()
        }
        let profile = buildProfile()
        if httpTunnelEnabled && !httpTunnelToken.isEmpty {
            _ = KeychainService.savePassword(httpTunnelToken, account: "\(profile.id)::http_tunnel_token")
        } else {
            _ = KeychainService.deletePassword(account: "\(profile.id)::http_tunnel_token")
        }
        Task {
            await appState.saveConnection(
                profile,
                password: password,
                sshPassword: sshPassword,
                sshPassphrase: sshPassphrase,
                redisSentinelPassword: redisSentinelPassword,
                autoConnect: autoConnect
            )
            dismiss()
        }
    }

    private func parseConnectionURI() {
        var raw = uriInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.lowercased().hasPrefix("jdbc:") {
            raw = String(raw.dropFirst(5))
        }
        if raw.lowercased().hasPrefix("sqlite://") || raw.lowercased().hasPrefix("sqlite3://") {
            let path = raw
                .replacingOccurrences(of: "sqlite3://", with: "", options: [.caseInsensitive, .anchored])
                .replacingOccurrences(of: "sqlite://", with: "", options: [.caseInsensitive, .anchored])
            suppressEngineDefaults = true
            engine = .sqlite
            host = ""
            portText = "0"
            username = ""
            password = ""
            useTLS = false
            sshEnabled = false
            database = path.isEmpty ? ":memory:" : path
            if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                name = path == ":memory:" ? "SQLite 内存库" : URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            }
            uriParseHint = "已解析 SQLite 本地文件路径"
            return
        }
        guard let comps = URLComponents(string: raw),
              let scheme = comps.scheme?.lowercased(),
              let parsedHost = comps.host, !parsedHost.isEmpty
        else {
            uriParseHint = "无法解析，请确认格式如 mysql://user:pass@127.0.0.1:3306/db"
            return
        }

        let parsedEngine: DatabaseEngine
        var parsedTLS = false
        switch scheme {
        case "mysql", "mysql2":
            parsedEngine = .mysql
        case "mariadb":
            parsedEngine = .mariadb
        case "postgres", "postgresql":
            parsedEngine = .postgresql
        case "redis":
            parsedEngine = .redis
        case "rediss":
            parsedEngine = .redis
            parsedTLS = true
        default:
            uriParseHint = "不支持的协议：\(scheme)（支持 mysql / mariadb / postgres / redis）"
            return
        }
        if parsedEngine != engine {
            suppressEngineDefaults = true
            engine = parsedEngine
        }
        useTLS = parsedTLS
        if parsedTLS {
            tlsMode = "require"
        }

        host = parsedHost
        portText = String(comps.port ?? Int(engine.defaultPort))
        if let user = comps.user {
            username = user
        } else if engine == .redis {
            username = ""
        }
        if let pass = comps.password {
            password = pass
        }
        let pathDB = comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !pathDB.isEmpty {
            database = pathDB
        } else if engine == .redis {
            database = "0"
        }

        if let queryItems = comps.queryItems {
            var remainingParams: [String] = []
            for item in queryItems {
                let key = item.name.lowercased()
                let val = (item.value ?? "").lowercased()
                if (key == "ssl" || key == "tls") && (val == "true" || val == "1" || val == "require") {
                    useTLS = true
                    tlsMode = "require"
                } else if key == "sslmode" && !val.isEmpty {
                    switch val {
                    case "disable":
                        useTLS = false
                        pgDisableSSL = true
                    case "verify-full", "verify_identity":
                        useTLS = true
                        tlsMode = "verify-full"
                    case "verify-ca", "verify_ca":
                        useTLS = true
                        tlsMode = "verify-ca"
                    case "prefer":
                        useTLS = true
                        tlsMode = "require"
                    default:
                        useTLS = true
                        tlsMode = "require"
                    }
                } else if !item.name.isEmpty {
                    remainingParams.append(item.value.map { "\(item.name)=\($0)" } ?? item.name)
                }
            }
            if !remainingParams.isEmpty {
                extraParams = remainingParams.joined(separator: "&")
            }
        }

        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            name = pathDB.isEmpty ? "\(engine.displayName) @ \(parsedHost)" : "\(pathDB) @ \(parsedHost)"
        }
        uriParseHint = "已解析 \(engine.displayName) 连接配置（\(parsedHost):\(portText)）"
    }

    private func runTest() async {
        isTesting = true
        defer { isTesting = false }
        let outcome = await appState.testConnection(
            buildProfile(),
            password: password,
            sshPassword: sshPassword,
            sshPassphrase: sshPassphrase,
            redisSentinelPassword: (engine == .redis && redisMode == .sentinel) ? redisSentinelPassword : nil,
            httpTunnelToken: httpTunnelEnabled ? httpTunnelToken : nil
        )
        switch outcome {
        case .success(let msg):
            testFailed = false
            testResult = "连接成功：\(msg)"
        case .failure(let error):
            if let prompt = appState.extractSSHHostKeyPrompt(from: error) {
                testFailed = true
                testResult = "等待确认 SSH 主机指纹（\(prompt.host):\(prompt.port)）"
                sshHostKeyPrompt = prompt
                return
            }
            testFailed = true
            testResult = "连接失败：\(appState.formatError(error))"
        }
    }
}
