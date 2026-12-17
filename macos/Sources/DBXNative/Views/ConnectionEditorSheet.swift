import AppKit
import SwiftUI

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
    @State private var selectedGroupID: String = ""

    // SSH 跳板机配置
    @State private var sshEnabled: Bool = false
    @State private var sshHost: String = ""
    @State private var sshPortText: String = "22"
    @State private var sshUsername: String = "root"
    @State private var sshPassword: String = ""
    @State private var sshPrivateKeyPath: String = ""
    @State private var sshPassphrase: String = ""

    @State private var testResult: String?
    @State private var testFailed: Bool = false
    @State private var isTesting: Bool = false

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
                Section("基本配置") {
                    Picker("数据库类型", selection: $engine) {
                        ForEach(DatabaseEngine.allCases) { item in
                            Label(item.displayName, systemImage: item.systemImage)
                                .tag(item)
                        }
                    }
                    .onChange(of: engine) { _, newValue in
                        guard !isEditing else { return }
                        portText = String(newValue.defaultPort)
                        if newValue == .postgresql && username == "root" {
                            username = "postgres"
                        } else if newValue == .redis {
                            username = ""
                            database = "0"
                        }
                    }

                    TextField("连接名称", text: $name, prompt: Text("例如：本地开发 MySQL"))
                        .focused($focusedField, equals: .name)
                    if !appState.connectionGroups.isEmpty {
                        Picker("分组", selection: $selectedGroupID) {
                            Text("无分组").tag("")
                            ForEach(appState.connectionGroups) { group in
                                Text(group.name).tag(group.id)
                            }
                        }
                    }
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
                    Toggle("启用 TLS / SSL 加密连接", isOn: $useTLS)
                }

                Section("SSH 跳板机隧道") {
                    Toggle("启用 SSH 隧道", isOn: $sshEnabled)
                    if sshEnabled {
                        HStack {
                            TextField("SSH 主机", text: $sshHost, prompt: Text("例如：bastion.example.com"))
                            TextField("端口", text: $sshPortText)
                                .frame(width: 80)
                        }
                        TextField("SSH 用户名", text: $sshUsername)
                        LabeledContent("SSH 密码") {
                            PlainSecureField(placeholder: "可选（使用私钥时可留空）", text: $sshPassword)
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
                                PlainSecureField(placeholder: "无口令可留空", text: $sshPassphrase)
                                    .frame(minWidth: 180)
                            }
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
                .disabled(isTesting || host.isEmpty)

                Spacer()

                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)

                Button("保存并连接") {
                    let profile = buildProfile()
                    Task {
                        await appState.saveConnection(
                            profile,
                            password: password,
                            sshPassword: sshPassword,
                            sshPassphrase: sshPassphrase
                        )
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(host.isEmpty)
            }
            .padding(16)
        }
        .frame(width: 520, height: sshEnabled ? 620 : 480)
        .onAppear {
            if let existing = appState.editingProfile {
                name = existing.name
                engine = existing.engine
                host = existing.host
                portText = String(existing.port)
                username = existing.username
                password = KeychainService.loadPassword(account: existing.id)
                database = existing.database
                useTLS = existing.useTLS
                selectedGroupID = existing.groupID ?? ""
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
        return ConnectionProfile(
            id: appState.editingProfile?.id ?? UUID().uuidString,
            name: name.isEmpty ? "\(engine.displayName) @ \(host)" : name,
            engine: engine,
            host: host,
            port: UInt16(portText) ?? engine.defaultPort,
            username: username,
            database: database,
            useTLS: useTLS,
            sshTunnel: ssh,
            groupID: selectedGroupID.isEmpty ? nil : selectedGroupID
        )
    }

    private func runTest() async {
        isTesting = true
        defer { isTesting = false }
        let outcome = await appState.testConnection(
            buildProfile(),
            password: password,
            sshPassword: sshPassword,
            sshPassphrase: sshPassphrase
        )
        switch outcome {
        case .success(let msg):
            testFailed = false
            testResult = "连接成功：\(msg)"
        case .failure(let error):
            testFailed = true
            testResult = "连接失败：\(error.localizedDescription)"
        }
    }
}
