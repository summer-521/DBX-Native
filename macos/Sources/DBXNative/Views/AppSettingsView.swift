import AppKit
import SwiftUI

struct AppSettingsView: View {
    @Bindable var appState: AppState
    @Bindable private var updater = AppUpdater.shared
    @State private var newTrigger: String = ""
    @State private var newTitle: String = ""
    @State private var newBody: String = ""

    var body: some View {
        TabView {
            generalTab
                .tabItem {
                    Label("通用与外观", systemImage: "gearshape")
                }

            snippetsTab
                .tabItem {
                    Label("SQL 代码片段", systemImage: "curlybraces.square")
                }

            backupTab
                .tabItem {
                    Label("连接备份", systemImage: "externaldrive.badge.timemachine")
                }

            aboutTab
                .tabItem {
                    Label("关于", systemImage: "info.circle")
                }
        }
        .frame(width: 560, height: 420)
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
                LabeledContent("编辑器字号") {
                    HStack(spacing: 8) {
                        Text("\(Int(appState.preferences.editorFontSize)) pt")
                            .monospacedDigit()
                        Stepper(
                            "",
                            value: $appState.preferences.editorFontSize,
                            in: 10...20,
                            step: 1
                        )
                        .labelsHidden()
                    }
                }
                Toggle("启用实时 SQL 自动补全联想", isOn: $appState.preferences.autoCompletionEnabled)
            }

            Section("数据浏览") {
                Picker("打开表默认分页条数", selection: $appState.preferences.defaultPageSize) {
                    Text("100 条 / 页").tag(100)
                    Text("500 条 / 页").tag(500)
                    Text("1000 条 / 页").tag(1000)
                    Text("2000 条 / 页").tag(2000)
                }
                Picker("单元格编辑触发方式", selection: $appState.preferences.gridSingleClickToEdit) {
                    Text("单击编辑").tag(true)
                    Text("双击编辑").tag(false)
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

                        Button(role: .destructive) {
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

            VStack(alignment: .leading, spacing: 6) {
                Text("新增自定义片段")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    TextField("触发词（如 top10）", text: $newTrigger)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 130)
                    TextField("说明标题", text: $newTitle)
                        .textFieldStyle(.roundedBorder)
                }
                HStack(spacing: 8) {
                    TextField("SQL 模板内容（例如 SELECT * FROM ... LIMIT 10;）", text: $newBody)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                    Button("添加") {
                        appState.addSQLSnippet(trigger: newTrigger, title: newTitle, body: newBody)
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
        Form {
            Section("连接与分组配置备份") {
                Text("导出所有数据库连接与分组配置为 JSON 文件，方便迁移或备份。出于安全考虑，钥匙串中保存的数据库密码与 SSH 密码不会被写入导出的明文 JSON 文件。")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                HStack(spacing: 12) {
                    Button {
                        appState.exportConnectionsBackup()
                    } label: {
                        Label("导出连接配置 (JSON)…", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        appState.importConnectionsBackup()
                    } label: {
                        Label("导入连接配置 (JSON)…", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.vertical, 4)
            }

            Section("当前统计") {
                LabeledContent("已保存连接数") {
                    Text("\(appState.profiles.count)")
                        .monospacedDigit()
                }
                LabeledContent("连接分组数") {
                    Text("\(appState.connectionGroups.count)")
                        .monospacedDigit()
                }
                LabeledContent("已保存查询数") {
                    Text("\(appState.savedQueries.count)")
                        .monospacedDigit()
                }
            }
        }
        .formStyle(.grouped)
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
