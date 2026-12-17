import SwiftUI

/// 可视化新增行表单（按当前表结构动态生成输入字段）
struct InsertRowSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState

    @State private var fieldValues: [String: String] = [:]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("新增行 — \(appState.selectedTable ?? "")", systemImage: "plus.square.on.square")
                    .font(.title3.weight(.semibold))
                Spacer()
            }
            .padding(18)

            if appState.columns.isEmpty {
                ContentUnavailableView("未获取到表结构", systemImage: "exclamationmark.triangle")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Form {
                    ForEach(appState.columns) { col in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 4) {
                                    if col.isPrimaryKey {
                                        Image(systemName: "key.fill")
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                    }
                                    Text(col.name)
                                        .font(.callout.monospaced().weight(.medium))
                                }
                                Text("\(col.dataType)\(col.isNullable ? "" : " · 非空")")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(width: 170, alignment: .leading)

                            TextField(
                                col.columnDefault.map { "默认：\($0)" } ?? (col.isNullable ? "留空则为 NULL" : "请输入"),
                                text: Binding(
                                    get: { fieldValues[col.name] ?? "" },
                                    set: { fieldValues[col.name] = $0 }
                                )
                            )
                            .textFieldStyle(.roundedBorder)
                            .font(.callout.monospaced())
                        }
                    }
                }
                .formStyle(.grouped)
            }

            Divider()

            HStack {
                Text("留空的字段将跳过（使用数据库默认值或 NULL）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("插入数据") {
                    Task {
                        await appState.insertRow(values: fieldValues)
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(width: 540, height: 480)
    }
}
