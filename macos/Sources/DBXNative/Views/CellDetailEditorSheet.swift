import AppKit
import SwiftUI

struct CellDetailRequest: Identifiable {
    let id = UUID()
    let rowIndex: Int
    let colIndex: Int
    let columnName: String
    let columnType: String
    let initialValue: String?
    let isEditable: Bool
}

struct CellDetailEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let request: CellDetailRequest
    var onSave: (String?) -> Void

    @State private var text: String = ""
    @State private var isNull: Bool = false
    @State private var formatNotice: String? = nil

    private var looksLikeJSON: Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed.hasPrefix("{") && trimmed.hasSuffix("}"))
            || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]"))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("单元格详情 — \(request.columnName)")
                        .font(.headline)
                    HStack(spacing: 8) {
                        Text("第 #\(request.rowIndex + 1) 行")
                        if !request.columnType.isEmpty {
                            Text("· \(request.columnType)")
                        }
                        if isNull {
                            Text("· NULL")
                                .foregroundStyle(.orange)
                        } else {
                            Text("· \(text.count) 字符 (\(text.utf8.count) B)")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()

                if !isNull {
                    Button {
                        formatJSON(pretty: true)
                    } label: {
                        Label("JSON 格式化", systemImage: "curlybraces")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!looksLikeJSON)

                    Button {
                        formatJSON(pretty: false)
                    } label: {
                        Text("压缩")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!looksLikeJSON)
                }

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(isNull ? "NULL" : text, forType: .string)
                    formatNotice = "已复制到剪贴板"
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)

            Divider()

            if isNull {
                ContentUnavailableView(
                    "NULL 值",
                    systemImage: "circle.slash",
                    description: Text(request.isEditable ? "点击下方“输入文本值”可修改为非空内容。" : "当前单元格值为 NULL。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TextEditor(text: $text)
                    .font(.system(size: 12.5, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(10)
                    .background(Color(nsColor: .textBackgroundColor))
                    .disabled(!request.isEditable)
            }

            Divider()

            HStack(spacing: 10) {
                if request.isEditable {
                    Toggle("设为 NULL", isOn: $isNull)
                        .toggleStyle(.checkbox)
                        .font(.callout)
                } else {
                    Text("只读视图（需带主键的数据表且非只读连接才可编辑）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let formatNotice {
                    Text(formatNotice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button("关闭") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                if request.isEditable {
                    Button("应用修改") {
                        onSave(isNull ? nil : text)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 560, idealWidth: 640, minHeight: 380, idealHeight: 460)
        .onAppear {
            if let val = request.initialValue {
                isNull = false
                text = prettyJSONIfValid(val) ?? val
            } else {
                isNull = true
                text = ""
            }
        }
    }

    private func prettyJSONIfValid(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (trimmed.hasPrefix("{") && trimmed.hasSuffix("}"))
                || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")),
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let formatted = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: formatted, encoding: .utf8)
        else { return nil }
        return str
    }

    private func formatJSON(pretty: Bool) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data)
        else {
            formatNotice = "不是有效的 JSON 格式"
            return
        }
        let opts: JSONSerialization.WritingOptions = pretty ? [.prettyPrinted, .sortedKeys] : []
        if let encoded = try? JSONSerialization.data(withJSONObject: obj, options: opts),
           let str = String(data: encoded, encoding: .utf8) {
            text = str
            formatNotice = pretty ? "已格式化 JSON" : "已压缩 JSON"
        }
    }
}
