import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ERDiagramTarget: Identifiable, Hashable, Sendable {
    var id: String { "\(connectionID)::\(database)::\(schema ?? "")" }
    let connectionID: String
    let database: String
    let schema: String?
}

struct ERDTableNode: Identifiable, Sendable {
    var id: String { name }
    let name: String
    let comment: String?
    let columns: [ColumnMetadata]
    let foreignKeys: [ForeignKeyMetadata]

    var fkColumnNames: Set<String> {
        Set(foreignKeys.flatMap(\.columns).map { $0.lowercased() })
    }

    var cardWidth: CGFloat { 248 }
    var visibleColumnCount: Int { min(columns.count, 18) }
    var cardHeight: CGFloat {
        let headerH: CGFloat = 34
        let rowH: CGFloat = 21
        let footerH: CGFloat = columns.count > 18 ? 22 : 8
        return headerH + CGFloat(max(1, visibleColumnCount)) * rowH + footerH
    }
}

struct ERDRelationEdge: Identifiable, Hashable, Sendable {
    let id: String
    let fromTable: String
    let fromColumns: [String]
    let toTable: String
    let toColumns: [String]
    let constraintName: String
}

struct ERDiagramSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState
    let target: ERDiagramTarget

    @State private var nodes: [ERDTableNode] = []
    @State private var edges: [ERDRelationEdge] = []
    @State private var positions: [String: CGPoint] = [:]
    @State private var isLoading: Bool = true
    @State private var loadProgress: String = "正在读取数据表列表…"
    @State private var loadError: String? = nil

    @State private var searchText: String = ""
    @State private var onlyRelatedTables: Bool = false
    @State private var selectedTableName: String? = nil
    @State private var zoomScale: CGFloat = 1.0
    @State private var canvasOffset: CGSize = .zero
    @State private var dragStartOffset: CGSize? = nil
    @State private var draggingNodeName: String? = nil
    @State private var draggingNodeOrigin: CGPoint? = nil
    @State private var exportNotice: String? = nil

    private var connectionProfile: ConnectionProfile? {
        appState.profile(for: target.connectionID)
    }

    private var relatedTableSet: Set<String> {
        var set = Set<String>()
        for e in edges {
            set.insert(e.fromTable)
            set.insert(e.toTable)
        }
        return set
    }

    private var filteredNodes: [ERDTableNode] {
        let kw = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let related = relatedTableSet
        return nodes.filter { node in
            if onlyRelatedTables && !related.contains(node.name) {
                return false
            }
            if !kw.isEmpty {
                return node.name.lowercased().contains(kw)
                    || (node.comment?.lowercased().contains(kw) ?? false)
            }
            return true
        }
    }

    private var filteredNodeNames: Set<String> {
        Set(filteredNodes.map(\.name))
    }

    private var filteredEdges: [ERDRelationEdge] {
        let visible = filteredNodeNames
        return edges.filter { visible.contains($0.fromTable) && visible.contains($0.toTable) }
    }

    private var highlightedTables: Set<String> {
        guard let selected = selectedTableName else { return [] }
        var result: Set<String> = [selected]
        for edge in filteredEdges {
            if edge.fromTable == selected {
                result.insert(edge.toTable)
            } else if edge.toTable == selected {
                result.insert(edge.fromTable)
            }
        }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            headerToolbar
            Divider()
            filterAndZoomBar
            Divider()

            ZStack {
                Color(nsColor: .underPageBackgroundColor)

                if isLoading {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text(loadProgress)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let loadError {
                    ContentUnavailableView(
                        "加载 ER 图失败",
                        systemImage: "exclamationmark.triangle",
                        description: Text(loadError)
                    )
                } else if filteredNodes.isEmpty {
                    ContentUnavailableView(
                        "暂无可展示的数据表",
                        systemImage: "rectangle.3.group",
                        description: Text(onlyRelatedTables ? "当前过滤条件下没有存在外键关联的数据表，可取消「仅显示关联表」。" : "当前数据库/Schema 暂无数据表或未匹配到搜索词。")
                    )
                } else {
                    erdCanvas
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            footerBar
        }
        .frame(minWidth: 1020, minHeight: 680)
        .task(id: target.id) {
            await loadDiagramMetadata()
        }
    }

    // MARK: - 顶部工具栏

    private var headerToolbar: some View {
        HStack(spacing: 10) {
            Label("可视化 ER 关系图 (ERD)", systemImage: "point.3.connected.trianglepath.dotted")
                .font(.title3.weight(.semibold))
            Text("\(target.database)\(target.schema.map { ".\($0)" } ?? "")")
                .font(.callout)
                .foregroundStyle(.secondary)

            Spacer()

            if let exportNotice {
                Text(exportNotice)
                    .font(.caption)
                    .foregroundStyle(.green)
                    .lineLimit(1)
            }

            Menu {
                Button {
                    exportPNG()
                } label: {
                    Label("导出为 PNG 图片 (2x Retina)…", systemImage: "photo")
                }
                Button {
                    exportSVG()
                } label: {
                    Label("导出为 SVG 矢量图…", systemImage: "scribble.variable")
                }
                Divider()
                Button {
                    exportMermaidFile()
                } label: {
                    Label("导出 Mermaid (.mmd)…", systemImage: "doc.plaintext")
                }
                Button {
                    copyMermaidToClipboard()
                } label: {
                    Label("复制 Mermaid ER 代码", systemImage: "doc.on.doc")
                }
            } label: {
                Label("导出", systemImage: "square.and.arrow.up")
            }
            .menuStyle(.borderedButton)
            .controlSize(.small)
            .disabled(filteredNodes.isEmpty)

            Button {
                Task { await loadDiagramMetadata() }
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isLoading)

            Button("关闭") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    // MARK: - 筛选与缩放栏

    private var filterAndZoomBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("按表名或注释过滤…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.callout)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(width: 220)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.7))

            Toggle("仅显示有外键关系的表", isOn: $onlyRelatedTables)
                .toggleStyle(.checkbox)
                .font(.caption)

            if let selectedTableName {
                HStack(spacing: 6) {
                    Text("已高亮：\(selectedTableName)（关联 \(max(0, highlightedTables.count - 1)) 张表）")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                    Button("清除选中") {
                        self.selectedTableName = nil
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.accentColor.opacity(0.10), in: Capsule())
            }

            Spacer()

            HStack(spacing: 6) {
                Button {
                    zoomScale = max(0.35, zoomScale - 0.15)
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Text("\(Int(round(zoomScale * 100)))%")
                    .font(.caption.monospacedDigit())
                    .frame(width: 42)

                Button {
                    zoomScale = min(2.0, zoomScale + 0.15)
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("重置视图") {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        zoomScale = 1.0
                        canvasOffset = .zero
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("自动重排") {
                    withAnimation(.easeInOut(duration: 0.22)) {
                        positions = Self.computeInitialLayout(nodes: nodes, edges: edges)
                        canvasOffset = .zero
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar.opacity(0.65))
    }

    // MARK: - 交互式画布

    private var erdCanvas: some View {
        GeometryReader { _ in
            ZStack(alignment: .topLeading) {
                // 空白背景点击取消选中 & 拖拽平移
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        selectedTableName = nil
                    }
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                if dragStartOffset == nil {
                                    dragStartOffset = canvasOffset
                                }
                                if let start = dragStartOffset {
                                    canvasOffset = CGSize(
                                        width: start.width + value.translation.width,
                                        height: start.height + value.translation.height
                                    )
                                }
                            }
                            .onEnded { _ in
                                dragStartOffset = nil
                            }
                    )

                // 缩放与平移容器
                ZStack(alignment: .topLeading) {
                    erdEdgesLayer(nodes: filteredNodes, edges: filteredEdges, positions: positions)

                    ForEach(filteredNodes) { node in
                        let pos = positions[node.name] ?? CGPoint(x: 60, y: 60)
                        let isHighlighted = highlightedTables.isEmpty || highlightedTables.contains(node.name)
                        let isSelected = selectedTableName == node.name

                        ERDTableCardView(
                            node: node,
                            isSelected: isSelected,
                            isDimmed: !isHighlighted,
                            onSelect: {
                                selectedTableName = (selectedTableName == node.name) ? nil : node.name
                            },
                            onOpenDesigner: {
                                openDesigner(for: node.name)
                            }
                        )
                        .position(x: pos.x + node.cardWidth / 2, y: pos.y + node.cardHeight / 2)
                        .gesture(
                            DragGesture()
                                .onChanged { value in
                                    if draggingNodeName != node.name {
                                        draggingNodeName = node.name
                                        draggingNodeOrigin = positions[node.name] ?? pos
                                    }
                                    if let origin = draggingNodeOrigin {
                                        positions[node.name] = CGPoint(
                                            x: max(12, origin.x + value.translation.width),
                                            y: max(12, origin.y + value.translation.height)
                                        )
                                    }
                                }
                                .onEnded { _ in
                                    draggingNodeName = nil
                                    draggingNodeOrigin = nil
                                }
                        )
                    }
                }
                .scaleEffect(zoomScale, anchor: .topLeading)
                .offset(canvasOffset)
            }
            .clipped()
            .gesture(
                MagnificationGesture()
                    .onChanged { value in
                        zoomScale = min(2.0, max(0.35, value))
                    }
            )
        }
    }

    @ViewBuilder
    private func erdEdgesLayer(
        nodes: [ERDTableNode],
        edges: [ERDRelationEdge],
        positions: [String: CGPoint]
    ) -> some View {
        let nodeByName = Dictionary(uniqueKeysWithValues: nodes.map { ($0.name, $0) })
        let activeHighlight = highlightedTables

        Canvas { context, _ in
            for edge in edges {
                guard let fromNode = nodeByName[edge.fromTable],
                      let toNode = nodeByName[edge.toTable],
                      let fromPos = positions[edge.fromTable],
                      let toPos = positions[edge.toTable]
                else { continue }

                let isRelHighlighted = activeHighlight.isEmpty
                    || edge.fromTable == selectedTableName
                    || edge.toTable == selectedTableName

                let (startPt, endPt, ctrl1, ctrl2) = Self.edgeControlPoints(
                    fromPos: fromPos,
                    fromSize: CGSize(width: fromNode.cardWidth, height: fromNode.cardHeight),
                    toPos: toPos,
                    toSize: CGSize(width: toNode.cardWidth, height: toNode.cardHeight)
                )

                var path = Path()
                path.move(to: startPt)
                path.addCurve(to: endPt, control1: ctrl1, control2: ctrl2)

                let strokeColor: Color = isRelHighlighted
                    ? (selectedTableName != nil ? .accentColor : .secondary.opacity(0.75))
                    : .secondary.opacity(0.18)
                let lineWidth: CGFloat = (selectedTableName != nil && isRelHighlighted) ? 2.2 : 1.3

                context.stroke(path, with: .color(strokeColor), lineWidth: lineWidth)

                // Source dot (N side)
                let dotRect = CGRect(x: startPt.x - 3.5, y: startPt.y - 3.5, width: 7, height: 7)
                context.fill(Path(ellipseIn: dotRect), with: .color(strokeColor))

                // Target diamond / bar (1 side)
                let targetRect = CGRect(x: endPt.x - 4, y: endPt.y - 4, width: 8, height: 8)
                context.stroke(Path(ellipseIn: targetRect), with: .color(strokeColor), lineWidth: 1.5)
            }
        }
        .allowsHitTesting(false)
    }

    private var footerBar: some View {
        HStack(spacing: 14) {
            Text("数据表：\(filteredNodes.count) / \(nodes.count)")
            Text("外键关系：\(filteredEdges.count)")
            Spacer()
            Text("提示：拖拽空白区平移画布 · 拖拽表卡片自由排版 · 单击高亮关联表 · 双击表卡片跳转表设计器")
                .foregroundStyle(.tertiary)
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: - 跳转表设计器

    private func openDesigner(for tableName: String) {
        guard let profile = connectionProfile else { return }
        dismiss()
        Task {
            await appState.openEditTableDesigner(
                connection: profile,
                database: target.database,
                schema: target.schema,
                tableName: tableName
            )
        }
    }

    // MARK: - 并发加载表与外键元数据

    private func loadDiagramMetadata() async {
        isLoading = true
        loadError = nil
        loadProgress = "正在读取数据表列表…"

        do {
            let tables = try await appState.backend.listTables(
                connectionId: target.connectionID,
                database: target.database,
                schema: target.schema
            )
            let baseTables = tables.filter { !$0.tableType.uppercased().contains("VIEW") }
            let total = baseTables.count
            if total == 0 {
                nodes = []
                edges = []
                positions = [:]
                isLoading = false
                return
            }

            var loadedNodes: [ERDTableNode] = []
            loadedNodes.reserveCapacity(total)
            let backend = appState.backend
            let connID = target.connectionID
            let db = target.database
            let sch = target.schema
            let maxConcurrency = 6
            var nextIdx = 0
            var completed = 0

            try await withThrowingTaskGroup(of: ERDTableNode.self) { group in
                let initial = min(maxConcurrency, total)
                while nextIdx < initial {
                    let tbl = baseTables[nextIdx]
                    nextIdx += 1
                    group.addTask {
                        async let cols = backend.getColumns(connectionId: connID, database: db, schema: sch, table: tbl.name)
                        async let fks = backend.listTableForeignKeys(connectionId: connID, database: db, schema: sch, table: tbl.name)
                        let loadedCols = (try? await cols) ?? []
                        let loadedFks = (try? await fks) ?? []
                        return ERDTableNode(name: tbl.name, comment: tbl.comment, columns: loadedCols, foreignKeys: loadedFks)
                    }
                }

                while let node = try await group.next() {
                    loadedNodes.append(node)
                    completed += 1
                    loadProgress = "正在加载表结构与外键关系 (\(completed)/\(total))…"
                    if nextIdx < total {
                        let tbl = baseTables[nextIdx]
                        nextIdx += 1
                        group.addTask {
                            async let cols = backend.getColumns(connectionId: connID, database: db, schema: sch, table: tbl.name)
                            async let fks = backend.listTableForeignKeys(connectionId: connID, database: db, schema: sch, table: tbl.name)
                            let loadedCols = (try? await cols) ?? []
                            let loadedFks = (try? await fks) ?? []
                            return ERDTableNode(name: tbl.name, comment: tbl.comment, columns: loadedCols, foreignKeys: loadedFks)
                        }
                    }
                }
            }

            let tableNameLookup = Dictionary(
                uniqueKeysWithValues: loadedNodes.map { ($0.name.lowercased(), $0.name) }
            )
            var loadedEdges: [ERDRelationEdge] = []
            for node in loadedNodes {
                for fk in node.foreignKeys {
                    guard let targetName = tableNameLookup[fk.referencedTable.lowercased()] else { continue }
                    let edgeID = "\(node.name)::\(fk.name)::\(targetName)"
                    loadedEdges.append(ERDRelationEdge(
                        id: edgeID,
                        fromTable: node.name,
                        fromColumns: fk.columns,
                        toTable: targetName,
                        toColumns: fk.referencedColumns,
                        constraintName: fk.name
                    ))
                }
            }

            // 按连接度降序 + 名称排序
            var degree: [String: Int] = [:]
            for e in loadedEdges {
                degree[e.fromTable, default: 0] += 1
                degree[e.toTable, default: 0] += 1
            }
            loadedNodes.sort { a, b in
                let da = degree[a.name, default: 0]
                let dbDeg = degree[b.name, default: 0]
                if da != dbDeg { return da > dbDeg }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }

            nodes = loadedNodes
            edges = loadedEdges
            positions = Self.computeInitialLayout(nodes: loadedNodes, edges: loadedEdges)
            isLoading = false
        } catch {
            loadError = error.localizedDescription
            isLoading = false
        }
    }

    // MARK: - 布局与连线几何

    private static func computeInitialLayout(nodes: [ERDTableNode], edges: [ERDRelationEdge]) -> [String: CGPoint] {
        guard !nodes.isEmpty else { return [:] }
        let colsPerRow = max(2, min(5, Int(ceil(sqrt(Double(nodes.count))))))
        let hGap: CGFloat = 76
        let vGap: CGFloat = 56
        let margin: CGFloat = 40

        var result: [String: CGPoint] = [:]
        var currentY = margin
        var idx = 0
        while idx < nodes.count {
            let rowEnd = min(idx + colsPerRow, nodes.count)
            let rowSlice = nodes[idx..<rowEnd]
            var currentX = margin
            var maxRowH: CGFloat = 0
            for node in rowSlice {
                result[node.name] = CGPoint(x: currentX, y: currentY)
                currentX += node.cardWidth + hGap
                maxRowH = max(maxRowH, node.cardHeight)
            }
            currentY += maxRowH + vGap
            idx = rowEnd
        }
        return result
    }

    private static func edgeControlPoints(
        fromPos: CGPoint,
        fromSize: CGSize,
        toPos: CGPoint,
        toSize: CGSize
    ) -> (CGPoint, CGPoint, CGPoint, CGPoint) {
        let fromCenter = CGPoint(x: fromPos.x + fromSize.width / 2, y: fromPos.y + fromSize.height / 2)
        let toCenter = CGPoint(x: toPos.x + toSize.width / 2, y: toPos.y + toSize.height / 2)

        if fromPos == toPos {
            // Self-referencing FK loop
            let start = CGPoint(x: fromPos.x + fromSize.width, y: fromPos.y + 44)
            let end = CGPoint(x: fromPos.x + fromSize.width, y: fromPos.y + min(fromSize.height - 16, 84))
            return (
                start,
                end,
                CGPoint(x: start.x + 52, y: start.y - 18),
                CGPoint(x: end.x + 52, y: end.y + 18)
            )
        }

        let startPt: CGPoint
        let endPt: CGPoint
        if toCenter.x >= fromCenter.x {
            startPt = CGPoint(x: fromPos.x + fromSize.width, y: fromCenter.y)
            endPt = CGPoint(x: toPos.x, y: toCenter.y)
        } else {
            startPt = CGPoint(x: fromPos.x, y: fromCenter.y)
            endPt = CGPoint(x: toPos.x + toSize.width, y: toCenter.y)
        }
        let dx = max(48, abs(endPt.x - startPt.x) * 0.45)
        let dir: CGFloat = toCenter.x >= fromCenter.x ? 1 : -1
        let c1 = CGPoint(x: startPt.x + dir * dx, y: startPt.y)
        let c2 = CGPoint(x: endPt.x - dir * dx, y: endPt.y)
        return (startPt, endPt, c1, c2)
    }

    // MARK: - 导出 PNG / SVG / Mermaid

    private func diagramBounds(for activeNodes: [ERDTableNode]) -> CGRect {
        var minX: CGFloat = .greatestFiniteMagnitude
        var minY: CGFloat = .greatestFiniteMagnitude
        var maxX: CGFloat = 0
        var maxY: CGFloat = 0
        for node in activeNodes {
            let p = positions[node.name] ?? CGPoint(x: 40, y: 40)
            minX = min(minX, p.x)
            minY = min(minY, p.y)
            maxX = max(maxX, p.x + node.cardWidth)
            maxY = max(maxY, p.y + node.cardHeight)
        }
        if minX == .greatestFiniteMagnitude {
            return CGRect(x: 0, y: 0, width: 800, height: 600)
        }
        return CGRect(
            x: max(0, minX - 40),
            y: max(0, minY - 40),
            width: (maxX - minX) + 80,
            height: (maxY - minY) + 80
        )
    }

    @MainActor
    private func exportPNG() {
        let activeNodes = filteredNodes
        let activeEdges = filteredEdges
        let bounds = diagramBounds(for: activeNodes)
        let shiftedPositions = Dictionary(uniqueKeysWithValues: activeNodes.map { node in
            let p = positions[node.name] ?? CGPoint(x: 40, y: 40)
            return (node.name, CGPoint(x: p.x - bounds.minX, y: p.y - bounds.minY))
        })

        let snapshotView = ZStack(alignment: .topLeading) {
            Color(nsColor: .windowBackgroundColor)
            erdEdgesLayer(nodes: activeNodes, edges: activeEdges, positions: shiftedPositions)
            ForEach(activeNodes) { node in
                let p = shiftedPositions[node.name] ?? .zero
                ERDTableCardView(
                    node: node,
                    isSelected: false,
                    isDimmed: false,
                    onSelect: {},
                    onOpenDesigner: {}
                )
                .position(x: p.x + node.cardWidth / 2, y: p.y + node.cardHeight / 2)
            }
        }
        .frame(width: bounds.width, height: bounds.height)

        let renderer = ImageRenderer(content: snapshotView)
        renderer.scale = 2.0
        guard let nsImage = renderer.nsImage,
              let tiff = nsImage.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:])
        else { return }

        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(target.database)-erd.png"
        panel.allowedContentTypes = [.png]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try png.write(to: url, options: .atomic)
            exportNotice = "已导出 PNG：\(url.lastPathComponent)"
        } catch {
            exportNotice = "导出失败：\(error.localizedDescription)"
        }
    }

    private func exportSVG() {
        let svg = buildSVGString()
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(target.database)-erd.svg"
        panel.allowedContentTypes = [.svg]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try svg.write(to: url, atomically: true, encoding: .utf8)
            exportNotice = "已导出 SVG：\(url.lastPathComponent)"
        } catch {
            exportNotice = "导出失败：\(error.localizedDescription)"
        }
    }

    private func exportMermaidFile() {
        let mermaid = buildMermaidString()
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(target.database)-erd.mmd"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try mermaid.write(to: url, atomically: true, encoding: .utf8)
            exportNotice = "已导出 Mermaid：\(url.lastPathComponent)"
        } catch {
            exportNotice = "导出失败：\(error.localizedDescription)"
        }
    }

    private func copyMermaidToClipboard() {
        let mermaid = buildMermaidString()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(mermaid, forType: .string)
        exportNotice = "Mermaid ER 代码已复制到剪贴板"
    }

    private func buildMermaidString() -> String {
        var lines: [String] = ["erDiagram"]
        for node in filteredNodes {
            let safeTable = sanitizeMermaidIdent(node.name)
            lines.append("    \(safeTable) {")
            let fkSet = node.fkColumnNames
            for col in node.columns {
                let colType = sanitizeMermaidType(col.dataType)
                let colName = sanitizeMermaidIdent(col.name)
                var markers: [String] = []
                if col.isPrimaryKey { markers.append("PK") }
                if fkSet.contains(col.name.lowercased()) { markers.append("FK") }
                let markerStr = markers.isEmpty ? "" : " " + markers.joined(separator: ",")
                lines.append("        \(colType) \(colName)\(markerStr)")
            }
            lines.append("    }")
        }
        for edge in filteredEdges {
            let fromT = sanitizeMermaidIdent(edge.fromTable)
            let toT = sanitizeMermaidIdent(edge.toTable)
            let label = edge.fromColumns.joined(separator: ", ")
            lines.append("    \(fromT) }o--|| \(toT) : \"\(label)\"")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func buildSVGString() -> String {
        let activeNodes = filteredNodes
        let activeEdges = filteredEdges
        let bounds = diagramBounds(for: activeNodes)
        let nodeByName = Dictionary(uniqueKeysWithValues: activeNodes.map { ($0.name, $0) })

        var svg: [String] = [
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
            "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"\(Int(ceil(bounds.width)))\" height=\"\(Int(ceil(bounds.height)))\" viewBox=\"0 0 \(Int(ceil(bounds.width))) \(Int(ceil(bounds.height)))\">",
            "<rect width=\"100%\" height=\"100%\" fill=\"#f8f9fb\"/>",
            "<style>text{font-family:-apple-system,BlinkMacSystemFont,sans-serif;}</style>",
        ]

        // Edges
        for edge in activeEdges {
            guard let fromNode = nodeByName[edge.fromTable],
                  let toNode = nodeByName[edge.toTable],
                  let rawFrom = positions[edge.fromTable],
                  let rawTo = positions[edge.toTable]
            else { continue }
            let fromPos = CGPoint(x: rawFrom.x - bounds.minX, y: rawFrom.y - bounds.minY)
            let toPos = CGPoint(x: rawTo.x - bounds.minX, y: rawTo.y - bounds.minY)
            let (s, e, c1, c2) = Self.edgeControlPoints(
                fromPos: fromPos,
                fromSize: CGSize(width: fromNode.cardWidth, height: fromNode.cardHeight),
                toPos: toPos,
                toSize: CGSize(width: toNode.cardWidth, height: toNode.cardHeight)
            )
            svg.append(String(
                format: "<path d=\"M %.1f %.1f C %.1f %.1f, %.1f %.1f, %.1f %.1f\" fill=\"none\" stroke=\"#6b7280\" stroke-width=\"1.4\"/>",
                s.x, s.y, c1.x, c1.y, c2.x, c2.y, e.x, e.y
            ))
            svg.append(String(format: "<circle cx=\"%.1f\" cy=\"%.1f\" r=\"3.5\" fill=\"#6b7280\"/>", s.x, s.y))
            svg.append(String(format: "<circle cx=\"%.1f\" cy=\"%.1f\" r=\"4\" fill=\"#ffffff\" stroke=\"#6b7280\" stroke-width=\"1.5\"/>", e.x, e.y))
        }

        // Table cards
        for node in activeNodes {
            let rawPos = positions[node.name] ?? CGPoint(x: 40, y: 40)
            let x = rawPos.x - bounds.minX
            let y = rawPos.y - bounds.minY
            let w = node.cardWidth
            let h = node.cardHeight
            let fkSet = node.fkColumnNames

            svg.append(String(format: "<g transform=\"translate(%.1f, %.1f)\">", x, y))
            svg.append(String(format: "<rect width=\"%.1f\" height=\"%.1f\" rx=\"8\" fill=\"#ffffff\" stroke=\"#d1d5db\" stroke-width=\"1\"/>", w, h))
            svg.append(String(format: "<rect width=\"%.1f\" height=\"32\" rx=\"8\" fill=\"#eef2ff\"/>", w))
            svg.append(String(format: "<rect y=\"24\" width=\"%.1f\" height=\"8\" fill=\"#eef2ff\"/>", w))
            svg.append("<text x=\"12\" y=\"21\" font-size=\"12.5\" font-weight=\"600\" fill=\"#1f2937\">\(escapeXML(node.name))</text>")

            var rowY: CGFloat = 50
            for col in node.columns.prefix(18) {
                let badge = col.isPrimaryKey ? "PK " : (fkSet.contains(col.name.lowercased()) ? "FK " : "")
                let badgeColor = col.isPrimaryKey ? "#d97706" : "#2563eb"
                if !badge.isEmpty {
                    svg.append(String(format: "<text x=\"10\" y=\"%.1f\" font-size=\"9.5\" font-weight=\"700\" fill=\"%@\">%@</text>", rowY, badgeColor, badge))
                }
                svg.append(String(format: "<text x=\"32\" y=\"%.1f\" font-size=\"11\" fill=\"#111827\">%@</text>", rowY, escapeXML(col.name)))
                svg.append(String(format: "<text x=\"%.1f\" y=\"%.1f\" font-size=\"10\" text-anchor=\"end\" fill=\"#6b7280\">%@</text>", w - 10, rowY, escapeXML(col.dataType)))
                rowY += 21
            }
            if node.columns.count > 18 {
                svg.append(String(format: "<text x=\"12\" y=\"%.1f\" font-size=\"10\" fill=\"#9ca3af\">… 另有 %d 列</text>", rowY, node.columns.count - 18))
            }
            svg.append("</g>")
        }

        svg.append("</svg>")
        return svg.joined(separator: "\n")
    }

    private func sanitizeMermaidIdent(_ s: String) -> String {
        let cleaned = s.replacingOccurrences(of: "[^A-Za-z0-9_]", with: "_", options: .regularExpression)
        return cleaned.isEmpty ? "t" : cleaned
    }

    private func sanitizeMermaidType(_ s: String) -> String {
        let base = s.split(separator: "(").first.map(String.init) ?? s
        let cleaned = base.replacingOccurrences(of: "[^A-Za-z0-9_]", with: "_", options: .regularExpression)
        return cleaned.isEmpty ? "text" : cleaned
    }

    private func escapeXML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

private struct ERDTableCardView: View {
    let node: ERDTableNode
    let isSelected: Bool
    let isDimmed: Bool
    let onSelect: () -> Void
    let onOpenDesigner: () -> Void

    var body: some View {
        let fkSet = node.fkColumnNames
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "tablecells")
                    .font(.system(size: 11))
                    .foregroundStyle(isSelected ? .white : Color.accentColor)
                Text(node.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isSelected ? .white : .primary)
                    .lineLimit(1)
                Spacer()
                Button {
                    onOpenDesigner()
                } label: {
                    Image(systemName: "pencil.and.list.clipboard")
                        .font(.system(size: 10.5))
                        .foregroundStyle(isSelected ? .white.opacity(0.9) : .secondary)
                }
                .buttonStyle(.plain)
                .help("在表设计器中打开 \(node.name)")
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(isSelected ? Color.accentColor : Color.accentColor.opacity(0.11))

            Divider()

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(node.columns.prefix(18).enumerated()), id: \.offset) { _, col in
                    let isFK = fkSet.contains(col.name.lowercased())
                    HStack(spacing: 5) {
                        Group {
                            if col.isPrimaryKey {
                                Text("PK")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundStyle(.orange)
                            } else if isFK {
                                Text("FK")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundStyle(.blue)
                            } else {
                                Text("")
                            }
                        }
                        .frame(width: 18, alignment: .leading)

                        Text(col.name)
                            .font(.system(size: 11, weight: col.isPrimaryKey ? .semibold : .regular))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        Text(col.dataType)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 21)
                }
                if node.columns.count > 18 {
                    Text("… 另有 \(node.columns.count - 18) 列")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 10)
                        .frame(height: 22)
                }
            }
            .padding(.bottom, node.columns.count > 18 ? 0 : 8)
        }
        .frame(width: node.cardWidth, height: node.cardHeight, alignment: .top)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(
                    isSelected ? Color.accentColor : Color(nsColor: .separatorColor),
                    lineWidth: isSelected ? 1.8 : 0.9
                )
        )
        .shadow(color: .black.opacity(isSelected ? 0.16 : 0.07), radius: isSelected ? 6 : 3, y: 2)
        .opacity(isDimmed ? 0.28 : 1.0)
        .onTapGesture(count: 2) {
            onOpenDesigner()
        }
        .onTapGesture(count: 1) {
            onSelect()
        }
    }
}
