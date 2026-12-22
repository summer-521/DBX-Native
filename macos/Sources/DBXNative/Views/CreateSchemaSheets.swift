import SwiftUI

/// 新建数据库向导
struct CreateDatabaseSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState
    let connection: ConnectionProfile

    @State private var dbName: String = ""
    @State private var charset: String = "utf8mb4"
    @State private var collation: String = "utf8mb4_general_ci"

    private let mysqlCharsets = ["utf8mb4", "utf8mb3", "latin1", "gbk"]
    private var availableCollations: [String] {
        TableDesignerDraft.collationsByCharset[charset] ?? ["utf8mb4_general_ci"]
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("新建数据库 — \(connection.name)", systemImage: "cylinder.split.1x2")
                    .font(.title3.weight(.semibold))
                Spacer()
            }
            .padding(18)

            Form {
                TextField("数据库名称", text: $dbName, prompt: Text("例如：app_analytics"))
                if connection.engine == .mysql || connection.engine == .mariadb {
                    Picker("字符集", selection: $charset) {
                        ForEach(mysqlCharsets, id: \.self) { Text($0).tag($0) }
                    }
                    .onChange(of: charset) { _, newCharset in
                        let valid = TableDesignerDraft.collationsByCharset[newCharset] ?? []
                        if !valid.contains(collation), let first = valid.first {
                            collation = first
                        }
                    }
                    Picker("排序规则", selection: $collation) {
                        ForEach(availableCollations, id: \.self) { Text($0).tag($0) }
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("创建数据库") {
                    Task {
                        await appState.createDatabase(
                            connection: connection,
                            name: dbName,
                            charset: charset,
                            collation: collation
                        )
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(dbName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(14)
        }
        .frame(width: 440, height: connection.engine == .postgresql ? 220 : 280)
    }
}
