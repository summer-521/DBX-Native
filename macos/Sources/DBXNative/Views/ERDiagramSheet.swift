import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ERDiagramTarget: Identifiable, Hashable, Sendable {
    var id: String {
        let tblPart = (selectedTables ?? []).sorted().joined(separator: ",")
        return "\(connectionID)::\(database)::\(schema ?? "")::\(tblPart)"
    }
    let connectionID: String
    let database: String
    let schema: String?
    let selectedTables: [String]?

    init(
        connectionID: String,
        database: String,
        schema: String? = nil,
        selectedTables: [String]? = nil
    ) {
        self.connectionID = connectionID
        self.database = database
        self.schema = schema
        self.selectedTables = selectedTables
    }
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

    var trimmedComment: String? {
        let trimmed = comment?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    var visibleColumnCount: Int { min(columns.count, 18) }

    func cardWidth(showColumnComments: Bool) -> CGFloat {
        showColumnComments ? 344 : 256
    }

    func cardHeight(showTableComments: Bool) -> CGFloat {
        let headerH: CGFloat = 34
        let commentH: CGFloat = (showTableComments && trimmedComment != nil) ? 20 : 0
        let rowH: CGFloat = 21
        let footerH: CGFloat = columns.count > 18 ? 22 : 8
        return headerH + commentH + CGFloat(max(1, visibleColumnCount)) * rowH + footerH
    }

    /// 返回指定列在卡片内的相对 Y 中心偏移，用于精确锚定连线端点
    func columnAnchorY(columnName: String?, showTableComments: Bool) -> CGFloat {
        let headerH: CGFloat = 34
        let commentH: CGFloat = (showTableComments && trimmedComment != nil) ? 20 : 0
        let rowH: CGFloat = 21
        let totalH = cardHeight(showTableComments: showTableComments)
        guard let target = columnName?.lowercased(), !target.isEmpty,
              let idx = columns.firstIndex(where: { $0.name.lowercased() == target })
        else {
            return totalH / 2
        }
        if idx < 18 {
            return headerH + commentH + (CGFloat(idx) + 0.5) * rowH
        }
        return totalH - 11
    }
}

struct ERDiagramSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState
    let target: ERDiagramTarget

    @State private var allTables: [TableNode] = []
    @State private var activeTableNames: Set<String> = []
    @State private var nodes: [ERDTableNode] = []
    @State private var physicalEdges: [ERDRelationEdge] = []
    @State private var inferredEdges: [ERDRelationEdge] = []
    @State private var manualRelations: [ERDManualRelation] = []
    @State private var hiddenInferredSignatures: Set<String> = []
    @State private var positions: [String: CGPoint] = [:]
    @State private var isLoading: Bool = true
    @State private var loadProgress: String = "正在读取数据表列表…"
    @State private var loadError: String? = nil

    @State private var searchText: String = ""
    @State private var onlyRelatedTables: Bool = false
    @State private var inferLogicalRelations: Bool = true
    @State private var showTableComments: Bool = true
    @State private var showColumnComments: Bool = false
    @State private var showTablePickerPopover: Bool = false
    @State private var draftSelectedTables: Set<String> = []
    @State private var tablePickerSearch: String = ""
    @State private var selectedTableName: String? = nil
    @State private var showRelationManagerPopover: Bool = false
    @State private var draftFromTable: String = ""
    @State private var draftFromColumn: String = ""
    @State private var draftToTable: String = ""
    @State private var draftToColumn: String = ""
    @State private var zoomScale: CGFloat = 1.0
    @State private var canvasOffset: CGSize = .zero
    @State private var dragStartOffset: CGSize? = nil
    @State private var draggingNodeName: String? = nil
    @State private var draggingNodeOrigin: CGPoint? = nil
    @State private var hasManualLayoutEdits: Bool = false
    @State private var exportNotice: String? = nil

    private var customRelationScopeKey: String {
        ERDCustomRelationsStore.scopeKey(
            connectionID: target.connectionID,
            database: target.database,
            schema: target.schema
        )
    }

    private var connectionProfile: ConnectionProfile? {
        appState.profile(for: target.connectionID)
    }

    private var manualEdges: [ERDRelationEdge] {
        let validTables = Dictionary(uniqueKeysWithValues: nodes.map { ($0.name.lowercased(), $0.name) })
        return manualRelations.compactMap { rel in
            guard let fromT = validTables[rel.fromTable.lowercased()],
                  let toT = validTables[rel.toTable.lowercased()]
            else { return nil }
            return ERDRelationEdge(
                id: "manual::\(rel.signatureKey)",
                fromTable: fromT,
                fromColumns: [rel.fromColumn],
                toTable: toT,
                toColumns: [rel.toColumn],
                constraintName: "手动关联",
                kind: .manualLogical
            )
        }
    }

    /// 合并后的有效关联边（优先级：物理外键 > 手动关联 > 智能推断）
    private var edges: [ERDRelationEdge] {
        var result: [ERDRelationEdge] = []
        var seen = Set<String>()
        for e in physicalEdges where seen.insert(e.signatureKey).inserted {
            result.append(e)
        }
        for e in manualEdges where seen.insert(e.signatureKey).inserted {
            result.append(e)
        }
        if inferLogicalRelations {
            for e in inferredEdges where !hiddenInferredSignatures.contains(e.signatureKey) {
                if seen.insert(e.signatureKey).inserted {
                    result.append(e)
                }
            }
        }
        return result
    }

    private var inferredColumnsByTable: [String: Set<String>] {
        var map: [String: Set<String>] = [:]
        for edge in filteredEdges where edge.kind == .inferredLogical {
            for col in edge.fromColumns {
                map[edge.fromTable, default: []].insert(col.lowercased())
            }
        }
        return map
    }

    private var manualColumnsByTable: [String: Set<String>] {
        var map: [String: Set<String>] = [:]
        for edge in filteredEdges where edge.kind == .manualLogical {
            for col in edge.fromColumns {
                map[edge.fromTable, default: []].insert(col.lowercased())
            }
        }
        return map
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
                } else if activeTableNames.isEmpty {
                    inlineTableSelectionView
                } else if filteredNodes.isEmpty {
                    ContentUnavailableView(
                        "暂无可展示的数据表",
                        systemImage: "rectangle.3.group",
                        description: Text(onlyRelatedTables ? "当前过滤条件下没有存在关联关系的数据表，可开启「智能推断关系」或取消「仅关联表」。" : "当前未匹配到搜索词，请调整搜索条件或点击上方「选择 / 添加表…」。")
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
            await initializeDiagram()
        }
        .onChange(of: showColumnComments) { _, _ in
            guard !hasManualLayoutEdits else { return }
            withAnimation(.easeInOut(duration: 0.18)) {
                positions = Self.computeInitialLayout(
                    nodes: nodes,
                    edges: edges,
                    showTableComments: showTableComments,
                    showColumnComments: showColumnComments
                )
            }
        }
        .onChange(of: showTableComments) { _, _ in
            guard !hasManualLayoutEdits else { return }
            withAnimation(.easeInOut(duration: 0.18)) {
                positions = Self.computeInitialLayout(
                    nodes: nodes,
                    edges: edges,
                    showTableComments: showTableComments,
                    showColumnComments: showColumnComments
                )
            }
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
            if !activeTableNames.isEmpty {
                Text("已选 \(activeTableNames.count) 张表")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.12), in: Capsule())

                Button {
                    draftSelectedTables = activeTableNames
                    tablePickerSearch = ""
                    showTablePickerPopover.toggle()
                } label: {
                    Label("选择 / 添加表…", systemImage: "plus.rectangle.on.rectangle")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(allTables.isEmpty)
                .popover(isPresented: $showTablePickerPopover, arrowEdge: .bottom) {
                    tablePickerPopover
                }
            }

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
                Task { await loadSelectedTables(Array(activeTableNames), forceReloadAll: true) }
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isLoading || activeTableNames.isEmpty)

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
        ScrollView(.horizontal, showsIndicators: false) {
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
                .frame(width: 200)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.7))

                Toggle("智能推断关系", isOn: $inferLogicalRelations)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .fixedSize()
                    .help("针对未设置物理外键的表，按字段命名规范（如 xxx_id、parent_id、同名主键）与类型兼容性自动推断逻辑关联")

                Toggle("仅关联表", isOn: $onlyRelatedTables)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .fixedSize()
                    .help("仅显示存在物理外键、逻辑推断或手动关联的表")

                Toggle("表注释", isOn: $showTableComments)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .fixedSize()

                Toggle("字段注释", isOn: $showColumnComments)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .fixedSize()

                Button {
                    prepareRelationDraftIfNeeded()
                    showRelationManagerPopover.toggle()
                } label: {
                    Label("管理关联", systemImage: "link.badge.plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(nodes.isEmpty)
                .popover(isPresented: $showRelationManagerPopover, arrowEdge: .bottom) {
                    relationManagerPopover
                }

                if let selectedTableName {
                    HStack(spacing: 6) {
                        Text("已高亮：\(selectedTableName)（关联 \(max(0, highlightedTables.count - 1)) 张表）")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                            .fixedSize()
                        Button("清除选中") {
                            self.selectedTableName = nil
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .fixedSize()
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.10), in: Capsule())
                }

                Spacer(minLength: 12)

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
                        hasManualLayoutEdits = false
                        withAnimation(.easeInOut(duration: 0.22)) {
                            positions = Self.computeInitialLayout(
                                nodes: nodes,
                                edges: edges,
                                showTableComments: showTableComments,
                                showColumnComments: showColumnComments
                            )
                            canvasOffset = .zero
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(minWidth: 1000, alignment: .leading)
        }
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

                        let cardW = node.cardWidth(showColumnComments: showColumnComments)
                        let cardH = node.cardHeight(showTableComments: showTableComments)

                        ERDTableCardView(
                            node: node,
                            inferredFKColumns: inferredColumnsByTable[node.name] ?? [],
                            manualFKColumns: manualColumnsByTable[node.name] ?? [],
                            isSelected: isSelected,
                            isDimmed: !isHighlighted,
                            showTableComments: showTableComments,
                            showColumnComments: showColumnComments,
                            onSelect: {
                                selectedTableName = (selectedTableName == node.name) ? nil : node.name
                            },
                            onOpenDesigner: {
                                openDesigner(for: node.name)
                            }
                        )
                        .position(x: pos.x + cardW / 2, y: pos.y + cardH / 2)
                        .gesture(
                            DragGesture()
                                .onChanged { value in
                                    if draggingNodeName != node.name {
                                        draggingNodeName = node.name
                                        draggingNodeOrigin = positions[node.name] ?? pos
                                    }
                                    if let origin = draggingNodeOrigin {
                                        hasManualLayoutEdits = true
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
            .overlay {
                ERDScrollWheelMonitor(
                    onPan: { dx, dy in
                        canvasOffset = CGSize(
                            width: canvasOffset.width + dx,
                            height: canvasOffset.height + dy
                        )
                    },
                    onZoom: { delta in
                        zoomScale = min(2.0, max(0.35, zoomScale + delta))
                    }
                )
            }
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
        let showAllLabels = edges.count <= 20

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

                let fromAnchorY = fromNode.columnAnchorY(
                    columnName: edge.fromColumns.first,
                    showTableComments: showTableComments
                )
                let toAnchorY = toNode.columnAnchorY(
                    columnName: edge.toColumns.first,
                    showTableComments: showTableComments
                )

                let (startPt, endPt, ctrl1, ctrl2) = Self.edgeControlPoints(
                    fromPos: fromPos,
                    fromSize: CGSize(
                        width: fromNode.cardWidth(showColumnComments: showColumnComments),
                        height: fromNode.cardHeight(showTableComments: showTableComments)
                    ),
                    fromAnchorY: fromAnchorY,
                    toPos: toPos,
                    toSize: CGSize(
                        width: toNode.cardWidth(showColumnComments: showColumnComments),
                        height: toNode.cardHeight(showTableComments: showTableComments)
                    ),
                    toAnchorY: toAnchorY
                )

                var path = Path()
                path.move(to: startPt)
                path.addCurve(to: endPt, control1: ctrl1, control2: ctrl2)

                let baseColor: Color = {
                    switch edge.kind {
                    case .physicalFK:
                        return selectedTableName != nil ? .accentColor : .blue.opacity(0.75)
                    case .inferredLogical:
                        return selectedTableName != nil ? .teal : .teal.opacity(0.72)
                    case .manualLogical:
                        return selectedTableName != nil ? .purple : .purple.opacity(0.80)
                    }
                }()
                let strokeColor: Color = isRelHighlighted ? baseColor : .secondary.opacity(0.16)
                let lineWidth: CGFloat = (selectedTableName != nil && isRelHighlighted) ? 2.1 : 1.35

                let strokeStyle: StrokeStyle = {
                    switch edge.kind {
                    case .physicalFK, .manualLogical:
                        return StrokeStyle(lineWidth: lineWidth)
                    case .inferredLogical:
                        return StrokeStyle(lineWidth: lineWidth, dash: [5, 4])
                    }
                }()

                context.stroke(path, with: .color(strokeColor), style: strokeStyle)

                // Source dot (N side)
                let dotRect = CGRect(x: startPt.x - 3.5, y: startPt.y - 3.5, width: 7, height: 7)
                context.fill(Path(ellipseIn: dotRect), with: .color(strokeColor))

                // Target ring (1 side)
                let targetRect = CGRect(x: endPt.x - 4, y: endPt.y - 4, width: 8, height: 8)
                context.stroke(Path(ellipseIn: targetRect), with: .color(strokeColor), lineWidth: 1.5)

                // Midpoint column label when highlighted or when graph is compact
                let shouldDrawLabel = isRelHighlighted && (selectedTableName != nil || showAllLabels)
                if shouldDrawLabel && !edge.labelText.isEmpty {
                    let mid = Self.cubicBezierPoint(t: 0.5, p0: startPt, p1: ctrl1, p2: ctrl2, p3: endPt)
                    let resolvedText = context.resolve(
                        Text(edge.labelText)
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(strokeColor)
                    )
                    let textSize = resolvedText.measure(in: CGSize(width: 240, height: 20))
                    let pillRect = CGRect(
                        x: mid.x - textSize.width / 2 - 5,
                        y: mid.y - textSize.height / 2 - 2,
                        width: textSize.width + 10,
                        height: textSize.height + 4
                    )
                    let pillPath = Path(roundedRect: pillRect, cornerRadius: 4)
                    context.fill(pillPath, with: .color(Color(nsColor: .windowBackgroundColor).opacity(0.92)))
                    context.stroke(pillPath, with: .color(strokeColor.opacity(0.45)), lineWidth: 0.7)
                    context.draw(resolvedText, at: mid, anchor: .center)
                }
            }
        }
        .allowsHitTesting(false)
    }

    private var footerBar: some View {
        let physicalCount = filteredEdges.filter { $0.kind == .physicalFK }.count
        let inferredCount = filteredEdges.filter { $0.kind == .inferredLogical }.count
        let manualCount = filteredEdges.filter { $0.kind == .manualLogical }.count

        return HStack(spacing: 12) {
            Text("表：\(filteredNodes.count)/\(nodes.count)")
            HStack(spacing: 4) {
                Rectangle().fill(Color.blue.opacity(0.8)).frame(width: 14, height: 1.8)
                Text("外键 \(physicalCount)")
            }
            HStack(spacing: 4) {
                Path { p in
                    p.move(to: CGPoint(x: 0, y: 1))
                    p.addLine(to: CGPoint(x: 16, y: 1))
                }
                .stroke(Color.teal, style: StrokeStyle(lineWidth: 1.8, dash: [4, 3]))
                .frame(width: 16, height: 2)
                Text("智能推断 \(inferredCount)")
            }
            HStack(spacing: 4) {
                Rectangle().fill(Color.purple.opacity(0.85)).frame(width: 14, height: 1.8)
                Text("手动 \(manualCount)")
            }
            Spacer()
            Text("触控板/鼠标滑动平移 · ⌘+滚轮缩放 · 拖拽卡片排版 · 单击高亮关联 · 双击设计表")
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: - 逻辑关联管理 Popover

    private var relationManagerPopover: some View {
        let tableNames = nodes.map(\.name)
        let fromCols = nodes.first(where: { $0.name == draftFromTable })?.columns.map(\.name) ?? []
        let toCols = nodes.first(where: { $0.name == draftToTable })?.columns.map(\.name) ?? []
        let canAdd = !draftFromTable.isEmpty && !draftFromColumn.isEmpty && !draftToTable.isEmpty && !draftToColumn.isEmpty

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("管理逻辑关联", systemImage: "link")
                    .font(.headline)
                Spacer()
                if !hiddenInferredSignatures.isEmpty {
                    Button("恢复 \(hiddenInferredSignatures.count) 条已隐藏推断") {
                        restoreHiddenInferredRelations()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
            }

            // 手动添加关联
            VStack(alignment: .leading, spacing: 8) {
                Text("添加手动逻辑关联（本地持久化，不修改数据库结构）")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 6) {
                    Picker("源表", selection: $draftFromTable) {
                        ForEach(tableNames, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 170)
                    .onChange(of: draftFromTable) { _, newVal in
                        let cols = nodes.first(where: { $0.name == newVal })?.columns.map(\.name) ?? []
                        draftFromColumn = cols.first ?? ""
                    }

                    Picker("源字段", selection: $draftFromColumn) {
                        ForEach(fromCols, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 125)

                    Image(systemName: "arrow.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Picker("目标表", selection: $draftToTable) {
                        ForEach(tableNames, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 170)
                    .onChange(of: draftToTable) { _, newVal in
                        let cols = nodes.first(where: { $0.name == newVal })?.columns ?? []
                        draftToColumn = cols.first(where: \.isPrimaryKey)?.name ?? cols.first?.name ?? ""
                    }

                    Picker("目标字段", selection: $draftToColumn) {
                        ForEach(toCols, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 115)

                    Button("添加") {
                        addManualRelation()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(!canAdd)
                }
            }
            .padding(10)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))

            Divider()

            Text("当前有效关联（\(edges.count) 条）")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if edges.isEmpty {
                Text("当前暂无关联关系。可在上方手动添加，或开启「智能推断关系」。")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 12)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(edges) { edge in
                            HStack(spacing: 8) {
                                Text(edge.kind.displayName)
                                    .font(.system(size: 10, weight: .semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(
                                        (edge.kind == .physicalFK ? Color.blue : (edge.kind == .inferredLogical ? Color.teal : Color.purple)).opacity(0.14),
                                        in: Capsule()
                                    )
                                    .foregroundStyle(
                                        edge.kind == .physicalFK ? .blue : (edge.kind == .inferredLogical ? .teal : .purple)
                                    )

                                Text("\(edge.fromTable).\(edge.fromColumns.joined(separator: ",")) → \(edge.toTable).\(edge.toColumns.joined(separator: ","))")
                                    .font(.system(size: 11, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                Spacer()

                                if edge.kind == .manualLogical {
                                    Button {
                                        removeManualRelation(signatureKey: edge.signatureKey)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.caption)
                                            .foregroundStyle(.red)
                                    }
                                    .buttonStyle(.plain)
                                    .help("删除此手动关联")
                                } else if edge.kind == .inferredLogical {
                                    Button {
                                        hideInferredRelation(signatureKey: edge.signatureKey)
                                    } label: {
                                        Image(systemName: "eye.slash")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("隐藏此误判推断")
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color(nsColor: .controlBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
                .frame(maxHeight: 240)
            }
        }
        .padding(14)
        .frame(width: 740)
    }

    private func prepareRelationDraftIfNeeded() {
        guard !nodes.isEmpty else { return }
        if draftFromTable.isEmpty || !nodes.contains(where: { $0.name == draftFromTable }) {
            draftFromTable = selectedTableName ?? nodes[0].name
        }
        if draftToTable.isEmpty || !nodes.contains(where: { $0.name == draftToTable }) {
            draftToTable = nodes.count > 1 ? (nodes.first(where: { $0.name != draftFromTable })?.name ?? nodes[0].name) : nodes[0].name
        }
        let fromCols = nodes.first(where: { $0.name == draftFromTable })?.columns ?? []
        if draftFromColumn.isEmpty || !fromCols.contains(where: { $0.name == draftFromColumn }) {
            draftFromColumn = fromCols.first(where: { !$0.isPrimaryKey })?.name ?? fromCols.first?.name ?? ""
        }
        let toCols = nodes.first(where: { $0.name == draftToTable })?.columns ?? []
        if draftToColumn.isEmpty || !toCols.contains(where: { $0.name == draftToColumn }) {
            draftToColumn = toCols.first(where: \.isPrimaryKey)?.name ?? toCols.first?.name ?? ""
        }
    }

    private func addManualRelation() {
        let rel = ERDManualRelation(
            fromTable: draftFromTable,
            fromColumn: draftFromColumn,
            toTable: draftToTable,
            toColumn: draftToColumn
        )
        if !manualRelations.contains(where: { $0.signatureKey == rel.signatureKey }) {
            manualRelations.append(rel)
            persistCustomRelations()
        }
    }

    private func removeManualRelation(signatureKey: String) {
        manualRelations.removeAll { $0.signatureKey == signatureKey }
        persistCustomRelations()
    }

    private func hideInferredRelation(signatureKey: String) {
        hiddenInferredSignatures.insert(signatureKey)
        persistCustomRelations()
    }

    private func restoreHiddenInferredRelations() {
        hiddenInferredSignatures.removeAll()
        persistCustomRelations()
    }

    private func persistCustomRelations() {
        var store = ERDCustomRelationsStore.load()
        let key = customRelationScopeKey
        if manualRelations.isEmpty {
            store.manualByScope.removeValue(forKey: key)
        } else {
            store.manualByScope[key] = manualRelations
        }
        if hiddenInferredSignatures.isEmpty {
            store.hiddenInferredByScope.removeValue(forKey: key)
        } else {
            store.hiddenInferredByScope[key] = Array(hiddenInferredSignatures).sorted()
        }
        store.save()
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

    // MARK: - 选表引导页 & 选表 Popover

    private var filteredPickerTables: [TableNode] {
        let kw = tablePickerSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !kw.isEmpty else { return allTables }
        return allTables.filter { tbl in
            tbl.name.lowercased().contains(kw)
                || (tbl.comment?.lowercased().contains(kw) ?? false)
        }
    }

    private var inlineTableSelectionView: some View {
        VStack(spacing: 14) {
            VStack(spacing: 4) {
                Label("选择要生成 ER 关系图的数据表", systemImage: "checklist")
                    .font(.title3.weight(.semibold))
                Text("勾选需要分析关系的业务表（当前库共 \(allTables.count) 张表），后续仍可随时在顶部添加或移除表。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("搜索表名或注释…", text: $tablePickerSearch)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !tablePickerSearch.isEmpty {
                        Button {
                            tablePickerSearch = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.7))

                Button("全选当前列表") {
                    for tbl in filteredPickerTables {
                        draftSelectedTables.insert(tbl.name)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("清空") {
                    draftSelectedTables.removeAll()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(draftSelectedTables.isEmpty)
            }
            .frame(maxWidth: 680)

            if allTables.isEmpty {
                ContentUnavailableView(
                    "当前数据库暂无数据表",
                    systemImage: "tablecells",
                    description: Text("请确认目标数据库/Schema 下存在数据表。")
                )
                .frame(maxWidth: 680, maxHeight: 360)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filteredPickerTables, id: \.name) { tbl in
                            let isChecked = draftSelectedTables.contains(tbl.name)
                            HStack(spacing: 10) {
                                Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(isChecked ? Color.accentColor : .secondary)
                                    .font(.system(size: 14))
                                Text(tbl.name)
                                    .font(.system(size: 12.5, weight: isChecked ? .medium : .regular))
                                    .foregroundStyle(.primary)
                                if let comment = tbl.comment?.trimmingCharacters(in: .whitespacesAndNewlines), !comment.isEmpty {
                                    Text(comment)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                            .background(isChecked ? Color.accentColor.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                            .onTapGesture {
                                if isChecked {
                                    draftSelectedTables.remove(tbl.name)
                                } else {
                                    draftSelectedTables.insert(tbl.name)
                                }
                            }
                        }
                    }
                    .padding(6)
                }
                .frame(maxWidth: 680, maxHeight: 380)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.7))
            }

            HStack(spacing: 12) {
                Text("已勾选 \(draftSelectedTables.count) 张表")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button("生成 ER 关系图") {
                    let chosen = Array(draftSelectedTables)
                    Task { await loadSelectedTables(chosen, forceReloadAll: false) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(draftSelectedTables.isEmpty)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var tablePickerPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("选择 / 添加表", systemImage: "tablecells")
                    .font(.headline)
                Spacer()
                Text("已选 \(draftSelectedTables.count) / \(allTables.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("搜索表名或注释…", text: $tablePickerSearch)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !tablePickerSearch.isEmpty {
                        Button {
                            tablePickerSearch = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.7))

                Button("全选") {
                    for tbl in filteredPickerTables {
                        draftSelectedTables.insert(tbl.name)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("清空") {
                    draftSelectedTables.removeAll()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(draftSelectedTables.isEmpty)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(filteredPickerTables, id: \.name) { tbl in
                        let isChecked = draftSelectedTables.contains(tbl.name)
                        HStack(spacing: 8) {
                            Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                                .foregroundStyle(isChecked ? Color.accentColor : .secondary)
                                .font(.system(size: 13))
                            Text(tbl.name)
                                .font(.system(size: 12, weight: isChecked ? .medium : .regular))
                                .lineLimit(1)
                            if let comment = tbl.comment?.trimmingCharacters(in: .whitespacesAndNewlines), !comment.isEmpty {
                                Text(comment)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                        .background(isChecked ? Color.accentColor.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                        .onTapGesture {
                            if isChecked {
                                draftSelectedTables.remove(tbl.name)
                            } else {
                                draftSelectedTables.insert(tbl.name)
                            }
                        }
                    }
                }
                .padding(4)
            }
            .frame(height: 290)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.6))

            HStack {
                Spacer()
                Button("取消") {
                    showTablePickerPopover = false
                }
                .controlSize(.small)
                Button("应用选择") {
                    let chosen = Array(draftSelectedTables)
                    showTablePickerPopover = false
                    Task { await loadSelectedTables(chosen, forceReloadAll: false) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(draftSelectedTables.isEmpty)
            }
        }
        .padding(14)
        .frame(width: 460)
    }

    // MARK: - 并发加载表与外键元数据

    private func initializeDiagram() async {
        isLoading = true
        loadError = nil
        loadProgress = "正在读取数据表列表…"

        do {
            let tables = try await appState.backend.listTables(
                connectionId: target.connectionID,
                database: target.database,
                schema: target.schema
            )
            let baseTables = tables
                .filter { !$0.tableType.uppercased().contains("VIEW") }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            allTables = baseTables

            if let initialSelected = target.selectedTables, !initialSelected.isEmpty {
                let selectedLower = Set(initialSelected.map { $0.lowercased() })
                let matchedNames = baseTables.filter { selectedLower.contains($0.name.lowercased()) }.map(\.name)
                draftSelectedTables = Set(matchedNames)
                await loadSelectedTables(matchedNames, forceReloadAll: true)
            } else {
                activeTableNames = []
                draftSelectedTables = []
                nodes = []
                physicalEdges = []
                inferredEdges = []
                positions = [:]
                isLoading = false
            }
        } catch {
            loadError = appState.formatError(error)
            isLoading = false
        }
    }

    private func loadSelectedTables(_ tableNames: [String], forceReloadAll: Bool) async {
        let wantedLower = Set(tableNames.map { $0.lowercased() })
        let targetTables = allTables.filter { wantedLower.contains($0.name.lowercased()) }
        if targetTables.isEmpty {
            activeTableNames = []
            nodes = []
            physicalEdges = []
            inferredEdges = []
            positions = [:]
            isLoading = false
            return
        }

        isLoading = true
        loadError = nil

        let existingByName = forceReloadAll
            ? [String: ERDTableNode]()
            : Dictionary(uniqueKeysWithValues: nodes.map { ($0.name.lowercased(), $0) })
        let toFetch = targetTables.filter { existingByName[$0.name.lowercased()] == nil }
        var fetchedNodes: [ERDTableNode] = []

        do {
            if !toFetch.isEmpty {
                let total = toFetch.count
                loadProgress = "正在加载表结构与关联关系 (0/\(total))…"
                fetchedNodes.reserveCapacity(total)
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
                        let tbl = toFetch[nextIdx]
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
                        fetchedNodes.append(node)
                        completed += 1
                        loadProgress = "正在加载表结构与关联关系 (\(completed)/\(total))…"
                        if nextIdx < total {
                            let tbl = toFetch[nextIdx]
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
            }

            var loadedNodes: [ERDTableNode] = targetTables.compactMap { existingByName[$0.name.lowercased()] }
            loadedNodes.append(contentsOf: fetchedNodes)

            let tableNameLookup = Dictionary(
                uniqueKeysWithValues: loadedNodes.map { ($0.name.lowercased(), $0.name) }
            )
            var loadedPhysicalEdges: [ERDRelationEdge] = []
            for node in loadedNodes {
                for fk in node.foreignKeys {
                    guard let targetName = tableNameLookup[fk.referencedTable.lowercased()] else { continue }
                    let edgeID = "\(node.name)::\(fk.name)::\(targetName)"
                    loadedPhysicalEdges.append(ERDRelationEdge(
                        id: edgeID,
                        fromTable: node.name,
                        fromColumns: fk.columns,
                        toTable: targetName,
                        toColumns: fk.referencedColumns,
                        constraintName: fk.name,
                        kind: .physicalFK
                    ))
                }
            }

            let store = ERDCustomRelationsStore.load()
            let scopeKey = customRelationScopeKey
            let storedManual = store.manualByScope[scopeKey] ?? []
            let storedHidden = Set(store.hiddenInferredByScope[scopeKey] ?? [])
            let computedInferred = ERDRelationInference.inferLogicalEdges(
                nodes: loadedNodes,
                existingPhysicalEdges: loadedPhysicalEdges
            )

            // 按总连接度（物理外键 + 逻辑推断 + 手动关联）降序 + 名称排序
            var allEdgesForDegree = loadedPhysicalEdges
            if inferLogicalRelations {
                allEdgesForDegree.append(contentsOf: computedInferred.filter { !storedHidden.contains($0.signatureKey) })
            }
            var degree: [String: Int] = [:]
            for e in allEdgesForDegree {
                degree[e.fromTable, default: 0] += 1
                degree[e.toTable, default: 0] += 1
            }
            for rel in storedManual {
                if let f = tableNameLookup[rel.fromTable.lowercased()],
                   let t = tableNameLookup[rel.toTable.lowercased()]
                {
                    degree[f, default: 0] += 1
                    degree[t, default: 0] += 1
                }
            }
            loadedNodes.sort { a, b in
                let da = degree[a.name, default: 0]
                let dbDeg = degree[b.name, default: 0]
                if da != dbDeg { return da > dbDeg }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }

            let previousPositions = positions
            let hadManual = hasManualLayoutEdits && !previousPositions.isEmpty && !forceReloadAll

            activeTableNames = Set(loadedNodes.map(\.name))
            nodes = loadedNodes
            physicalEdges = loadedPhysicalEdges
            inferredEdges = computedInferred
            manualRelations = storedManual
            hiddenInferredSignatures = storedHidden

            if hadManual {
                // 保留用户已手动排版好的卡片位置，新添加的表依次排在底部右侧
                var nextPositions: [String: CGPoint] = [:]
                var maxY: CGFloat = 40
                for node in loadedNodes {
                    if let oldPos = previousPositions[node.name] {
                        nextPositions[node.name] = oldPos
                        maxY = max(maxY, oldPos.y + node.cardHeight(showTableComments: showTableComments))
                    }
                }
                let newlyAdded = loadedNodes.filter { nextPositions[$0.name] == nil }
                var curX: CGFloat = 40
                let curY: CGFloat = maxY + 56
                for node in newlyAdded {
                    nextPositions[node.name] = CGPoint(x: curX, y: curY)
                    curX += node.cardWidth(showColumnComments: showColumnComments) + 76
                }
                positions = nextPositions
            } else {
                hasManualLayoutEdits = false
                positions = Self.computeInitialLayout(
                    nodes: loadedNodes,
                    edges: allEdgesForDegree,
                    showTableComments: showTableComments,
                    showColumnComments: showColumnComments
                )
            }
            isLoading = false
        } catch {
            loadError = appState.formatError(error)
            isLoading = false
        }
    }

    // MARK: - 布局与连线几何

    private static func computeInitialLayout(
        nodes: [ERDTableNode],
        edges: [ERDRelationEdge],
        showTableComments: Bool,
        showColumnComments: Bool
    ) -> [String: CGPoint] {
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
                currentX += node.cardWidth(showColumnComments: showColumnComments) + hGap
                maxRowH = max(maxRowH, node.cardHeight(showTableComments: showTableComments))
            }
            currentY += maxRowH + vGap
            idx = rowEnd
        }
        return result
    }

    private static func edgeControlPoints(
        fromPos: CGPoint,
        fromSize: CGSize,
        fromAnchorY: CGFloat? = nil,
        toPos: CGPoint,
        toSize: CGSize,
        toAnchorY: CGFloat? = nil
    ) -> (CGPoint, CGPoint, CGPoint, CGPoint) {
        let fromY = fromPos.y + (fromAnchorY ?? fromSize.height / 2)
        let toY = toPos.y + (toAnchorY ?? toSize.height / 2)
        let fromCenterX = fromPos.x + fromSize.width / 2
        let toCenterX = toPos.x + toSize.width / 2

        if fromPos == toPos {
            // Self-referencing loop
            let startY = fromPos.y + (fromAnchorY ?? 44)
            let endY = fromPos.y + (toAnchorY ?? min(fromSize.height - 16, 84))
            let adjustedEndY = abs(endY - startY) < 16 ? min(fromPos.y + fromSize.height - 12, startY + 28) : endY
            let start = CGPoint(x: fromPos.x + fromSize.width, y: startY)
            let end = CGPoint(x: fromPos.x + fromSize.width, y: adjustedEndY)
            return (
                start,
                end,
                CGPoint(x: start.x + 56, y: start.y - 16),
                CGPoint(x: end.x + 56, y: end.y + 16)
            )
        }

        let startPt: CGPoint
        let endPt: CGPoint
        if toCenterX >= fromCenterX {
            startPt = CGPoint(x: fromPos.x + fromSize.width, y: fromY)
            endPt = CGPoint(x: toPos.x, y: toY)
        } else {
            startPt = CGPoint(x: fromPos.x, y: fromY)
            endPt = CGPoint(x: toPos.x + toSize.width, y: toY)
        }
        let dx = max(48, abs(endPt.x - startPt.x) * 0.45)
        let dir: CGFloat = toCenterX >= fromCenterX ? 1 : -1
        let c1 = CGPoint(x: startPt.x + dir * dx, y: startPt.y)
        let c2 = CGPoint(x: endPt.x - dir * dx, y: endPt.y)
        return (startPt, endPt, c1, c2)
    }

    private static func cubicBezierPoint(
        t: CGFloat,
        p0: CGPoint,
        p1: CGPoint,
        p2: CGPoint,
        p3: CGPoint
    ) -> CGPoint {
        let u = 1 - t
        let tt = t * t
        let uu = u * u
        let uuu = uu * u
        let ttt = tt * t
        let x = uuu * p0.x + 3 * uu * t * p1.x + 3 * u * tt * p2.x + ttt * p3.x
        let y = uuu * p0.y + 3 * uu * t * p1.y + 3 * u * tt * p2.y + ttt * p3.y
        return CGPoint(x: x, y: y)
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
            maxX = max(maxX, p.x + node.cardWidth(showColumnComments: showColumnComments))
            maxY = max(maxY, p.y + node.cardHeight(showTableComments: showTableComments))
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
                let w = node.cardWidth(showColumnComments: showColumnComments)
                let h = node.cardHeight(showTableComments: showTableComments)
                ERDTableCardView(
                    node: node,
                    inferredFKColumns: inferredColumnsByTable[node.name] ?? [],
                    manualFKColumns: manualColumnsByTable[node.name] ?? [],
                    isSelected: false,
                    isDimmed: false,
                    showTableComments: showTableComments,
                    showColumnComments: showColumnComments,
                    onSelect: {},
                    onOpenDesigner: {}
                )
                .position(x: p.x + w / 2, y: p.y + h / 2)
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
            let label = edge.labelText
            let connector = edge.kind == .physicalFK ? "}o--||" : "}o..||"
            lines.append("    \(fromT) \(connector) \(toT) : \"\(label)\"")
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
                fromSize: CGSize(
                    width: fromNode.cardWidth(showColumnComments: showColumnComments),
                    height: fromNode.cardHeight(showTableComments: showTableComments)
                ),
                fromAnchorY: fromNode.columnAnchorY(columnName: edge.fromColumns.first, showTableComments: showTableComments),
                toPos: toPos,
                toSize: CGSize(
                    width: toNode.cardWidth(showColumnComments: showColumnComments),
                    height: toNode.cardHeight(showTableComments: showTableComments)
                ),
                toAnchorY: toNode.columnAnchorY(columnName: edge.toColumns.first, showTableComments: showTableComments)
            )
            let strokeHex: String
            let dashAttr: String
            switch edge.kind {
            case .physicalFK:
                strokeHex = "#2563eb"
                dashAttr = ""
            case .inferredLogical:
                strokeHex = "#0d9488"
                dashAttr = " stroke-dasharray=\"5,4\""
            case .manualLogical:
                strokeHex = "#9333ea"
                dashAttr = ""
            }
            svg.append(String(
                format: "<path d=\"M %.1f %.1f C %.1f %.1f, %.1f %.1f, %.1f %.1f\" fill=\"none\" stroke=\"%@\" stroke-width=\"1.4\"%@/>",
                s.x, s.y, c1.x, c1.y, c2.x, c2.y, e.x, e.y, strokeHex, dashAttr
            ))
            svg.append(String(format: "<circle cx=\"%.1f\" cy=\"%.1f\" r=\"3.5\" fill=\"%@\"/>", s.x, s.y, strokeHex))
            svg.append(String(format: "<circle cx=\"%.1f\" cy=\"%.1f\" r=\"4\" fill=\"#ffffff\" stroke=\"%@\" stroke-width=\"1.5\"/>", e.x, e.y, strokeHex))
        }

        // Table cards
        for node in activeNodes {
            let rawPos = positions[node.name] ?? CGPoint(x: 40, y: 40)
            let x = rawPos.x - bounds.minX
            let y = rawPos.y - bounds.minY
            let w = node.cardWidth(showColumnComments: showColumnComments)
            let h = node.cardHeight(showTableComments: showTableComments)
            let fkSet = node.fkColumnNames
            let tblComment = showTableComments ? node.trimmedComment : nil
            let headerTotalH: CGFloat = tblComment != nil ? 52 : 32

            svg.append(String(format: "<g transform=\"translate(%.1f, %.1f)\">", x, y))
            svg.append(String(format: "<rect width=\"%.1f\" height=\"%.1f\" rx=\"8\" fill=\"#ffffff\" stroke=\"#d1d5db\" stroke-width=\"1\"/>", w, h))
            svg.append(String(format: "<rect width=\"%.1f\" height=\"%.1f\" rx=\"8\" fill=\"#eef2ff\"/>", w, headerTotalH))
            svg.append(String(format: "<rect y=\"%.1f\" width=\"%.1f\" height=\"8\" fill=\"#eef2ff\"/>", headerTotalH - 8, w))
            svg.append("<text x=\"12\" y=\"21\" font-size=\"12.5\" font-weight=\"600\" fill=\"#1f2937\">\(escapeXML(node.name))</text>")
            if let tblComment {
                svg.append("<text x=\"12\" y=\"41\" font-size=\"10\" fill=\"#6b7280\">\(escapeXML(String(tblComment.prefix(38))))</text>")
            }

            var rowY: CGFloat = headerTotalH + 18
            for col in node.columns.prefix(18) {
                let badge = col.isPrimaryKey ? "PK " : (fkSet.contains(col.name.lowercased()) ? "FK " : "")
                let badgeColor = col.isPrimaryKey ? "#d97706" : "#2563eb"
                if !badge.isEmpty {
                    svg.append(String(format: "<text x=\"10\" y=\"%.1f\" font-size=\"9.5\" font-weight=\"700\" fill=\"%@\">%@</text>", rowY, badgeColor, badge))
                }
                svg.append(String(format: "<text x=\"32\" y=\"%.1f\" font-size=\"11\" fill=\"#111827\">%@</text>", rowY, escapeXML(col.name)))
                let colComment = showColumnComments ? (col.comment?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") : ""
                let rightText = colComment.isEmpty ? col.dataType : "\(col.dataType) · \(String(colComment.prefix(16)))"
                svg.append(String(format: "<text x=\"%.1f\" y=\"%.1f\" font-size=\"10\" text-anchor=\"end\" fill=\"#6b7280\">%@</text>", w - 10, rowY, escapeXML(rightText)))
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

/// 监听画布区域内的触控板/Magic Mouse 滑动与 ⌘+滚轮缩放（不拦截点击与拖拽事件）
private struct ERDScrollWheelMonitor: NSViewRepresentable {
    let onPan: (CGFloat, CGFloat) -> Void
    let onZoom: (CGFloat) -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.onPan = onPan
        view.onZoom = onZoom
        return view
    }

    func updateNSView(_ nsView: MonitorView, context: Context) {
        nsView.onPan = onPan
        nsView.onZoom = onZoom
    }

    static func dismantleNSView(_ nsView: MonitorView, coordinator: ()) {
        nsView.stopMonitoring()
    }

    final class MonitorView: NSView {
        var onPan: ((CGFloat, CGFloat) -> Void)?
        var onZoom: ((CGFloat) -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                startMonitoring()
            } else {
                stopMonitoring()
            }
        }

        private func startMonitoring() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let win = self.window, event.window === win else {
                    return event
                }
                let localPoint = self.convert(event.locationInWindow, from: nil)
                guard self.bounds.contains(localPoint) else {
                    return event
                }
                let multiplier: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 12.0
                if event.modifierFlags.contains(.command) {
                    let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.004 : 0.04)
                    if delta != 0 {
                        self.onZoom?(delta)
                        return nil
                    }
                } else {
                    let dx = event.scrollingDeltaX * multiplier
                    let dy = event.scrollingDeltaY * multiplier
                    if dx != 0 || dy != 0 {
                        self.onPan?(dx, dy)
                        return nil
                    }
                }
                return event
            }
        }

        func stopMonitoring() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        deinit {
            MainActor.assumeIsolated {
                stopMonitoring()
            }
        }
    }
}

private struct ERDTableCardView: View {
    let node: ERDTableNode
    let inferredFKColumns: Set<String>
    let manualFKColumns: Set<String>
    let isSelected: Bool
    let isDimmed: Bool
    let showTableComments: Bool
    let showColumnComments: Bool
    let onSelect: () -> Void
    let onOpenDesigner: () -> Void

    var body: some View {
        let fkSet = node.fkColumnNames
        let cardW = node.cardWidth(showColumnComments: showColumnComments)
        let cardH = node.cardHeight(showTableComments: showTableComments)
        let tableComment = showTableComments ? node.trimmedComment : nil

        VStack(alignment: .leading, spacing: 0) {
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

                if let tableComment {
                    Text(tableComment)
                        .font(.system(size: 10))
                        .foregroundStyle(isSelected ? Color.white.opacity(0.85) : .secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 5)
                        .frame(height: 20, alignment: .topLeading)
                        .help(tableComment)
                }
            }
            .background(isSelected ? Color.accentColor : Color.accentColor.opacity(0.11))

            Divider()

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(node.columns.prefix(18).enumerated()), id: \.offset) { _, col in
                    let colLower = col.name.lowercased()
                    let isFK = fkSet.contains(colLower)
                    let isManualFK = manualFKColumns.contains(colLower)
                    let isInferredFK = inferredFKColumns.contains(colLower)
                    let colComment = showColumnComments ? (col.comment?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") : ""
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
                            } else if isManualFK {
                                Text("REL")
                                    .font(.system(size: 8, weight: .bold))
                                    .foregroundStyle(.purple)
                            } else if isInferredFK {
                                Text("LFK")
                                    .font(.system(size: 8, weight: .bold))
                                    .foregroundStyle(.teal)
                            } else {
                                Text("")
                            }
                        }
                        .frame(width: 22, alignment: .leading)

                        Text(col.name)
                            .font(.system(size: 11, weight: col.isPrimaryKey ? .semibold : .regular))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        Text(col.dataType)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        if !colComment.isEmpty {
                            Text(colComment)
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: 96, alignment: .trailing)
                                .help(colComment)
                        }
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
        .frame(width: cardW, height: cardH, alignment: .top)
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
