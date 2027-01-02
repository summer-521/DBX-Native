import AppKit
import SwiftUI

struct AppSettingsView: View {
    @Bindable var appState: AppState
    @Bindable private var updater = AppUpdater.shared
    @State private var editingSnippetID: UUID? = nil
    @State private var newTrigger: String = ""
    @State private var newTitle: String = ""
    @State private var newBody: String = ""
    @State private var knownHosts: [SSHKnownHostEntry] = []
    @State private var knownHostsError: String? = nil

    private static let installedMonospaceFonts: [String] = {
        let preferredOrder = [
            "JetBrains Mono", "JetBrainsMono Nerd Font", "Fira Code", "Maple Mono",
            "Cascadia Mono", "Cascadia Code", "Hack", "Source Code Pro",
            "Menlo", "Monaco", "Courier New", "Andale Mono",
        ]
        let available = Set(NSFontManager.shared.availableFontFamilies)
        return preferredOrder.filter { available.contains($0) }
    }()

    private var adaptiveWindowHeight: CGFloat {
        switch appState.selectedSettingsTab {
        case .general: 590
        case .snippets: 520
        case .sshKnownHosts: 400
        case .backup: 470
        case .about: 300
        }
    }

    var body: some View {
        TabView(selection: $appState.selectedSettingsTab) {
            generalTab
                .tabItem {
                    Label("通用与外观", systemImage: "gearshape")
                }
                .tag(AppSettingsTab.general)

            snippetsTab
                .tabItem {
                    Label("SQL 代码片段", systemImage: "curlybraces.square")
                }
                .tag(AppSettingsTab.snippets)

            sshKnownHostsTab
                .tabItem {
                    Label("SSH 指纹", systemImage: "key.viewfinder")
                }
                .tag(AppSettingsTab.sshKnownHosts)

            backupTab
                .tabItem {
                    Label("连接备份", systemImage: "externaldrive.badge.timemachine")
                }
                .tag(AppSettingsTab.backup)

            aboutTab
                .tabItem {
                    Label("关于", systemImage: "info.circle")
                }
                .tag(AppSettingsTab.about)
        }
        .frame(width: 620, height: adaptiveWindowHeight)
        .animation(.easeInOut(duration: 0.16), value: appState.selectedSettingsTab)
    }

    private var sshKnownHostsTab: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("已信任的 SSH 主机指纹 (known_hosts)")
                        .font(.headline)
                    Text("仅管理 DBX Native 独立信任的主机指纹，不会修改系统 ~/.ssh/known_hosts。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    reloadKnownHosts()
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(14)

            Divider()

            if let err = knownHostsError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(12)
            }

