import AppKit
import SwiftUI

struct ResultDiffSource: Identifiable, Sendable {
    let id: String
    let title: String
    let result: QueryResultSet
}

struct ResultDiffRequest: Identifiable {
    let id = UUID()
    let sources: [ResultDiffSource]
    let initialMode: ResultDiffMode
    let initialLeftID: String
    let initialRightID: String
    let initialRowA: Int
    let initialRowB: Int
    var engine: DatabaseEngine = .mysql
}

enum ResultDiffMode: String, CaseIterable, Identifiable {
    case resultSets = "结果集对比"
    case twoRows = "双行字段对比"

    var id: String { rawValue }
}

private enum DiffRowStatus: String, Sendable {
    case added = "新增"
    case removed = "删除"
    case modified = "变更"
    case unchanged = "相同"
}

private struct ComputedDiffRow: Identifiable, Sendable {
    let id: Int
    let keyLabel: String
    let status: DiffRowStatus
    let leftValues: [String?]
    let rightValues: [String?]
    let changedColumnIndices: Set<Int>
}

private struct ComputedDiffSummary: Sendable {
    let columns: [String]
    let rows: [ComputedDiffRow]
    let addedCount: Int
    let removedCount: Int
    let modifiedCount: Int
    let unchangedCount: Int
    let truncated: Bool
}

/// 结果集对比 & 双行记录字段级 Diff 弹窗
struct ResultDiffSheet: View {
    @Environment(\.dismiss) private var dismiss
    let request: ResultDiffRequest

    @State private var mode: ResultDiffMode
    @State private var leftSourceID: String
    @State private var rightSourceID: String
    @State private var alignColumnName: String = "__ROW_INDEX__"
    @State private var onlyDifferences: Bool = true
    @State private var statusFilter: DiffRowStatus? = nil

    @State private var rowDiffSourceID: String
    @State private var rowIndexA: Int
    @State private var rowIndexB: Int

    @State private var summary: ComputedDiffSummary? = nil
    @State private var isComputing: Bool = false
    @State private var copyNotice: String? = nil

    init(request: ResultDiffRequest) {
        self.request = request
        _mode = State(initialValue: request.initialMode)
        _leftSourceID = State(initialValue: request.initialLeftID)
        _rightSourceID = State(initialValue: request.initialRightID)
        _rowDiffSourceID = State(initialValue: request.initialLeftID)
        _rowIndexA = State(initialValue: request.initialRowA)
        _rowIndexB = State(initialValue: request.initialRowB)
    }

    private var leftSource: ResultDiffSource? {
        request.sources.first(where: { $0.id == leftSourceID }) ?? request.sources.first
    }

    private var rightSource: ResultDiffSource? {
        request.sources.first(where: { $0.id == rightSourceID }) ?? request.sources.last
    }

    private var rowDiffSource: ResultDiffSource? {
        request.sources.first(where: { $0.id == rowDiffSourceID }) ?? request.sources.first
    }

