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
    @State private var selectedGroupID: String = ""
    @State private var environment: ConnectionEnvironment = .none
    @State private var isReadOnly: Bool = false
    @State private var uriInput: String = ""
    @State private var uriParseHint: String? = nil
    @State private var suppressEngineDefaults: Bool = false

    // Redis 集群 / 哨兵配置
    @State private var redisMode: RedisConnectionMode = .standalone
    @State private var redisNodes: String = ""
    @State private var redisSentinelMaster: String = ""
    @State private var redisSentinelPassword: String = ""

    // SSH 跳板机配置
    @State private var sshEnabled: Bool = false
    @State private var sshHost: String = ""
    @State private var sshPortText: String = "22"
    @State private var sshUsername: String = "root"
    @State private var sshPassword: String = ""
    @State private var sshPrivateKeyPath: String = ""
    @State private var sshPassphrase: String = ""
    @State private var sshConfigHosts: [SSHConfigHost] = []

    @State private var testResult: String?
    @State private var testFailed: Bool = false
    @State private var isTesting: Bool = false
    @State private var sshHostKeyPrompt: SSHHostKeyPrompt?
    @State private var visibleDatabases: [String]? = nil
    @State private var showSystemDatabases: Bool = false
    @State private var showVisibleDatabasesPicker: Bool = false

    @FocusState private var focusedField: Field?

    private enum Field {
        case name, host
    }

    private var isEditing: Bool {
        appState.editingProfile != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(isEditing ? "编辑数据库连接" : "新建数据库连接", systemImage: engine.systemImage)
                    .font(.title3.weight(.semibold))
                Spacer()
            }
            .padding(20)

            Form {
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
                        HStack {
                            TextField("主机地址", text: $host)
                                .focused($focusedField, equals: .host)
                            TextField("端口", text: $portText)
                                .frame(width: 90)
                        }
                        TextField("用户名", text: $username)
                        LabeledContent("密码") {
                            PlainSecureField(placeholder: "将安全存入 macOS 钥匙串", text: $password)
                                .frame(minWidth: 180)
                        }
                        TextField(
                            engine == .redis ? "库编号（0-15）" : "默认数据库",
                            text: $database
                        )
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
                                LabeledContent("Sentinel 密码") {
                                    PlainSecureField(placeholder: "无密码可留空（存入钥匙串）", text: $redisSentinelPassword)
                                        .frame(minWidth: 180)
                                }
                            }
                        }
                        Toggle("启用 TLS / SSL 加密连接", isOn: $useTLS)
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

                if !engine.isLocalFile {
                    Section("SSH 跳板机隧道") {
                    Toggle("启用 SSH 隧道", isOn: $sshEnabled)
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
                            PlainSecureField(placeholder: "可选（使用私钥或 SSH Agent 时留空）", text: $sshPassword)
                                .frame(minWidth: 180)
                        }
                        HStack {
                            TextField("私钥文件路径", text: $sshPrivateKeyPath, prompt: Text("例如：~/.ssh/id_ed25519"))
                            Button("选择…") {
                                pickPrivateKeyFile()
                            }
                        }
                        if !sshPrivateKeyPath.isEmpty {
                            LabeledContent("私钥口令") {
                                PlainSecureField(placeholder: "无口令或已加入 SSH Agent 可留空", text: $sshPassphrase)
                                    .frame(minWidth: 180)
                            }
                        }
                        Text("提示：未填写私钥口令或密码时，将自动尝试系统 SSH Agent（SSH_AUTH_SOCK）免密认证。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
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
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
            }

            Divider()

            HStack {
                Button {
                    Task { await runTest() }
                } label: {
                    if isTesting {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("测试连接")
                    }
                }
                .disabled(isTesting || (engine.isLocalFile ? database.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : host.isEmpty))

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
                    .disabled(isTesting || host.isEmpty)
                    .help("选择要在侧边栏显示的数据库")
                }

                Spacer()

                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)

                Button("保存") {
                    let profile = buildProfile()
                    Task {
                        await appState.saveConnection(
                            profile,
                            password: password,
                            sshPassword: sshPassword,
                            sshPassphrase: sshPassphrase,
                            redisSentinelPassword: redisSentinelPassword,
                            autoConnect: false
                        )
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(engine.isLocalFile ? database.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : host.isEmpty)
            }
            .padding(16)
        }
        .frame(width: 540, height: sshEnabled ? 680 : 580)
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
                tlsMode = existing.tlsMode
                tlsInsecure = existing.tlsInsecure
                visibleDatabases = existing.visibleDatabases
                showSystemDatabases = existing.showSystemDatabases
                selectedGroupID = existing.groupID ?? ""
                environment = existing.environment
                isReadOnly = existing.isReadOnly
                redisMode = existing.redisMode
                redisNodes = existing.redisNodes
                redisSentinelMaster = existing.redisSentinelMaster
                redisSentinelPassword = KeychainService.loadPassword(account: "\(existing.id)::redis_sentinel")
                if let ssh = existing.sshTunnel {
                    sshEnabled = ssh.enabled
                    sshHost = ssh.host
                    sshPortText = String(ssh.port)
                    sshUsername = ssh.username
                    sshPrivateKeyPath = ssh.privateKeyPath
                    sshPassword = KeychainService.loadPassword(account: "\(existing.id)::ssh")
                    sshPassphrase = KeychainService.loadPassword(account: "\(existing.id)::ssh_passphrase")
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
                privateKeyPath: sshPrivateKeyPath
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
            groupID: selectedGroupID.isEmpty ? nil : selectedGroupID,
            environment: environment,
            isReadOnly: isReadOnly,
            redisMode: engine == .redis ? redisMode : .standalone,
            redisNodes: engine == .redis ? redisNodes : "",
            redisSentinelMaster: engine == .redis ? redisSentinelMaster : "",
            tlsMode: tlsMode,
            tlsInsecure: tlsInsecure,
            visibleDatabases: visibleDatabases,
            showSystemDatabases: showSystemDatabases
        )
    }

    private func parseConnectionURI() {
        let raw = uriInput.trimmingCharacters(in: .whitespacesAndNewlines)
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
                    case "verify-full", "verify_identity":
                        useTLS = true
                        tlsMode = "verify-full"
                    case "verify-ca", "verify_ca":
                        useTLS = true
                        tlsMode = "verify-ca"
                    case "prefer":
                        useTLS = true
                        tlsMode = "prefer"
                    default:
                        useTLS = true
                        tlsMode = "require"
                    }
                }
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
            redisSentinelPassword: (engine == .redis && redisMode == .sentinel) ? redisSentinelPassword : nil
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
