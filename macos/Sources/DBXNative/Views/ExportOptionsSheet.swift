import SwiftUI

struct ExportOptionsSheet: View {
    @Environment(\.dismiss) private var dismiss

    let title: String
    let totalRowCount: Int
    var tableTotalRowCount: Int? = nil
    let filteredRowCount: Int
    let selectedRowCount: Int
    let totalColumnCount: Int
    let visibleColumnCount: Int
    var onExport: (GridExportOptions) -> Void

    @State private var options = GridExportOptions()

    private var effectiveRowCount: Int {
        if options.selectedRowsOnly && selectedRowCount > 0 {
            return selectedRowCount
        }
        return filteredRowCount
    }

    private var effectiveColumnCount: Int {
        options.visibleColumnsOnly ? visibleColumnCount : totalColumnCount
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "square.and.arrow.up.on.square")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("导出结果集 — \(title)")
                        .font(.headline)
                    Text("预计导出 \(effectiveRowCount) 行 × \(effectiveColumnCount) 列")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)

            Divider()

            Form {
                Section("导出格式") {
                    Picker("目标格式", selection: $options.format) {
                        ForEach(ExtendedExportFormat.allCases) { fmt in
                            Text(fmt.rawValue).tag(fmt)
                        }
                    }
                    .pickerStyle(.menu)

                    if options.format == .csv {
                        Picker("列分隔符", selection: $options.csvDelimiter) {
                            Text("逗号 (,)").tag(",")
                            Text("分号 (;)").tag(";")
                            Text("制表符 (Tab)").tag("\t")
                            Text("竖线 (|)").tag("|")
                        }
                        Toggle("写入 UTF-8 BOM（避免 Excel 打开中文乱码）", isOn: $options.includeUTF8BOM)
                    }

                    if options.format == .csv || options.format == .tsv {
                        Toggle("首行包含列名表头", isOn: $options.includeHeaders)
                        TextField("NULL 值占位文本（默认留空）", text: $options.nullRepresentation)
                            .textFieldStyle(.roundedBorder)
                    }
                }

                Section("导出范围") {
                    Toggle(
                        "仅导出当前可见列（\(visibleColumnCount) / \(totalColumnCount) 列，遵守隐藏与固定顺序）",
                        isOn: $options.visibleColumnsOnly
                    )
                    Toggle(
                        selectedRowCount > 0
                            ? "仅导出当前选中行（已选 \(selectedRowCount) 行）"
                            : "仅导出当前选中行（未选中行）",
                        isOn: $options.selectedRowsOnly
                    )
                    .disabled(selectedRowCount == 0)

                    if filteredRowCount < totalRowCount {
                        Text("当前结果网格已启用筛选，将按当前筛选后的 \(filteredRowCount) 行（本页共 \(totalRowCount) 行）导出。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let fullTableRows = tableTotalRowCount, fullTableRows > totalRowCount {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "info.circle.fill")
                                .foregroundStyle(.orange)
                                .font(.caption)
                            Text("分页提示：当前表共 \(fullTableRows) 行，本次仅导出当前页已加载的 \(totalRowCount) 行。如需导出整表数据，请在底部分页栏调大每页条数或使用「整库/多表逻辑备份」。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .frame(minHeight: 270)

            Divider()

            HStack {
                Text("扩展名：.\(options.format.fileExtension)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("导出至文件…") {
                    onExport(options)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(effectiveRowCount == 0 || effectiveColumnCount == 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(width: 480)
        .onAppear {
            if selectedRowCount == 0 {
                options.selectedRowsOnly = false
            }
        }
    }
}
