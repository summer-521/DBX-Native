import AppKit
import SwiftUI

struct BackgroundTaskCenterPopover: View {
    @Bindable var appState: AppState
    @State private var expandedLogIDs: Set<UUID> = []

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Label("后台任务中心", systemImage: "tray.and.arrow.down.fill")
                    .font(.headline)
                if appState.activeBackgroundTaskCount > 0 {
                    Text("\(appState.activeBackgroundTaskCount) 运行中")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
                Spacer()
                if appState.backgroundTasks.contains(where: { $0.status != .running }) {
                    Button("清除已完成") {
                        appState.clearFinishedBackgroundTasks()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.bar)

            Divider()

            if appState.backgroundTasks.isEmpty {
                ContentUnavailableView(
                    "暂无后台任务",
                    systemImage: "checkmark.circle",
                    description: Text("导入、逻辑备份、数据迁移、执行 SQL 文件、文档导出或 Mock 数据生成可最小化到后台运行。")
                )
                .frame(height: 220)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(appState.backgroundTasks) { task in
                            taskRow(task)
                        }
                    }
                    .padding(12)
                }
                .frame(maxHeight: 380)
            }
        }
        .frame(width: 420)
    }

    @ViewBuilder
    private func taskRow(_ task: BackgroundTaskItem) -> some View {
        let isExpanded = expandedLogIDs.contains(task.id)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                statusIcon(task.status)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(task.kind)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                        Text(task.title)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                    }
                    Text(task.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                if task.status == .running {
                    Button("取消", role: .destructive) {
                        appState.cancelBackgroundTask(task.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                if !task.logs.isEmpty {
                    Button {
                        if isExpanded {
                            expandedLogIDs.remove(task.id)
                        } else {
                            expandedLogIDs.insert(task.id)
                        }
                    } label: {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("展开/收起任务日志")
                    .accessibilityLabel(isExpanded ? "收起任务日志" : "展开任务日志")
                }
            }

            if task.status == .running {
                if let progress = task.progress {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                }
            }

            if isExpanded && !task.logs.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        if task.logs.count > 20 {
                            Text("仅显示最近 20 条（共 \(task.logs.count) 条）")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(task.logs.joined(separator: "\n"), forType: .string)
                            appState.statusMessage = "已复制任务完整日志"
                        } label: {
                            Label("复制日志", systemImage: "doc.on.doc")
                                .font(.caption2)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                    ForEach(Array(task.logs.suffix(20).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary, lineWidth: 1))
    }

    @ViewBuilder
    private func statusIcon(_ status: BackgroundTaskStatus) -> some View {
        switch status {
        case .running:
            ProgressView().controlSize(.small)
        case .completed:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        case .cancelled:
            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
        }
    }
}
