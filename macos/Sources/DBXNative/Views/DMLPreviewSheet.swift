import AppKit
import SwiftUI

/// M2-03: DML 变更预览（Dry-Run）弹窗 — 将 UPDATE / DELETE / INSERT 转换为只读 SELECT 并排展示变更影响行
struct DMLPreviewSheet: View {
    @Bindable var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var showGeneratedSQL: Bool = false

    private var operationColor: Color {
        switch appState.dmlPreviewOperation.uppercased() {
        case "DELETE": return .red
        case "UPDATE": return .orange
        case "INSERT": return .green
        default: return .accentColor
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 10) {
                Image(systemName: "eye.trianglebadge.exclamationmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(operationColor)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("DML 变更预览 (Dry-Run)")
                            .font(.headline)
                        if !appState.dmlPreviewOperation.isEmpty {
                            Text(appState.dmlPreviewOperation)
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(operationColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(operationColor.opacity(0.14), in: Capsule())
                        }
                        if let tbl = appState.dmlPreviewTargetTable {
                            Text(tbl)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text("只读查询预览，尚未向数据库写入任何数据（最多预览前 500 行）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Toggle("查看预览 SQL", isOn: $showGeneratedSQL)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            if showGeneratedSQL && !appState.dmlPreviewGeneratedSQL.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("自动生成的只读预览 SQL")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("复制 SQL") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(appState.dmlPreviewGeneratedSQL, forType: .string)
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                    ScrollView {
                        Text(appState.dmlPreviewGeneratedSQL)
                            .font(.system(size: 11.5, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 96)
                    .padding(8)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.2)))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))

                Divider()
            }

            // Content
            Group {
                if appState.isLoadingDMLPreview {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在生成并执行只读变更预览...")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let err = appState.dmlPreviewError {
                    ContentUnavailableView {
                        Label("无法生成变更预览", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(err)
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let res = appState.dmlPreviewResult {
                    if res.rows.isEmpty {
                        ContentUnavailableView(
                            "预计影响 0 行",
                            systemImage: "checkmark.circle",
                            description: Text("当前 WHERE 条件未匹配到任何记录，执行该语句不会修改数据。")
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        VStack(spacing: 0) {
                            HStack(spacing: 8) {
                                Image(systemName: "info.circle.fill")
                                    .foregroundStyle(operationColor)
                                Text("预计将影响 \(res.rows.count)\(res.truncated ? "+" : "") 行记录（耗时 \(res.executionTimeMs) ms）")
                                    .font(.system(size: 12, weight: .medium))
                                Spacer()
                                if res.columns.contains(where: { $0.hasPrefix("__new_") || $0.hasSuffix(" (new)") }) {
                                    Text("含变更前/变更后列对比")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(operationColor.opacity(0.08))

                            Divider()

                            previewTable(result: res)
                        }
                    }
                }
            }

            Divider()

            // Footer
            HStack(spacing: 10) {
                Text(appState.dmlPreviewOriginalSQL.replacingOccurrences(of: "\n", with: " "))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                Button("关闭") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                let isProd = appState.activeProfile?.environment == .prod
                let canExecute = !appState.isLoadingDMLPreview
                    && appState.dmlPreviewError == nil
                    && !appState.dmlPreviewOriginalSQL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && appState.activeProfile?.isReadOnly != true
                Button(role: .destructive) {
                    let sql = appState.dmlPreviewOriginalSQL
                    dismiss()
                    Task {
                        await appState.runCurrentSQL(
                            overrideSQL: sql,
                            bypassSafetyCheck: true,
                            bypassParameterPrompt: true
                        )
                    }
                } label: {
                    Label(isProd ? "[PROD] 确认执行该 DML" : "确认执行该 DML", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(isProd ? .red : operationColor)
                .disabled(!canExecute)
                .help(appState.activeProfile?.isReadOnly == true ? "只读连接已禁用执行 DML" : "核对影响行无误后直接执行该语句")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .frame(minWidth: 740, idealWidth: 880, minHeight: 460, idealHeight: 560)
    }

    @ViewBuilder
    private func previewTable(result: QueryResultSet) -> some View {
        ScrollView([.horizontal, .vertical]) {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    ForEach(Array(result.rows.enumerated()), id: \.offset) { rowIdx, row in
                        previewRowView(rowIdx: rowIdx, row: row, columns: result.columns)
                        Divider()
                    }
                } header: {
                    previewHeaderView(columns: result.columns)
                }
            }
        }
    }

    @ViewBuilder
    private func previewRowView(rowIdx: Int, row: [String?], columns: [String]) -> some View {
        HStack(spacing: 0) {
            Text("\(rowIdx + 1)")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 44, alignment: .trailing)
                .padding(.horizontal, 6)
                .padding(.vertical, 5)

            ForEach(Array(columns.enumerated()), id: \.offset) { colIdx, colName in
                let val: String? = colIdx < row.count ? row[colIdx] : nil
                let isNewCol = colName.hasPrefix("__new_") || colName.hasSuffix(" (new)")
                let textColor: Color = val == nil ? Color.secondary.opacity(0.6) : (isNewCol ? operationColor : Color.primary)
                Text(val ?? "NULL")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(textColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: 150, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(isNewCol ? operationColor.opacity(0.06) : Color.clear)
                    .help(val ?? "NULL")
                    .contextMenu {
                        Button("复制单元格值") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(val ?? "NULL", forType: .string)
                        }
                    }
            }
        }
        .background(rowIdx % 2 == 1 ? Color.secondary.opacity(0.04) : Color.clear)
    }

    @ViewBuilder
    private func previewHeaderView(columns: [String]) -> some View {
        HStack(spacing: 0) {
            Text("#")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
                .padding(.horizontal, 6)
                .padding(.vertical, 6)

            ForEach(Array(columns.enumerated()), id: \.offset) { _, colName in
                let isNewCol = colName.hasPrefix("__new_") || colName.hasSuffix(" (new)")
                Text(colName)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(isNewCol ? operationColor : Color.primary)
                    .lineLimit(1)
                    .frame(width: 150, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }
}
