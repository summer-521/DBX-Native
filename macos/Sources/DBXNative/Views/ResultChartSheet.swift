import AppKit
import Charts
import SwiftUI

enum ResultChartKind: String, CaseIterable, Identifiable {
    case bar = "柱状图"
    case line = "折线图"
    case area = "面积图"
    case pie = "环形图"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .bar: "chart.bar.fill"
        case .line: "chart.xyaxis.line"
        case .area: "chart.line.uptrend.xyaxis"
        case .pie: "chart.pie.fill"
        }
    }
}

enum ResultChartAggregation: String, CaseIterable, Identifiable {
    case raw = "原始值"
    case sum = "求和 (SUM)"
    case avg = "均值 (AVG)"
    case count = "计数 (COUNT)"
    case max = "最大 (MAX)"
    case min = "最小 (MIN)"

    var id: String { rawValue }
}

enum ResultChartSortOrder: String, CaseIterable, Identifiable {
    case original = "原顺序"
    case valueDesc = "数值降序"
    case valueAsc = "数值升序"
    case labelAsc = "标签升序"

    var id: String { rawValue }
}

struct ResultChartPoint: Identifiable {
    let id: Int
    let label: String
    let value: Double
}

struct ResultChartSheet: View {
    @Environment(\.dismiss) private var dismiss

    let title: String
    let result: QueryResultSet

    @State private var chartKind: ResultChartKind = .bar
    @State private var xColumnIndex: Int = 0
    @State private var yColumnIndex: Int = 0
    @State private var aggregation: ResultChartAggregation = .sum
    @State private var sortOrder: ResultChartSortOrder = .original
    @State private var topLimit: Int = 20
    @State private var showValueLabels: Bool = false
    @State private var exportStatus: String? = nil

    private var visibleColumns: [(index: Int, name: String)] {
        result.columns.enumerated().compactMap { idx, name in
            name == "__dbx_ctid" ? nil : (idx, name)
        }
    }