            if knownHosts.isEmpty {
                ContentUnavailableView(
                    "暂无已信任的 SSH 指纹",
                    systemImage: "key.viewfinder",
                    description: Text("首次通过 SSH 跳板机连接并点击「信任」后，主机指纹会记录在此处。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(knownHosts) { entry in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(entry.hostPattern)
                                        .font(.system(.callout, design: .monospaced).weight(.semibold))
                                    Text(entry.keyType)
                                        .font(.caption2.monospaced())
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(.quaternary, in: Capsule())
                                }
                                Text(entry.fingerprint)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                do {
                                    try appState.backend.removeSSHKnownHost(lineNumber: entry.lineNumber)
                                    reloadKnownHosts()
                                } catch {
                                    knownHostsError = "删除失败：\(error.localizedDescription)"
                                }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                            .help("移除此主机指纹")
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .onAppear {
            reloadKnownHosts()
        }
    }

    private func reloadKnownHosts() {
        knownHostsError = nil
        do {
            knownHosts = try appState.backend.listSSHKnownHosts()
        } catch {
            knownHostsError = "读取 known_hosts 失败：\(error.localizedDescription)"
        }
    }

    private var generalTab: some View {
        Form {
            Section("外观主题") {
                Picker("应用外观", selection: $appState.preferences.appearance) {
                    ForEach(AppAppearanceMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }

            Section("SQL 编辑器") {
                Picker("编辑器字体", selection: $appState.preferences.editorFontFamily) {
                    Text("系统等宽 (SF Mono)").tag("")
                    ForEach(Self.installedMonospaceFonts, id: \.self) { family in
                        Text(family).tag(family)
                    }
                }
                LabeledContent("编辑器字号") {
                    HStack(spacing: 8) {
                        Text("\(Int(appState.preferences.editorFontSize)) pt")
                            .monospacedDigit()
                        Stepper(
                            "",
                            value: $appState.preferences.editorFontSize,
                            in: 10...22,
                            step: 1
                        )
                        .labelsHidden()
                    }
                }
                Toggle("自动换行 (Word Wrap)", isOn: $appState.preferences.editorWordWrap)
                Toggle("启用实时 SQL 自动补全联想", isOn: $appState.preferences.autoCompletionEnabled)
                Toggle(isOn: $appState.preferences.autoClosePairs) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("自动成对补全")
                        Text("输入左括号或左引号时自动补全对应的右括号或右引号")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Toggle(isOn: $appState.preferences.autoSpaceAfterCompletion) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("补全后自动添加空格")
                        Text("选择关键字、表名或列名补全后，在后续字符允许时自动追加空格")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Toggle(isOn: $appState.preferences.functionCompletionWithParams) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("函数补全带参数示例")
                        Text("开启后在括号内附带参数占位示例并自动选中；关闭后仅补全括号并将光标置于括号内")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Toggle(isOn: $appState.preferences.autoAddTableAlias) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("自动添加表别名")
                        Text("补全 FROM 或 JOIN 表名时自动添加别名")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if appState.preferences.autoAddTableAlias {
                    TextField(
                        "首选表别名",
                        text: $appState.preferences.preferredTableAlias,
                        prompt: Text("留空按表名首字母生成，重名时自动加数字")
                    )
                }
                Toggle(isOn: $appState.preferences.sqlDiagnosticsEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("实时 SQL 语法检测")
                        Text("编辑 SQL 时自动在后台检查语法问题，并在行号栏与代码下方标出提示")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("查询执行与数据浏览") {
                Picker("单次查询最大返回行数", selection: $appState.preferences.maxQueryRows) {
                    Text("1,000 行").tag(1_000)
                    Text("5,000 行").tag(5_000)
                    Text("10,000 行（默认）").tag(10_000)
                    Text("50,000 行").tag(50_000)
                    Text("100,000 行").tag(100_000)
                }
                Picker("查询超时时间", selection: $appState.preferences.queryTimeoutSeconds) {
                    Text("30 秒").tag(30)
                    Text("60 秒（默认）").tag(60)
                    Text("120 秒").tag(120)
                    Text("300 秒").tag(300)
                    Text("不限制").tag(0)
                }
                Picker("打开表默认分页条数", selection: $appState.preferences.defaultPageSize) {
                    Text("100 条 / 页").tag(100)
                    Text("500 条 / 页").tag(500)
                    Text("1000 条 / 页").tag(1000)
                    Text("2000 条 / 页").tag(2000)
                }
                Picker("无选中文本时 ⌘↩ 执行范围", selection: $appState.preferences.sqlRunShortcutScope) {
                    ForEach(SQLRunShortcutScope.allCases) { scope in
                        Text(scope.displayName).tag(scope)
                    }
                }
                .pickerStyle(.segmented)
                Picker("单元格编辑触发方式", selection: $appState.preferences.gridSingleClickToEdit) {
                    Text("单击编辑").tag(true)
                    Text("双击编辑（推荐）").tag(false)
                }
                .pickerStyle(.segmented)
                Picker("数据网格行高密度", selection: $appState.preferences.gridDensity) {
                    ForEach(GridDensity.allCases) { density in
                        Text(density.title).tag(density)
                    }
                }
                .pickerStyle(.segmented)
            }
        }
        .formStyle(.grouped)
        .onChange(of: appState.preferences) { _, _ in
            appState.persistPreferences()
        }
    }

    private var snippetsTab: some View {
        VStack(spacing: 0) {
            List {
                ForEach(appState.sqlSnippets) { snippet in
                    HStack(alignment: .top, spacing: 10) {
                        Text(snippet.trigger)
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                            .frame(minWidth: 54, alignment: .center)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(snippet.title)
                                .font(.callout.weight(.medium))
                            Text(snippet.body)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }

                        Spacer()

                        Button {
                            editingSnippetID = snippet.id
                            newTrigger = snippet.trigger
                            newTitle = snippet.title
                            newBody = snippet.body
                        } label: {
                            Image(systemName: "pencil")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .help("编辑此代码片段")

                        Button(role: .destructive) {
                            if editingSnippetID == snippet.id {
                                editingSnippetID = nil
                                newTrigger = ""
                                newTitle = ""
                                newBody = ""
                            }
                            appState.deleteSQLSnippet(snippet.id)
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(.vertical, 3)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(editingSnippetID == nil ? "新增自定义片段" : "编辑代码片段")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("支持 ${1:占位符} Tab 跳转与 $0 光标锚点，输入触发词后按 Tab 展开")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                HStack(spacing: 8) {
                    TextField("触发词（如 top10）", text: $newTrigger)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 140)
                    TextField("说明标题", text: $newTitle)
                        .textFieldStyle(.roundedBorder)
                }
                TextEditor(text: $newBody)
                    .font(.system(size: 11.5, design: .monospaced))
                    .frame(height: 82)
                    .padding(4)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.25), lineWidth: 1))

                HStack {
                    Spacer()
                    if editingSnippetID != nil {
                        Button("取消编辑") {
                            editingSnippetID = nil
                            newTrigger = ""
                            newTitle = ""
                            newBody = ""
                        }
                        .buttonStyle(.bordered)
                    }
                    Button(editingSnippetID == nil ? "添加片段" : "保存修改") {
                        if let id = editingSnippetID {
                            appState.updateSQLSnippet(id: id, trigger: newTrigger, title: newTitle, body: newBody)
                            editingSnippetID = nil
                        } else {
                            appState.addSQLSnippet(trigger: newTrigger, title: newTitle, body: newBody)
                        }
                        newTrigger = ""
                        newTitle = ""
                        newBody = ""
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(newTrigger.trimmingCharacters(in: .whitespaces).isEmpty || newBody.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(12)
            .background(.bar)
        }
    }

    private var backupTab: some View {
        BackupAndMigrationSettingsTab(appState: appState)
    }

    private var aboutTab: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 56, height: 56)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("DBX Native")
                            .font(.title3.weight(.semibold))
                        Text("版本 \(updater.currentVersionDescription)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Text("面向 macOS 的原生数据库客户端")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }

                    Spacer()
                }
                .padding(.vertical, 4)
            }

            Section("软件更新") {
                if updater.isSupported {
                    Toggle("自动检查更新", isOn: $updater.automaticallyChecksForUpdates)
                    Toggle("自动下载新版本", isOn: $updater.automaticallyDownloadsUpdates)
                        .disabled(!updater.automaticallyChecksForUpdates)
                    HStack {
                        Spacer()
                        Button("立即检查更新…") {
                            updater.checkForUpdates()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!updater.canCheckForUpdates)
                    }
                } else {
                    Text("当前构建方式未集成 Sparkle 自动更新框架。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("相关链接") {
                if let releasesURL = URL(string: "https://github.com/summer-521/DBX-Native/releases") {
                    Link("GitHub Releases 更新历史", destination: releasesURL)
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct BackupAndMigrationSettingsTab: View {
    @Bindable var appState: AppState

    @State private var showEncryptExportSheet: Bool = false
    @State private var pendingDecryptURL: URL? = nil
    @State private var selectedThirdPartyClient: ThirdPartyClientKind = .tablePlus
    @State private var previewCandidates: [ImportedConnectionCandidate] = []
    @State private var showThirdPartyPreviewSheet: Bool = false
    @State private var feedbackMessage: String? = nil
    @State private var feedbackIsError: Bool = false

    var body: some View {
        Form {
            if let feedbackMessage {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: feedbackIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(feedbackIsError ? .red : .green)
                        Text(feedbackMessage)
                            .font(.callout)
                            .foregroundStyle(feedbackIsError ? .red : .primary)
                    }
                }
            }

            Section("加密完整备份（含密码与查询）") {
                Text("使用 AES-256-GCM + PBKDF2 主口令加密导出所有连接、分组、钥匙串密码、SSH 凭据、已保存查询、代码片段与收藏表，适合安全换机迁移。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    Button {
                        showEncryptExportSheet = true
                    } label: {
                        Label("加密导出 (.dbxbackup)…", systemImage: "lock.doc")
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        pickEncryptedBackupToImport()
                    } label: {
                        Label("解密导入 (.dbxbackup)…", systemImage: "lock.open")
                    }
                    .buttonStyle(.bordered)
                }
            }

            Section("从第三方客户端导入连接") {
                Picker("来源客户端", selection: $selectedThirdPartyClient) {
                    ForEach(ThirdPartyClientKind.allCases) { kind in
                        Text(kind.rawValue).tag(kind)
                    }
                }
                Text(selectedThirdPartyClient.fileHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button {
                    pickThirdPartyConfigFile()
                } label: {
                    Label("选择 \(selectedThirdPartyClient.rawValue) 配置文件并预览导入…", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
            }

            Section("明文 JSON 配置备份（不含密码）") {
                HStack(spacing: 10) {
                    Button {
                        appState.exportConnectionsBackup()
                    } label: {
                        Label("导出 JSON…", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.bordered)

                    Button {
                        appState.importConnectionsBackup()
                    } label: {
                        Label("导入 JSON…", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.bordered)
                }
            }

            Section("当前统计") {
                LabeledContent("已保存连接 / 分组") {
                    Text("\(appState.profiles.count) 个连接 · \(appState.connectionGroups.count) 个分组")
                        .monospacedDigit()
                }
                LabeledContent("已保存查询 / 收藏表") {
                    Text("\(appState.savedQueries.count) 条查询 · \(appState.pinnedTables.count) 张表")
                        .monospacedDigit()
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showEncryptExportSheet) {
            EncryptedBackupPassphraseSheet(mode: .export) { passphrase in
                do {
                    let msg = try appState.exportEncryptedBackup(passphrase: passphrase)
                    if !msg.isEmpty {
                        feedbackIsError = false
                        feedbackMessage = msg
                    }
                } catch {
                    feedbackIsError = true
                    feedbackMessage = error.localizedDescription
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { pendingDecryptURL != nil },
            set: { if !$0 { pendingDecryptURL = nil } }
        )) {
            if let url = pendingDecryptURL {
                EncryptedBackupPassphraseSheet(mode: .importFile(url.lastPathComponent)) { passphrase in
                    do {
                        let msg = try appState.importEncryptedBackup(from: url, passphrase: passphrase)
                        feedbackIsError = false
                        feedbackMessage = msg
                    } catch {
                        feedbackIsError = true
                        feedbackMessage = error.localizedDescription
                    }
                }
            }
        }
        .sheet(isPresented: $showThirdPartyPreviewSheet) {
            ThirdPartyImportPreviewSheet(candidates: $previewCandidates) {
                let count = appState.importThirdPartyCandidates(previewCandidates)
                feedbackIsError = false
                feedbackMessage = "已成功导入 \(count) 个第三方连接配置。"
            }
        }
    }

    private func pickEncryptedBackupToImport() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        pendingDecryptURL = url
    }

    private func pickThirdPartyConfigFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        if let dir = selectedThirdPartyClient.defaultDirectory {
            panel.directoryURL = dir
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let parsed = try ThirdPartyConnectionImporter.parse(client: selectedThirdPartyClient, fileURL: url)
            previewCandidates = parsed
            showThirdPartyPreviewSheet = true
        } catch {
            feedbackIsError = true
            feedbackMessage = "解析 \(selectedThirdPartyClient.rawValue) 配置失败：\(error.localizedDescription)"
        }
    }
}

private struct EncryptedBackupPassphraseSheet: View {
    enum Mode {
        case export
        case importFile(String)
    }

    @Environment(\.dismiss) private var dismiss
    let mode: Mode
    let onConfirm: (String) -> Void

    @State private var passphrase: String = ""
    @State private var confirmPassphrase: String = ""

    private var isExport: Bool {
        if case .export = mode { return true }
        return false
    }

    private var canSubmit: Bool {
        guard !passphrase.isEmpty else { return false }
        if isExport {
            return passphrase.count >= 4 && passphrase == confirmPassphrase
        }
        return true
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(
                    isExport ? "设置加密备份主口令" : "输入主口令解密备份",
                    systemImage: isExport ? "lock.shield" : "lock.open"
                )
                .font(.title3.weight(.semibold))
                Spacer()
            }
            .padding(18)

            Form {
                if case .importFile(let filename) = mode {
                    LabeledContent("备份文件") {
                        Text(filename)
                            .foregroundStyle(.secondary)
                    }
                }
                SecureField("主口令", text: $passphrase, prompt: Text(isExport ? "至少 4 位字符，请牢记该口令" : "请输入导出时设置的主口令"))
                if isExport {
                    SecureField("确认主口令", text: $confirmPassphrase, prompt: Text("再次输入主口令"))
                    if !confirmPassphrase.isEmpty && passphrase != confirmPassphrase {
                        Text("两次输入的主口令不一致")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isExport ? "选择位置并加密导出…" : "解密并导入") {
                    let secret = passphrase
                    dismiss()
                    onConfirm(secret)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSubmit)
            }
            .padding(14)
        }
        .frame(width: 420, height: isExport ? 250 : 210)
    }
}

private struct ThirdPartyImportPreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var candidates: [ImportedConnectionCandidate]
    let onImport: () -> Void

    private var selectedCount: Int {
        candidates.filter(\.isSelected).count
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("预览并选择要导入的连接（共 \(candidates.count) 项）", systemImage: "square.and.arrow.down.on.square")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button(selectedCount == candidates.count ? "全不选" : "全选") {
                    let target = selectedCount != candidates.count
                    for idx in candidates.indices {
                        candidates[idx].isSelected = target
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(16)

            Divider()

            List {
                ForEach($candidates) { $item in
                    HStack(spacing: 10) {
                        Toggle("", isOn: $item.isSelected)
                            .labelsHidden()
                        Image(systemName: item.profile.engine.systemImage)
                            .foregroundStyle(item.profile.engine.accentColor)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(item.profile.name)
                                    .font(.callout.weight(.medium))
                                Text(item.profile.engine.displayName)
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(item.profile.engine.accentColor.opacity(0.14), in: Capsule())
                                    .foregroundStyle(item.profile.engine.accentColor)
                                if item.profile.sshTunnel?.enabled == true {
                                    Text("SSH")
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.orange.opacity(0.14), in: Capsule())
                                        .foregroundStyle(.orange)
                                }
                            }
                            Text("\(item.profile.host):\(item.profile.port) · 用户 \(item.profile.username.isEmpty ? "(空)" : item.profile.username)\(item.profile.database.isEmpty ? "" : " · 库 \(item.profile.database)")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 2)
                }
            }

            Divider()

            HStack {
                Text("出于安全限制，第三方客户端钥匙串密码需在导入后手动补充。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("导入所选 (\(selectedCount))") {
                    onImport()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(selectedCount == 0)
            }
            .padding(14)
        }
        .frame(width: 580, height: 540)
    }
}