    private var commonColumns: [String] {
        guard let l = leftSource?.result, let r = rightSource?.result else { return [] }
        let rightSet = Set(r.columns.filter { $0 != "__dbx_ctid" && $0 != "__dbx_rowid" })
        return l.columns.filter { $0 != "__dbx_ctid" && $0 != "__dbx_rowid" && rightSet.contains($0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            controlBar
            Divider()

            if mode == .resultSets {
                resultSetDiffBody
            } else {
                twoRowDiffBody
            }

            Divider()
            footerBar
        }
        .frame(minWidth: 760, idealWidth: 1040, minHeight: 560, idealHeight: 680)
        .task(id: "\(leftSourceID)::\(rightSourceID)::\(alignColumnName)") {
            if mode == .resultSets {
                await recomputeResultDiff()
            }
        }
        .onChange(of: mode) { _, newMode in
            if newMode == .resultSets && summary == nil {
                Task { await recomputeResultDiff() }
            }
        }
    }

    // MARK: - 顶部标题栏

    private var headerBar: some View {
        HStack(spacing: 12) {
            Label("结果集与行记录差异对比 (Diff)", systemImage: "arrow.left.arrow.right.square")
                .font(.title3.weight(.semibold))

            Picker("", selection: $mode) {
                ForEach(ResultDiffMode.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 240)

            Spacer()

            if let copyNotice {
                Text(copyNotice)
                    .font(.caption)
                    .foregroundStyle(.green)
            }

            if mode == .resultSets, let s = summary, (s.addedCount + s.removedCount + s.modifiedCount) > 0 {
                Button {
                    copySyncPatchSQL()
                } label: {
                    Label("复制同步 SQL 补丁", systemImage: "wand.and.stars")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("生成将基准 (A) 同步为对比 (B) 的 INSERT / UPDATE / DELETE SQL 补丁并复制到剪贴板")
            }

            Button {
                copyMarkdownReport()
            } label: {
                Label("复制 Markdown 差异报告", systemImage: "doc.on.doc")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button("关闭") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    // MARK: - 参数控制栏

    private var controlBar: some View {
        HStack(spacing: 10) {
            if mode == .resultSets {
                Text("基准 (A):")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Picker("基准", selection: $leftSourceID) {
                    ForEach(request.sources) { src in
                        Text(src.title).tag(src.id)
                    }
                }
                .labelsHidden()
                .frame(width: 220)

                Image(systemName: "arrow.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text("对比 (B):")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Picker("对比", selection: $rightSourceID) {
                    ForEach(request.sources) { src in
                        Text(src.title).tag(src.id)
                    }
                }
                .labelsHidden()
                .frame(width: 220)

                Divider().frame(height: 16)

                Text("对齐方式:")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Picker("对齐方式", selection: $alignColumnName) {
                    Text("按行号对齐").tag("__ROW_INDEX__")
                    ForEach(commonColumns, id: \.self) { col in
                        Text("按列 \(col)").tag(col)
                    }
                }
                .labelsHidden()
                .frame(width: 150)

                Spacer()

                Toggle("仅显示差异行", isOn: $onlyDifferences)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .fixedSize()
            } else {
                if request.sources.count > 1 {
                    Text("结果集:")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Picker("结果集", selection: $rowDiffSourceID) {
                        ForEach(request.sources) { src in
                            Text(src.title).tag(src.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 220)
                }

                let rowCount = rowDiffSource?.result.rows.count ?? 0
                Text("行 A:")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Stepper("#\(rowIndexA + 1)", value: $rowIndexA, in: 0...max(0, rowCount - 1))
                    .font(.caption.monospacedDigit())
                    .frame(width: 96)

                Text("vs")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text("行 B:")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Stepper("#\(rowIndexB + 1)", value: $rowIndexB, in: 0...max(0, rowCount - 1))
                    .font(.caption.monospacedDigit())
                    .frame(width: 96)

                Spacer()

                Toggle("仅显示差异字段", isOn: $onlyDifferences)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar.opacity(0.65))
    }

    // MARK: - 结果集对比视图

    @ViewBuilder
    private var resultSetDiffBody: some View {
        if request.sources.count < 2 {
            ContentUnavailableView(
                "至少需要两个结果集才能对比",
                systemImage: "pin",
                description: Text("请先点击结果栏中的「固定 (Pin)」保留一份基准结果，再重新执行查询后点击「对比 (Diff)」，或切换到上方「双行字段对比」。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isComputing {
            VStack(spacing: 10) {
                ProgressView()
                Text("正在计算字段级差异…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let summary {
            let baseRows = onlyDifferences
                ? summary.rows.filter { $0.status != .unchanged }
                : summary.rows
            let visibleRows = statusFilter == nil
                ? baseRows
                : baseRows.filter { $0.status == statusFilter }

            if visibleRows.isEmpty {
                ContentUnavailableView(
                    "两个结果集完全一致",
                    systemImage: "checkmark.seal.fill",
                    description: Text("共比对 \(summary.rows.count) 行、\(summary.columns.count) 列，未发现任何字段差异。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            ForEach(visibleRows) { row in
                                diffRowView(row: row, columns: summary.columns)
                                Divider()
                            }
                        } header: {
                            HStack(spacing: 0) {
                                Text("状态")
                                    .frame(width: 64, alignment: .leading)
                                    .padding(.horizontal, 8)
                                Text(alignColumnName == "__ROW_INDEX__" ? "行号" : alignColumnName)
                                    .frame(width: 110, alignment: .leading)
                                    .padding(.horizontal, 8)
                                ForEach(summary.columns, id: \.self) { col in
                                    Text(col)
                                        .lineLimit(1)
                                        .frame(width: 168, alignment: .leading)
                                        .padding(.horizontal, 8)
                                }
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 7)
                            .background(Color(nsColor: .controlBackgroundColor))
                            .overlay(alignment: .bottom) { Divider() }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func diffRowView(row: ComputedDiffRow, columns: [String]) -> some View {
        let rowBg: Color = {
            switch row.status {
            case .added: return Color.green.opacity(0.08)
            case .removed: return Color.red.opacity(0.08)
            case .modified: return Color.orange.opacity(0.05)
            case .unchanged: return Color.clear
            }
        }()
        let badgeColor: Color = {
            switch row.status {
            case .added: return .green
            case .removed: return .red
            case .modified: return .orange
            case .unchanged: return .secondary
            }
        }()

        HStack(spacing: 0) {
            Text(row.status.rawValue)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(badgeColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(badgeColor.opacity(0.14), in: Capsule())
                .frame(width: 64, alignment: .leading)
                .padding(.horizontal, 8)

            Text(row.keyLabel)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 110, alignment: .leading)
                .padding(.horizontal, 8)

            ForEach(columns.indices, id: \.self) { cIdx in
                let lVal = cIdx < row.leftValues.count ? row.leftValues[cIdx] : nil
                let rVal = cIdx < row.rightValues.count ? row.rightValues[cIdx] : nil
                let isChanged = row.changedColumnIndices.contains(cIdx)

                Group {
                    if row.status == .modified && isChanged {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(lVal ?? "NULL")
                                .font(.system(size: 10.5, design: .monospaced))
                                .strikethrough()
                                .foregroundStyle(.red.opacity(0.85))
                                .lineLimit(1)
                            Text(rVal ?? "NULL")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(.green)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .frame(width: 168, alignment: .leading)
                        .background(Color.orange.opacity(0.12))
                    } else {
                        let shown = row.status == .removed ? lVal : rVal
                        Text(shown ?? "NULL")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(shown == nil ? Color.secondary.opacity(0.6) : Color.primary)
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .frame(width: 168, alignment: .leading)
                    }
                }
            }
        }
        .background(rowBg)
    }

    // MARK: - 双行字段级对比视图

    @ViewBuilder
    private var twoRowDiffBody: some View {
        if let src = rowDiffSource, src.result.rows.count >= 2 {
            let safeA = min(max(0, rowIndexA), src.result.rows.count - 1)
            let safeB = min(max(0, rowIndexB), src.result.rows.count - 1)
            let rowA = src.result.rows[safeA]
            let rowB = src.result.rows[safeB]
            let visibleCols = src.result.columns.indices.filter { idx in
                let colName = src.result.columns[idx]
                guard colName != "__dbx_ctid" && colName != "__dbx_rowid" else { return false }
                if !onlyDifferences { return true }
                let a = idx < rowA.count ? rowA[idx] : nil
                let b = idx < rowB.count ? rowB[idx] : nil
                return a != b
            }

            if visibleCols.isEmpty {
                ContentUnavailableView(
                    "第 #\(safeA + 1) 行与第 #\(safeB + 1) 行完全一致",
                    systemImage: "checkmark.seal.fill",
                    description: Text("所有字段的值均相同。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            ForEach(visibleCols, id: \.self) { idx in
                                let colName = src.result.columns[idx]
                                let a = idx < rowA.count ? rowA[idx] : nil
                                let b = idx < rowB.count ? rowB[idx] : nil
                                let diff = a != b
                                let dispA = a.map { $0.isEmpty ? "EMPTY" : $0 } ?? "NULL"
                                let dispB = b.map { $0.isEmpty ? "EMPTY" : $0 } ?? "NULL"
                                HStack(alignment: .top, spacing: 12) {
                                    Text(colName)
                                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                        .frame(width: 190, alignment: .leading)

                                    Text(dispA)
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .italic(a == nil || a?.isEmpty == true)
                                        .foregroundStyle((a == nil || a?.isEmpty == true) ? Color.secondary.opacity(0.6) : (diff ? Color.red : Color.primary))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)

                                    Text(dispB)
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .italic(b == nil || b?.isEmpty == true)
                                        .foregroundStyle((b == nil || b?.isEmpty == true) ? Color.secondary.opacity(0.6) : (diff ? Color.green : Color.primary))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)

                                    Text(diff ? "差异" : "相同")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(diff ? .orange : .secondary)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background((diff ? Color.orange : Color.secondary).opacity(0.12), in: Capsule())
                                        .frame(width: 56, alignment: .center)
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 7)
                                .background(diff ? Color.orange.opacity(0.06) : Color.clear)
                                Divider()
                            }
                        } header: {
                            HStack(spacing: 12) {
                                Text("字段名").frame(width: 190, alignment: .leading)
                                Text("行 #\(safeA + 1) (A)").frame(maxWidth: .infinity, alignment: .leading)
                                Text("行 #\(safeB + 1) (B)").frame(maxWidth: .infinity, alignment: .leading)
                                Text("状态").frame(width: 56, alignment: .center)
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(Color(nsColor: .controlBackgroundColor))
                            .overlay(alignment: .bottom) { Divider() }
                        }
                    }
                }
            }
        } else {
            ContentUnavailableView(
                "当前结果集不足 2 行",
                systemImage: "tablecells",
                description: Text("双行对比需要结果集中至少包含 2 行记录。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - 底部统计栏

    private var footerBar: some View {
        HStack(spacing: 10) {
            if mode == .resultSets, let summary {
                diffFilterChip(label: "全部", count: summary.rows.count, target: nil, color: .primary)
                diffFilterChip(label: "新增", count: summary.addedCount, target: .added, color: .green)
                diffFilterChip(label: "删除", count: summary.removedCount, target: .removed, color: .red)
                diffFilterChip(label: "变更", count: summary.modifiedCount, target: .modified, color: .orange)
                diffFilterChip(label: "相同", count: summary.unchangedCount, target: .unchanged, color: .secondary)
                if summary.truncated {
                    Text("（大结果集仅比对前 2,000 行）").foregroundStyle(.tertiary)
                }
            } else if let src = rowDiffSource, src.result.rows.count >= 2 {
                let safeA = min(max(0, rowIndexA), src.result.rows.count - 1)
                let safeB = min(max(0, rowIndexB), src.result.rows.count - 1)
                let rowA = src.result.rows[safeA]
                let rowB = src.result.rows[safeB]
                let totalCols = src.result.columns.filter { $0 != "__dbx_ctid" && $0 != "__dbx_rowid" }.count
                let diffCount = src.result.columns.indices.filter { idx in
                    src.result.columns[idx] != "__dbx_ctid" && src.result.columns[idx] != "__dbx_rowid"
                        && ((idx < rowA.count ? rowA[idx] : nil) != (idx < rowB.count ? rowB[idx] : nil))
                }.count
                Text("共 \(totalCols) 列 · 差异字段 \(diffCount) 个")
                    .foregroundStyle(diffCount > 0 ? .orange : .green)
            }
            Spacer()
        }
        .font(.caption.monospacedDigit())
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func diffFilterChip(label: String, count: Int, target: DiffRowStatus?, color: Color) -> some View {
        let isActive = statusFilter == target
        return Button {
            if target == .unchanged && onlyDifferences {
                onlyDifferences = false
            }
            statusFilter = isActive ? nil : target
        } label: {
            Text("\(label)：\(count)")
                .foregroundStyle(isActive ? .white : color)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(
                    isActive ? color : color.opacity(0.1),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 后台 Diff 计算

    private func recomputeResultDiff() async {
        guard let l = leftSource?.result, let r = rightSource?.result else {
            summary = nil
            return
        }
        isComputing = true
        let alignCol = alignColumnName
        let computed = await Task.detached(priority: .userInitiated) {
            Self.computeDiff(left: l, right: r, alignColumn: alignCol)
        }.value
        summary = computed
        isComputing = false
    }

    private nonisolated static func computeDiff(
        left: QueryResultSet,
        right: QueryResultSet,
        alignColumn: String
    ) -> ComputedDiffSummary {
        let maxRows = 2000
        let leftTrunc = left.rows.count > maxRows
        let rightTrunc = right.rows.count > maxRows
        let leftRows = Array(left.rows.prefix(maxRows))
        let rightRows = Array(right.rows.prefix(maxRows))

        // 合并列清单（保持基准列顺序，追加对比集新增列）
        var mergedCols: [String] = []
        var seen = Set<String>()
        for c in left.columns where c != "__dbx_ctid" && seen.insert(c).inserted {
            mergedCols.append(c)
        }
        for c in right.columns where c != "__dbx_ctid" && seen.insert(c).inserted {
            mergedCols.append(c)
        }

        let leftColMap = Dictionary(left.columns.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let rightColMap = Dictionary(right.columns.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })

        func project(_ row: [String?], map: [String: Int]) -> [String?] {
            mergedCols.map { col in
                guard let idx = map[col], idx < row.count else { return nil }
                return row[idx]
            }
        }

        var diffRows: [ComputedDiffRow] = []
        var added = 0, removed = 0, modified = 0, unchanged = 0

        if alignColumn != "__ROW_INDEX__",
           let lKeyIdx = leftColMap[alignColumn],
           let rKeyIdx = rightColMap[alignColumn]
        {
            var rightByKey: [String: [([String?], Int)]] = [:]
            for (i, row) in rightRows.enumerated() {
                let k = (rKeyIdx < row.count ? row[rKeyIdx] : nil) ?? "NULL"
                rightByKey[k, default: []].append((row, i))
            }
            var matchedRightIndices = Set<Int>()
            var nextID = 0

            for row in leftRows {
                let k = (lKeyIdx < row.count ? row[lKeyIdx] : nil) ?? "NULL"
                let lProj = project(row, map: leftColMap)
                if var bucket = rightByKey[k], !bucket.isEmpty {
                    let (rRow, rIdx) = bucket.removeFirst()
                    rightByKey[k] = bucket
                    matchedRightIndices.insert(rIdx)
                    let rProj = project(rRow, map: rightColMap)
                    var changed = Set<Int>()
                    for cIdx in mergedCols.indices where lProj[cIdx] != rProj[cIdx] {
                        changed.insert(cIdx)
                    }
                    let status: DiffRowStatus = changed.isEmpty ? .unchanged : .modified
                    if status == .modified { modified += 1 } else { unchanged += 1 }
                    diffRows.append(ComputedDiffRow(
                        id: nextID,
                        keyLabel: k,
                        status: status,
                        leftValues: lProj,
                        rightValues: rProj,
                        changedColumnIndices: changed
                    ))
                } else {
                    removed += 1
                    diffRows.append(ComputedDiffRow(
                        id: nextID,
                        keyLabel: k,
                        status: .removed,
                        leftValues: lProj,
                        rightValues: Array(repeating: nil, count: mergedCols.count),
                        changedColumnIndices: Set(mergedCols.indices)
                    ))
                }
                nextID += 1
            }

            for (i, rRow) in rightRows.enumerated() where !matchedRightIndices.contains(i) {
                let k = (rKeyIdx < rRow.count ? rRow[rKeyIdx] : nil) ?? "NULL"
                let rProj = project(rRow, map: rightColMap)
                added += 1
                diffRows.append(ComputedDiffRow(
                    id: nextID,
                    keyLabel: k,
                    status: .added,
                    leftValues: Array(repeating: nil, count: mergedCols.count),
                    rightValues: rProj,
                    changedColumnIndices: Set(mergedCols.indices)
                ))
                nextID += 1
            }
        } else {
            let count = max(leftRows.count, rightRows.count)
            for i in 0..<count {
                if i < leftRows.count && i < rightRows.count {
                    let lProj = project(leftRows[i], map: leftColMap)
                    let rProj = project(rightRows[i], map: rightColMap)
                    var changed = Set<Int>()
                    for cIdx in mergedCols.indices where lProj[cIdx] != rProj[cIdx] {
                        changed.insert(cIdx)
                    }
                    let status: DiffRowStatus = changed.isEmpty ? .unchanged : .modified
                    if status == .modified { modified += 1 } else { unchanged += 1 }
                    diffRows.append(ComputedDiffRow(
                        id: i,
                        keyLabel: "#\(i + 1)",
                        status: status,
                        leftValues: lProj,
                        rightValues: rProj,
                        changedColumnIndices: changed
                    ))
                } else if i < leftRows.count {
                    removed += 1
                    diffRows.append(ComputedDiffRow(
                        id: i,
                        keyLabel: "#\(i + 1)",
                        status: .removed,
                        leftValues: project(leftRows[i], map: leftColMap),
                        rightValues: Array(repeating: nil, count: mergedCols.count),
                        changedColumnIndices: Set(mergedCols.indices)
                    ))
                } else {
                    added += 1
                    diffRows.append(ComputedDiffRow(
                        id: i,
                        keyLabel: "#\(i + 1)",
                        status: .added,
                        leftValues: Array(repeating: nil, count: mergedCols.count),
                        rightValues: project(rightRows[i], map: rightColMap),
                        changedColumnIndices: Set(mergedCols.indices)
                    ))
                }
            }
        }

        return ComputedDiffSummary(
            columns: mergedCols,
            rows: diffRows,
            addedCount: added,
            removedCount: removed,
            modifiedCount: modified,
            unchangedCount: unchanged,
            truncated: leftTrunc || rightTrunc
        )
    }

    private func copyMarkdownReport() {
        var lines: [String] = []
        if mode == .resultSets, let summary {
            lines.append("| 状态 | Key | " + summary.columns.joined(separator: " | ") + " |")
            lines.append("| --- | --- | " + summary.columns.map { _ in "---" }.joined(separator: " | ") + " |")
            let rows = onlyDifferences ? summary.rows.filter { $0.status != .unchanged } : summary.rows
            for row in rows.prefix(500) {
                let cells = summary.columns.indices.map { cIdx -> String in
                    let l = (cIdx < row.leftValues.count ? row.leftValues[cIdx] : nil) ?? "NULL"
                    let r = (cIdx < row.rightValues.count ? row.rightValues[cIdx] : nil) ?? "NULL"
                    if row.status == .modified && row.changedColumnIndices.contains(cIdx) {
                        return "`\(l)` → `\(r)`"
                    }
                    return row.status == .removed ? l : r
                }
                lines.append("| \(row.status.rawValue) | \(row.keyLabel) | " + cells.joined(separator: " | ") + " |")
            }
        } else if let src = rowDiffSource, src.result.rows.count >= 2 {
            let safeA = min(max(0, rowIndexA), src.result.rows.count - 1)
            let safeB = min(max(0, rowIndexB), src.result.rows.count - 1)
            let rowA = src.result.rows[safeA]
            let rowB = src.result.rows[safeB]
            lines.append("| 字段名 | 行 #\(safeA + 1) | 行 #\(safeB + 1) | 状态 |")
            lines.append("| --- | --- | --- | --- |")
            for idx in src.result.columns.indices where src.result.columns[idx] != "__dbx_ctid" {
                let a = (idx < rowA.count ? rowA[idx] : nil) ?? "NULL"
                let b = (idx < rowB.count ? rowB[idx] : nil) ?? "NULL"
                if onlyDifferences && a == b { continue }
                lines.append("| \(src.result.columns[idx]) | \(a) | \(b) | \(a == b ? "相同" : "差异") |")
            }
        }
        guard !lines.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        copyNotice = "差异报告已复制"
    }

    private func copySyncPatchSQL() {
        guard let summary else { return }
        let engine = request.engine
        let tablePlaceholder = SQLBuilder.quoteIdent("target_table", engine: engine)
        let qIdent: (String) -> String = { SQLBuilder.quoteIdent($0, engine: engine) }
        let sqlVal: (String?) -> String = { SQLBuilder.sqlLiteral($0, engine: engine) }
        let keyColIdx: Int? = alignColumnName == "__ROW_INDEX__"
            ? (summary.columns.isEmpty ? nil : 0)
            : summary.columns.firstIndex(of: alignColumnName)

        var stmts: [String] = [
            "-- Sync Patch SQL (将基准 A 同步至对比 B；请先替换表名 target_table 并核对 WHERE 条件)"
        ]
        for row in summary.rows {
            switch row.status {
            case .unchanged:
                continue
            case .added:
                let cols = summary.columns.map(qIdent).joined(separator: ", ")
                let vals = summary.columns.indices.map { cIdx in
                    sqlVal(cIdx < row.rightValues.count ? row.rightValues[cIdx] : nil)
                }.joined(separator: ", ")
                stmts.append("INSERT INTO \(tablePlaceholder) (\(cols)) VALUES (\(vals));")
            case .removed:
                if let kIdx = keyColIdx {
                    let kCol = qIdent(summary.columns[kIdx])
                    let kVal = kIdx < row.leftValues.count ? row.leftValues[kIdx] : nil
                    let whereClause = kVal == nil ? "\(kCol) IS NULL" : "\(kCol) = \(sqlVal(kVal))"
                    stmts.append("DELETE FROM \(tablePlaceholder) WHERE \(whereClause);")
                }
            case .modified:
                let setClauses = row.changedColumnIndices.sorted().compactMap { cIdx -> String? in
                    guard cIdx < summary.columns.count else { return nil }
                    let col = qIdent(summary.columns[cIdx])
                    let newVal = cIdx < row.rightValues.count ? row.rightValues[cIdx] : nil
                    return "\(col) = \(sqlVal(newVal))"
                }
                guard !setClauses.isEmpty, let kIdx = keyColIdx else { continue }
                let kCol = qIdent(summary.columns[kIdx])
                let kVal = kIdx < row.leftValues.count ? row.leftValues[kIdx] : nil
                let whereClause = kVal == nil ? "\(kCol) IS NULL" : "\(kCol) = \(sqlVal(kVal))"
                stmts.append("UPDATE \(tablePlaceholder) SET \(setClauses.joined(separator: ", ")) WHERE \(whereClause);")
            }
        }
        guard stmts.count > 1 else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(stmts.joined(separator: "\n"), forType: .string)
        copyNotice = "已复制 \(stmts.count - 1) 条同步 SQL 补丁"
    }
}