    private var numericColumnIndices: [Int] {
        visibleColumns.compactMap { col in
            let colType = col.index < result.columnTypes.count ? result.columnTypes[col.index].lowercased() : ""
            if colType.contains("int") || colType.contains("decimal") || colType.contains("numeric")
                || colType.contains("float") || colType.contains("double") || colType.contains("real")
                || colType.contains("number") || colType.contains("money")
            {
                return col.index
            }
            let sample = result.rows.prefix(40).compactMap { row -> Double? in
                guard col.index < row.count, let raw = row[col.index]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                    return nil
                }
                return Double(raw)
            }
            return sample.isEmpty ? nil : col.index
        }
    }

    private var xColumnName: String {
        guard xColumnIndex >= 0, xColumnIndex < result.columns.count else { return "X" }
        return result.columns[xColumnIndex]
    }

    private var yColumnName: String {
        if aggregation == .count { return "行数 (COUNT)" }
        guard yColumnIndex >= 0, yColumnIndex < result.columns.count else { return "Y" }
        return result.columns[yColumnIndex]
    }

    private var chartPoints: [ResultChartPoint] {
        guard !result.rows.isEmpty,
              xColumnIndex >= 0, xColumnIndex < result.columns.count
        else { return [] }

        var rawPairs: [(String, Double)] = []
        if aggregation == .raw {
            for (rowIdx, row) in result.rows.enumerated() {
                let rawLabel = (xColumnIndex < row.count ? row[xColumnIndex] : nil) ?? "(NULL)"
                let label = rawLabel.isEmpty ? "(空)" : rawLabel
                let num: Double? = {
                    guard yColumnIndex >= 0, yColumnIndex < row.count,
                          let s = row[yColumnIndex]?.trimmingCharacters(in: .whitespacesAndNewlines)
                    else { return nil }
                    return Double(s)
                }()
                if let num {
                    rawPairs.append((label.isEmpty ? "#\(rowIdx + 1)" : label, num))
                }
            }
        } else {
            var order: [String] = []
            var buckets: [String: [Double]] = [:]
            var counts: [String: Int] = [:]

            for row in result.rows {
                let rawLabel = (xColumnIndex < row.count ? row[xColumnIndex] : nil) ?? "(NULL)"
                let label = rawLabel.isEmpty ? "(空)" : rawLabel
                if counts[label] == nil {
                    order.append(label)
                }
                counts[label, default: 0] += 1

                if aggregation != .count,
                   yColumnIndex >= 0, yColumnIndex < row.count,
                   let s = row[yColumnIndex]?.trimmingCharacters(in: .whitespacesAndNewlines),
                   let num = Double(s)
                {
                    buckets[label, default: []].append(num)
                }
            }

            for label in order {
                switch aggregation {
                case .count:
                    rawPairs.append((label, Double(counts[label] ?? 0)))
                case .sum:
                    if let vals = buckets[label], !vals.isEmpty {
                        rawPairs.append((label, vals.reduce(0, +)))
                    }
                case .avg:
                    if let vals = buckets[label], !vals.isEmpty {
                        rawPairs.append((label, vals.reduce(0, +) / Double(vals.count)))
                    }
                case .max:
                    if let vals = buckets[label], let m = vals.max() {
                        rawPairs.append((label, m))
                    }
                case .min:
                    if let vals = buckets[label], let m = vals.min() {
                        rawPairs.append((label, m))
                    }
                case .raw:
                    break
                }
            }
        }

        switch sortOrder {
        case .original:
            break
        case .valueDesc:
            rawPairs.sort { $0.1 > $1.1 }
        case .valueAsc:
            rawPairs.sort { $0.1 < $1.1 }
        case .labelAsc:
            rawPairs.sort { $0.0.localizedStandardCompare($1.0) == .orderedAscending }
        }

        let limited = topLimit > 0 ? Array(rawPairs.prefix(topLimit)) : rawPairs
        return limited.enumerated().map { idx, pair in
            ResultChartPoint(id: idx, label: truncateLabel(pair.0), value: pair.1)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // 顶部标题栏
            HStack(spacing: 10) {
                Label("结果集图表可视化", systemImage: "chart.bar.xaxis")
                    .font(.title3.weight(.semibold))
                Text(title)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if let exportStatus {
                    Text(exportStatus)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                Button {
                    copyChartToClipboard()
                } label: {
                    Label("复制图片", systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(chartPoints.isEmpty)

                Button {
                    exportChartPNG()
                } label: {
                    Label("导出 PNG…", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(chartPoints.isEmpty)

                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)

            Divider()

            // 配置工具栏（可横向滚动兜底，确保所有选项与标签完整展示不截断、不换行）
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    Picker("图表", selection: $chartKind) {
                        ForEach(ResultChartKind.allCases) { kind in
                            Label(kind.rawValue, systemImage: kind.systemImage).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()

                    HStack(spacing: 4) {
                        Text("X 轴")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                        Picker("", selection: $xColumnIndex) {
                            ForEach(visibleColumns, id: \.index) { col in
                                Text(col.name).tag(col.index)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 118)
                    }

                    HStack(spacing: 4) {
                        Text("Y 轴")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                        Picker("", selection: $yColumnIndex) {
                            ForEach(visibleColumns, id: \.index) { col in
                                Text(col.name).tag(col.index)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 118)
                        .disabled(aggregation == .count)
                    }

                    Picker("聚合", selection: $aggregation) {
                        ForEach(ResultChartAggregation.allCases) { agg in
                            Text(agg.rawValue).tag(agg)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 108)

                    Picker("排序", selection: $sortOrder) {
                        ForEach(ResultChartSortOrder.allCases) { s in
                            Text(s.rawValue).tag(s)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 90)

                    Picker("条数", selection: $topLimit) {
                        Text("前 10").tag(10)
                        Text("前 20").tag(20)
                        Text("前 50").tag(50)
                        Text("前 100").tag(100)
                        Text("全部").tag(0)
                    }
                    .labelsHidden()
                    .frame(width: 74)

                    Toggle("数值标签", isOn: $showValueLabels)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                        .fixedSize()
                }
                .controlSize(.small)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .background(.bar.opacity(0.6))

            Divider()

            // 图表画布
            if chartPoints.isEmpty {
                ContentUnavailableView(
                    "无法绘制图表",
                    systemImage: "chart.bar.xaxis",
                    description: Text("当前选中的 Y 轴列不含可解析的数值，请切换数值列或将聚合方式改为「计数 (COUNT)」。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                chartCanvasView(points: chartPoints, isExport: false)
                    .padding(20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()

            // 底部汇总栏
            HStack(spacing: 16) {
                let vals = chartPoints.map(\.value)
                let sum = vals.reduce(0, +)
                let avg = vals.isEmpty ? 0 : sum / Double(vals.count)
                Text("数据点: \(chartPoints.count)")
                if !vals.isEmpty {
                    Text("合计: \(formatNumber(sum))")
                    Text("均值: \(formatNumber(avg))")
                    Text("最小: \(formatNumber(vals.min() ?? 0))")
                    Text("最大: \(formatNumber(vals.max() ?? 0))")
                }
                Spacer()
                Text("源结果共 \(result.rows.count) 行")
                    .foregroundStyle(.tertiary)
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.bar)
        }
        .frame(minWidth: 980, idealWidth: 1040, minHeight: 580)
        .onAppear {
            pickDefaultAxes()
        }
    }

    @ViewBuilder
    private func chartCanvasView(points: [ResultChartPoint], isExport: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(yColumnName)  按  \(xColumnName)")
                    .font(.headline)
                Spacer()
                Text(aggregation.rawValue)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            switch chartKind {
            case .bar:
                Chart(points) { pt in
                    BarMark(
                        x: .value(xColumnName, pt.label),
                        y: .value(yColumnName, pt.value)
                    )
                    .foregroundStyle(Color.accentColor.gradient)
                    .cornerRadius(4)
                    .annotation(position: .top) {
                        if showValueLabels {
                            Text(formatNumber(pt.value))
                                .font(.system(size: 9.5).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .chartXAxisLabel(xColumnName)
                .chartYAxisLabel(yColumnName)

            case .line:
                Chart(points) { pt in
                    LineMark(
                        x: .value(xColumnName, pt.label),
                        y: .value(yColumnName, pt.value)
                    )
                    .interpolationMethod(.catmullRom)
                    .foregroundStyle(Color.accentColor)
                    .lineStyle(StrokeStyle(lineWidth: 2.2))

                    PointMark(
                        x: .value(xColumnName, pt.label),
                        y: .value(yColumnName, pt.value)
                    )
                    .foregroundStyle(Color.accentColor)
                    .annotation(position: .top) {
                        if showValueLabels {
                            Text(formatNumber(pt.value))
                                .font(.system(size: 9.5).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .chartXAxisLabel(xColumnName)
                .chartYAxisLabel(yColumnName)

            case .area:
                Chart(points) { pt in
                    AreaMark(
                        x: .value(xColumnName, pt.label),
                        y: .value(yColumnName, pt.value)
                    )
                    .interpolationMethod(.catmullRom)
                    .foregroundStyle(
                        LinearGradient(
                            colors: [Color.accentColor.opacity(0.42), Color.accentColor.opacity(0.05)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                    LineMark(
                        x: .value(xColumnName, pt.label),
                        y: .value(yColumnName, pt.value)
                    )
                    .interpolationMethod(.catmullRom)
                    .foregroundStyle(Color.accentColor)
                    .lineStyle(StrokeStyle(lineWidth: 2))
                }
                .chartXAxisLabel(xColumnName)
                .chartYAxisLabel(yColumnName)

            case .pie:
                let positivePoints = points.filter { $0.value > 0 }
                let total = positivePoints.reduce(0.0) { $0 + $1.value }
                HStack(spacing: 24) {
                    Chart(positivePoints) { pt in
                        SectorMark(
                            angle: .value(yColumnName, pt.value),
                            innerRadius: .ratio(0.48),
                            angularInset: 1.5
                        )
                        .cornerRadius(4)
                        .foregroundStyle(by: .value(xColumnName, pt.label))
                    }
                    .chartLegend(position: .trailing, alignment: .center, spacing: 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if !isExport && positivePoints.count <= 15 && total > 0 {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("占比明细")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(positivePoints.prefix(12)) { pt in
                                HStack {
                                    Text(pt.label)
                                        .font(.caption)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(String(format: "%.1f%%", (pt.value / total) * 100))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                        }
                        .frame(width: 170)
                    }
                }
            }
        }
        .padding(isExport ? 24 : 0)
        .background(isExport ? Color(nsColor: .windowBackgroundColor) : Color.clear)
    }

    private func pickDefaultAxes() {
        let cols = visibleColumns
        guard !cols.isEmpty else { return }
        let numSet = Set(numericColumnIndices)

        if let firstNonNumeric = cols.first(where: { !numSet.contains($0.index) }) {
            xColumnIndex = firstNonNumeric.index
        } else {
            xColumnIndex = cols[0].index
        }

        if let firstNumeric = cols.first(where: { numSet.contains($0.index) && $0.index != xColumnIndex }) {
            yColumnIndex = firstNumeric.index
        } else if let anyNumeric = cols.first(where: { numSet.contains($0.index) }) {
            yColumnIndex = anyNumeric.index
        } else {
            yColumnIndex = cols.last?.index ?? 0
            aggregation = .count
        }
    }

    @MainActor
    private func renderPNGData() -> Data? {
        let exportView = chartCanvasView(points: chartPoints, isExport: true)
            .frame(width: 1120, height: 640)
        let renderer = ImageRenderer(content: exportView)
        renderer.scale = 2.0
        guard let nsImage = renderer.nsImage,
              let tiff = nsImage.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff)
        else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    @MainActor
    private func exportChartPNG() {
        guard let pngData = renderPNGData() else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "dbx-chart-\(chartKind.rawValue).png"
        panel.allowedContentTypes = [.png]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try pngData.write(to: url, options: .atomic)
            exportStatus = "已导出 \(url.lastPathComponent)"
        } catch {
            exportStatus = "导出失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    private func copyChartToClipboard() {
        guard let pngData = renderPNGData(), let image = NSImage(data: pngData) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
        exportStatus = "图表图片已复制到剪贴板"
    }

    private func truncateLabel(_ s: String) -> String {
        s.count > 24 ? String(s.prefix(22)) + "…" : s
    }

    private func formatNumber(_ v: Double) -> String {
        if v.truncatingRemainder(dividingBy: 1) == 0 && abs(v) < 1e12 {
            return String(format: "%.0f", v)
        }
        return String(format: "%.2f", v)
    }
}
