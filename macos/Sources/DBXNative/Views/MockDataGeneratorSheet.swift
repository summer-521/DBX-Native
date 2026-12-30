import Foundation
import SwiftUI

struct MockDataTarget: Identifiable, Hashable, Sendable {
    var id: String { "\(connectionID)::\(database)::\(schema ?? "")::\(tableName)" }
    let connectionID: String
    let database: String
    let schema: String?
    let tableName: String
}

enum MockRuleKind: String, CaseIterable, Identifiable, Sendable {
    case skipAutoIncrement = "跳过 (自增/默认)"
    case uuid = "UUID"
    case uuidCompact = "32位无横杠 UUID"
    case sequenceInt = "递增整数"
    case intRange = "随机整数"
    case decimalRange = "随机小数"
    case boolean = "布尔值"
    case chineseName = "中文姓名"
    case username = "用户名"
    case email = "电子邮箱"
    case chinesePhone = "中国手机号"
    case chineseCity = "城市地址"
    case ipv4 = "IPv4 地址"
    case url = "URL 链接"
    case dateRange = "随机日期"
    case timestampRange = "随机时间戳"
    case enumChoice = "候选枚举/列表"
    case foreignKeySample = "外键表真实采样"
    case jsonObject = "JSON 对象"
    case randomText = "随机文本"
    case fixedValue = "固定常量"

    var id: String { rawValue }
}

struct MockColumnConfig: Identifiable, Sendable {
    var id: String { column.name }
    let column: ColumnMetadata
    var included: Bool
    var rule: MockRuleKind
    var intMin: Int
    var intMax: Int
    var decimalScale: Int
    var customChoices: String
    var fixedText: String
    var maxLength: Int
    var fkReferencedTable: String?
    var fkReferencedColumn: String?
}

/// 基于表结构、字段类型与外键约束的 Mock 测试数据生成器
struct MockDataGeneratorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState
    let target: MockDataTarget

    @State private var configs: [MockColumnConfig] = []
    @State private var fkSamplePools: [String: [String]] = [:]
    @State private var rowCountText: String = "100"
    @State private var batchSize: Int = 500
    @State private var nullRatePercent: Int = 0
    @State private var showingPreview: Bool = false
    @State private var previewRows: [[String?]] = []

    @State private var isLoading: Bool = true
    @State private var isRunning: Bool = false
    @State private var insertedRows: Int = 0
    @State private var statusMessage: String = ""
    @State private var errorMessage: String? = nil
    @State private var generateTask: Task<Void, Never>? = nil

    private var targetEngine: DatabaseEngine { appState.engine(for: target.connectionID) }
    private var isPG: Bool { appState.isPostgreSQL(connectionID: target.connectionID) }
    private var isReadOnly: Bool { appState.isReadOnlyConnection(target.connectionID) }

    private var parsedRowCount: Int {
        max(1, min(50_000, Int(rowCountText.trimmingCharacters(in: .whitespaces)) ?? 0))
    }

    private var activeConfigs: [MockColumnConfig] {
        configs.filter { $0.included && $0.rule != .skipAutoIncrement }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            optionsBar
            Divider()

            if isLoading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在读取表结构、外键与采样值…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if showingPreview {
                previewTableView
            } else {
                columnRulesTableView
            }

            if isRunning || !statusMessage.isEmpty || errorMessage != nil {
                Divider()
                progressBanner
            }

            Divider()
            footerActionBar
        }
        .frame(minWidth: 880, idealWidth: 960, minHeight: 580, idealHeight: 650)
        .task(id: target.id) {
            await loadTableMetadata()
        }
        .onDisappear {
            generateTask?.cancel()
        }
    }

    // MARK: - 顶部标题栏

    private var headerBar: some View {
        HStack(spacing: 10) {
            Label("Mock 测试数据生成器", systemImage: "wand.and.stars")
                .font(.title3.weight(.semibold))
            Text("\(target.database)\(target.schema.map { ".\($0)" } ?? "").\(target.tableName)")
                .font(.callout.monospaced())
                .foregroundStyle(.secondary)
            Spacer()
            if isReadOnly {
                Label("只读连接", systemImage: "lock.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.12), in: Capsule())
            }
            Picker("", selection: $showingPreview) {
                Text("字段规则 (\(configs.count))").tag(false)
                Text("预览前 5 行").tag(true)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 210)
            .onChange(of: showingPreview) { _, isPreview in
                if isPreview {
                    regeneratePreview()
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    // MARK: - 生成参数栏

    private var optionsBar: some View {
        HStack(spacing: 14) {
            HStack(spacing: 6) {
                Text("生成条数:")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField("100", text: $rowCountText)
                    .textFieldStyle(.roundedBorder)
                    .font(.callout.monospacedDigit())
                    .frame(width: 82)
                    .disabled(isRunning)
                ForEach([20, 100, 500, 2000], id: \.self) { preset in
                    Button("\(preset)") {
                        rowCountText = "\(preset)"
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isRunning)
                }
            }

            Divider().frame(height: 16)

            HStack(spacing: 6) {
                Text("每批写入:")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Picker("", selection: $batchSize) {
                    Text("100 行").tag(100)
                    Text("500 行").tag(500)
                    Text("1000 行").tag(1000)
                }
                .labelsHidden()
                .frame(width: 90)
                .disabled(isRunning)
            }

            Divider().frame(height: 16)

            HStack(spacing: 6) {
                Text("可空列 NULL 概率:")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Picker("", selection: $nullRatePercent) {
                    Text("0%").tag(0)
                    Text("10%").tag(10)
                    Text("20%").tag(20)
                }
                .labelsHidden()
                .frame(width: 72)
                .disabled(isRunning)
            }

            Spacer()

            if showingPreview {
                Button {
                    regeneratePreview()
                } label: {
                    Label("重新抽样", systemImage: "shuffle")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar.opacity(0.65))
    }

    // MARK: - 字段规则列表

    private var columnRulesTableView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    ForEach($configs) { $cfg in
                        HStack(spacing: 10) {
                            Toggle("", isOn: $cfg.included)
                                .labelsHidden()
                                .toggleStyle(.checkbox)
                                .frame(width: 24)
                                .disabled(isRunning)

                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 4) {
                                    if cfg.column.isPrimaryKey {
                                        Text("PK")
                                            .font(.system(size: 8.5, weight: .bold))
                                            .foregroundStyle(.orange)
                                    }
                                    Text(cfg.column.name)
                                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                                        .lineLimit(1)
                                }
                                if let comment = cfg.column.comment?.trimmingCharacters(in: .whitespacesAndNewlines), !comment.isEmpty {
                                    Text(comment)
                                        .font(.system(size: 10))
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                }
                            }
                            .frame(width: 190, alignment: .leading)

                            Text(cfg.column.dataType)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .frame(width: 120, alignment: .leading)

                            Picker("", selection: $cfg.rule) {
                                ForEach(MockRuleKind.allCases) { kind in
                                    Text(kind.rawValue).tag(kind)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 165)
                            .disabled(!cfg.included || isRunning)

                            ruleParamsEditor(for: $cfg)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .disabled(!cfg.included || isRunning)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .opacity(cfg.included ? 1.0 : 0.45)
                        Divider()
                    }
                } header: {
                    HStack(spacing: 10) {
                        Text("启用").frame(width: 24, alignment: .leading)
                        Text("字段名").frame(width: 190, alignment: .leading)
                        Text("数据类型").frame(width: 120, alignment: .leading)
                        Text("生成规则").frame(width: 165, alignment: .leading)
                        Text("规则参数").frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .overlay(alignment: .bottom) { Divider() }
                }
            }
        }
    }

    @ViewBuilder
    private func ruleParamsEditor(for cfg: Binding<MockColumnConfig>) -> some View {
        switch cfg.wrappedValue.rule {
        case .intRange, .decimalRange:
            HStack(spacing: 6) {
                Text("范围").font(.caption).foregroundStyle(.secondary)
                TextField("最小", value: cfg.intMin, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption.monospacedDigit())
                    .frame(width: 72)
                Text("~").font(.caption).foregroundStyle(.secondary)
                TextField("最大", value: cfg.intMax, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption.monospacedDigit())
                    .frame(width: 72)
            }
        case .sequenceInt:
            HStack(spacing: 6) {
                Text("起始值").font(.caption).foregroundStyle(.secondary)
                TextField("1", value: cfg.intMin, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption.monospacedDigit())
                    .frame(width: 80)
            }
        case .enumChoice:
            TextField("逗号分隔候选值，如：1,2,3", text: cfg.customChoices)
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospaced())
        case .fixedValue:
            TextField("固定字符串值", text: cfg.fixedText)
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospaced())
        case .foreignKeySample:
            let refTable = cfg.wrappedValue.fkReferencedTable ?? "未关联"
            let refCol = cfg.wrappedValue.fkReferencedColumn ?? "id"
            let sampleCount = fkSamplePools["\(refTable).\(refCol)"]?.count ?? 0
            Text("采样自 \(refTable).\(refCol)（可用样本 \(sampleCount) 条）")
                .font(.caption)
                .foregroundStyle(sampleCount > 0 ? Color.teal : Color.orange)
        case .skipAutoIncrement:
            Text("不写入此列（由数据库自增或默认值填充）")
                .font(.caption)
                .foregroundStyle(.tertiary)
        default:
            if cfg.wrappedValue.maxLength > 0 {
                Text("自动按类型与长度（≤\(cfg.wrappedValue.maxLength)）生成")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                Text("自动按字段类型生成")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    // MARK: - 预览前 5 行

    private var previewTableView: some View {
        let cols = activeConfigs
        return ScrollView([.horizontal, .vertical]) {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    ForEach(previewRows.indices, id: \.self) { rIdx in
                        HStack(spacing: 0) {
                            Text("#\(rIdx + 1)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 44, alignment: .leading)
                                .padding(.horizontal, 8)
                            ForEach(cols.indices, id: \.self) { cIdx in
                                let val = cIdx < previewRows[rIdx].count ? previewRows[rIdx][cIdx] : nil
                                Text(val ?? "NULL")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(val == nil ? Color.secondary.opacity(0.6) : Color.primary)
                                    .lineLimit(1)
                                    .frame(width: 165, alignment: .leading)
                                    .padding(.horizontal, 8)
                            }
                        }
                        .padding(.vertical, 6)
                        Divider()
                    }
                } header: {
                    HStack(spacing: 0) {
                        Text("#").frame(width: 44, alignment: .leading).padding(.horizontal, 8)
                        ForEach(cols) { cfg in
                            Text(cfg.column.name)
                                .lineLimit(1)
                                .frame(width: 165, alignment: .leading)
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

    // MARK: - 底部进度条与操作栏

    private var progressBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            if isRunning {
                ProgressView().controlSize(.small).padding(.top, 1)
            } else if errorMessage != nil {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.red).padding(.top, 1)
            } else {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).padding(.top, 1)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(isRunning ? "正在生成并写入…" : (errorMessage != nil ? "生成失败" : "生成完成"))
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(isRunning ? Color.primary : (errorMessage != nil ? Color.red : Color.green))
                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                } else if !statusMessage.isEmpty {
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(isRunning ? Color.secondary : Color.green)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(
            errorMessage != nil
                ? Color.red.opacity(0.08)
                : (isRunning ? Color.accentColor.opacity(0.07) : Color.green.opacity(0.09))
        )
    }

    private var footerActionBar: some View {
        HStack {
            if isRunning {
                Button(role: .destructive) {
                    generateTask?.cancel()
                    generateTask = nil
                } label: {
                    Label("中止写入", systemImage: "stop.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            } else {
                Text("将向 \(target.tableName) 写入 \(parsedRowCount) 行（启用 \(activeConfigs.count)/\(configs.count) 列）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("关闭") {
                generateTask?.cancel()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)

            Button {
                startGeneration()
            } label: {
                Label("开始生成并写入", systemImage: "play.fill")
            }
            .buttonStyle(.borderedProminent)
            .disabled(isLoading || isRunning || isReadOnly || activeConfigs.isEmpty || parsedRowCount <= 0)
        }
        .padding(14)
    }

    // MARK: - 加载元数据与外键采样

    private func loadTableMetadata() async {
        isLoading = true
        errorMessage = nil
        do {
            async let colsTask = appState.backend.getColumns(
                connectionId: target.connectionID,
                database: target.database,
                schema: target.schema,
                table: target.tableName
            )
            async let fksTask = appState.backend.listTableForeignKeys(
                connectionId: target.connectionID,
                database: target.database,
                schema: target.schema,
                table: target.tableName
            )
            let cols = try await colsTask
            let fks = (try? await fksTask) ?? []

            // 映射物理外键
            var fkMap: [String: (table: String, col: String)] = [:]
            for fk in fks {
                for (i, localCol) in fk.columns.enumerated() {
                    let refCol = i < fk.referencedColumns.count ? fk.referencedColumns[i] : (fk.referencedColumns.first ?? "id")
                    fkMap[localCol.lowercased()] = (fk.referencedTable, refCol)
                }
            }

            // 对涉及的外键目标表拉取最多 500 条真实主键样本
            var pools: [String: [String]] = [:]
            let uniqueTargets = Set(fkMap.values.map { "\($0.table)::\($0.col)" })
            for pair in uniqueTargets {
                let parts = pair.components(separatedBy: "::")
                guard parts.count == 2 else { continue }
                let refTbl = parts[0]
                let refCol = parts[1]
                let qualified = SQLBuilder.qualifiedTableTarget(
                    engine: targetEngine,
                    database: target.database,
                    schema: target.schema,
                    tableName: refTbl
                )
                let colIdent = SQLBuilder.quoteIdent(refCol, engine: targetEngine)
                let sampleSQL = "SELECT DISTINCT \(colIdent) FROM \(qualified) WHERE \(colIdent) IS NOT NULL LIMIT 500"
                if let res = try? await appState.backend.executeSQL(
                    connectionId: target.connectionID,
                    sql: sampleSQL,
                    database: target.database,
                    schema: target.schema,
                    queryId: nil,
                    maxRows: 500
                ) {
                    let values = res.rows.compactMap { $0.first ?? nil }
                    if !values.isEmpty {
                        pools["\(refTbl).\(refCol)"] = values
                    }
                }
            }

            fkSamplePools = pools
            configs = cols.map { Self.inferDefaultConfig(for: $0, fk: fkMap[$0.name.lowercased()]) }
            regeneratePreview()
        } catch {
            errorMessage = "读取表结构失败：\(appState.formatError(error))"
        }
        isLoading = false
    }

    private func regeneratePreview() {
        let cols = activeConfigs
        let pools = fkSamplePools
        let nullRate = nullRatePercent
        let dstEngine = targetEngine
        let dateFmt = DateFormatter()
        dateFmt.locale = Locale(identifier: "en_US_POSIX")
        dateFmt.dateFormat = "yyyy-MM-dd"
        let tsFmt = DateFormatter()
        tsFmt.locale = Locale(identifier: "en_US_POSIX")
        tsFmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        previewRows = (0..<5).map { idx in
            Self.generateRow(
                index: idx,
                configs: cols,
                fkPools: pools,
                nullRatePercent: nullRate,
                engine: dstEngine,
                dateFmt: dateFmt,
                tsFmt: tsFmt
            )
        }
    }

    // MARK: - 分批写入数据库

    private func startGeneration() {
        guard !isReadOnly else {
            errorMessage = "当前连接处于只读保护模式，已阻止写入。"
            return
        }
        let total = parsedRowCount
        let batch = batchSize
        let cols = activeConfigs
        let pools = fkSamplePools
        let nullRate = nullRatePercent
        let dstEngine = targetEngine
        let backend = appState.backend
        let connID = target.connectionID
        let db = target.database
        let sch = target.schema
        let tbl = target.tableName
        let qualified = SQLBuilder.qualifiedTableTarget(engine: dstEngine, database: db, schema: sch, tableName: tbl)
        let colListSQL = cols.map { SQLBuilder.quoteIdent($0.column.name, engine: dstEngine) }.joined(separator: ", ")

        isRunning = true
        insertedRows = 0
        errorMessage = nil
        statusMessage = "正在生成并写入数据 (0/\(total))…"
        let bgTaskID = appState.registerTrackedTask(title: "Mock 生成 \(tbl) (\(total) 行)", kind: "Mock生成", detail: "准备写入…")

        let task = Task {
            let started = Date()
            do {
                var offset = 0
                while offset < total {
                    try Task.checkCancellation()
                    let count = min(batch, total - offset)
                    let startIdx = offset

                    let insertSQL = await Task.detached(priority: .userInitiated) {
                        var tuples: [String] = []
                        tuples.reserveCapacity(count)
                        let dateFmt = DateFormatter()
                        dateFmt.locale = Locale(identifier: "en_US_POSIX")
                        dateFmt.dateFormat = "yyyy-MM-dd"
                        let tsFmt = DateFormatter()
                        tsFmt.locale = Locale(identifier: "en_US_POSIX")
                        tsFmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
                        for i in 0..<count {
                            let row = Self.generateRow(
                                index: startIdx + i,
                                configs: cols,
                                fkPools: pools,
                                nullRatePercent: nullRate,
                                engine: dstEngine,
                                dateFmt: dateFmt,
                                tsFmt: tsFmt
                            )
                            let literals = row.map { SQLBuilder.sqlLiteral($0, engine: dstEngine) }.joined(separator: ", ")
                            tuples.append("(\(literals))")
                        }
                        if dstEngine == .postgresql {
                            return "INSERT INTO \(qualified) (\(colListSQL)) VALUES \(tuples.joined(separator: ", ")) ON CONFLICT DO NOTHING"
                        } else if dstEngine == .sqlite {
                            return "INSERT OR IGNORE INTO \(qualified) (\(colListSQL)) VALUES \(tuples.joined(separator: ", "))"
                        } else {
                            return "INSERT IGNORE INTO \(qualified) (\(colListSQL)) VALUES \(tuples.joined(separator: ", "))"
                        }
                    }.value

                    _ = try await backend.executeSQL(
                        connectionId: connID,
                        sql: insertSQL,
                        database: db,
                        schema: sch,
                        queryId: nil,
                        maxRows: nil
                    )
                    offset += count
                    insertedRows = offset
                    let msg = "已写入 \(offset) / \(total) 行…"
                    statusMessage = msg
                    appState.updateBackgroundTask(bgTaskID, progress: Double(offset) / Double(max(1, total)), detail: msg)
                }

                let elapsed = String(format: "%.2f", Date().timeIntervalSince(started))
                isRunning = false
                let doneMsg = "成功生成并写入 \(insertedRows) 行测试数据到 \(tbl)（耗时 \(elapsed)s）。"
                statusMessage = doneMsg
                appState.statusMessage = "Mock 数据生成完成：\(tbl) 新增 \(insertedRows) 行"
                appState.finishBackgroundTask(bgTaskID, status: .completed, detail: doneMsg)
                await appState.loadDatabaseObjects(connectionID: connID, database: db, schema: sch, forceRefresh: true)
            } catch is CancellationError {
                isRunning = false
                statusMessage = "已中止写入（已提交 \(insertedRows) 行）。"
                appState.finishBackgroundTask(bgTaskID, status: .cancelled, detail: "已中止（已提交 \(insertedRows) 行）")
            } catch {
                isRunning = false
                let err = appState.formatError(error)
                errorMessage = "写入失败（已提交 \(insertedRows) 行）：\(err)"
                appState.finishBackgroundTask(bgTaskID, status: .failed, detail: err)
            }
        }
        generateTask = task
        appState.attachHandle(task, toBackgroundTask: bgTaskID)
    }

    // MARK: - 字段规则智能推断与值生成器

    private static func inferDefaultConfig(
        for col: ColumnMetadata,
        fk: (table: String, col: String)?
    ) -> MockColumnConfig {
        let nameLow = col.name.lowercased()
        let typeLow = col.dataType.lowercased()
        let extraLow = (col.extra ?? "").lowercased()
        let defLow = (col.columnDefault ?? "").lowercased()

        // 仅对字符类型提取长度上限，避免把 timestamp(3) / datetime(6) / decimal(20,2) 的精度误当作字符串截断长度
        let isStringType = typeLow.contains("char") || typeLow.contains("text")
        let maxLen: Int = {
            guard isStringType else { return 0 }
            if let r = typeLow.range(of: #"\(\s*(\d+)"#, options: .regularExpression),
               let digits = Int(typeLow[r].filter(\.isNumber)), digits > 0
            {
                return digits
            }
            return 0
        }()

        // 1. 自增主键 / 生成列默认跳过
        if extraLow.contains("auto_increment")
            || extraLow.contains("generated")
            || defLow.contains("nextval(")
            || typeLow.contains("serial")
        {
            return MockColumnConfig(
                column: col, included: false, rule: .skipAutoIncrement,
                intMin: 1, intMax: 10000, decimalScale: 2, customChoices: "", fixedText: "",
                maxLength: maxLen, fkReferencedTable: nil, fkReferencedColumn: nil
            )
        }

        // 2. 物理外键优先采样
        if let fk {
            return MockColumnConfig(
                column: col, included: true, rule: .foreignKeySample,
                intMin: 1, intMax: 1000, decimalScale: 2, customChoices: "", fixedText: "",
                maxLength: maxLen, fkReferencedTable: fk.table, fkReferencedColumn: fk.col
            )
        }

        // 3. ENUM 类型
        if typeLow.hasPrefix("enum(") {
            let options = (SmartValueInspector.dropdownOptions(forColumnType: col.dataType, isPostgreSQL: false) ?? [])
                .joined(separator: ",")
            return MockColumnConfig(
                column: col, included: true, rule: .enumChoice,
                intMin: 0, intMax: 1, decimalScale: 2, customChoices: options, fixedText: "",
                maxLength: maxLen, fkReferencedTable: nil, fkReferencedColumn: nil
            )
        }

        // 4. 布尔 / 时间 / 数值 / 字符串语义推断
        var rule: MockRuleKind = .randomText
        var minVal = 1
        var maxVal = 1000
        var choices = ""

        if typeLow == "bool" || typeLow == "boolean" || typeLow == "bit(1)" {
            rule = .boolean
        } else if typeLow.contains("datetime") || typeLow.contains("timestamp") {
            rule = .timestampRange
        } else if typeLow == "date" {
            rule = .dateRange
        } else if typeLow.contains("json") {
            rule = .jsonObject
        } else if typeLow.contains("decimal") || typeLow.contains("numeric") || typeLow.contains("double") || typeLow.contains("float") || typeLow == "real" {
            rule = .decimalRange
            minVal = 1
            maxVal = 9999
        } else if typeLow.contains("tinyint") {
            rule = .intRange
            minVal = 0
            maxVal = (nameLow.contains("flag") || nameLow.contains("is_") || nameLow.contains("del")) ? 1 : 3
        } else if typeLow.contains("int") || typeLow.contains("smallint") || typeLow.contains("bigint") {
            if col.isPrimaryKey {
                rule = .sequenceInt
                minVal = 10001
            } else if nameLow.contains("status") || nameLow.contains("type") || nameLow.contains("level") || nameLow.contains("sex") {
                rule = .intRange
                minVal = 1
                maxVal = 3
            } else if nameLow.contains("sort") || nameLow.contains("order") {
                rule = .intRange
                minVal = 1
                maxVal = 100
            } else {
                rule = .intRange
                minVal = 1
                maxVal = 10000
            }
        } else if typeLow.contains("uuid") {
            rule = .uuid
        } else {
            // 字符串字段按列名语义识别
            if nameLow == "id" || nameLow.hasSuffix("_id") || nameLow.contains("uuid") || nameLow.contains("trace") {
                rule = (maxLen > 0 && maxLen < 36) ? .uuidCompact : .uuid
            } else if nameLow.contains("email") || nameLow.contains("mail") {
                rule = .email
            } else if nameLow.contains("mobile") || nameLow.contains("phone") || nameLow.contains("tel") {
                rule = .chinesePhone
            } else if nameLow.contains("user_name") || nameLow.contains("username") || nameLow.contains("account") || nameLow == "requester" {
                rule = .username
            } else if nameLow.contains("name") || nameLow.contains("nick") || nameLow.contains("author") {
                rule = .chineseName
            } else if nameLow.contains("city") || nameLow.contains("province") || nameLow.contains("region") || nameLow.contains("address") {
                rule = .chineseCity
            } else if nameLow == "ip" || nameLow.hasSuffix("_ip") || nameLow.contains("client_ip") {
                rule = .ipv4
            } else if nameLow.contains("url") || nameLow.contains("link") || nameLow.contains("avatar") || nameLow.contains("path") {
                rule = .url
            } else if nameLow.contains("status") {
                rule = .enumChoice
                choices = "ACTIVE,PENDING,DONE"
            } else {
                rule = .randomText
            }
        }

        return MockColumnConfig(
            column: col,
            included: true,
            rule: rule,
            intMin: minVal,
            intMax: maxVal,
            decimalScale: 2,
            customChoices: choices,
            fixedText: "",
            maxLength: maxLen,
            fkReferencedTable: nil,
            fkReferencedColumn: nil
        )
    }

    private nonisolated static let surnames = ["张", "王", "李", "赵", "陈", "刘", "周", "吴", "郑", "孙", "马", "朱", "胡", "林", "郭", "何"]
    private nonisolated static let givenNames = ["伟", "芳", "敏", "静", "磊", "洋", "勇", "艳", "杰", "明", "超", "秀英", "浩然", "梓涵", "宇轩", "思琪"]
    private nonisolated static let cities = ["北京市朝阳区", "上海市浦东新区", "深圳市南山区", "杭州市西湖区", "成都市高新区", "南京市鼓楼区", "苏州市工业园区", "广州市天河区"]
    private nonisolated static let words = ["alpha", "beta", "gamma", "delta", "order", "report", "metric", "sample", "record", "batch", "item", "node"]

    private nonisolated static func generateRow(
        index: Int,
        configs: [MockColumnConfig],
        fkPools: [String: [String]],
        nullRatePercent: Int,
        engine: DatabaseEngine,
        dateFmt: DateFormatter,
        tsFmt: DateFormatter
    ) -> [String?] {
        let now = Date()

        return configs.map { cfg in
            if cfg.column.isNullable && !cfg.column.isPrimaryKey && nullRatePercent > 0 {
                if Int.random(in: 1...100) <= nullRatePercent {
                    return nil
                }
            }

            let raw: String
            switch cfg.rule {
            case .skipAutoIncrement:
                return nil
            case .uuid:
                raw = UUID().uuidString.lowercased()
            case .uuidCompact:
                raw = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            case .sequenceInt:
                raw = "\(cfg.intMin + index)"
            case .intRange:
                let lo = min(cfg.intMin, cfg.intMax)
                let hi = max(cfg.intMin, cfg.intMax)
                raw = "\(Int.random(in: lo...hi))"
            case .decimalRange:
                let lo = Double(min(cfg.intMin, cfg.intMax))
                let hi = Double(max(cfg.intMin, cfg.intMax))
                let val = Double.random(in: lo...max(lo + 0.01, hi))
                raw = String(format: "%.\(cfg.decimalScale)f", val)
            case .boolean:
                if engine == .postgresql {
                    raw = Bool.random() ? "true" : "false"
                } else {
                    raw = Bool.random() ? "1" : "0"
                }
            case .chineseName:
                raw = (surnames.randomElement() ?? "张") + (givenNames.randomElement() ?? "明")
            case .username:
                raw = "\(words.randomElement() ?? "user")_\(Int.random(in: 100...9999))"
            case .email:
                raw = "\(words.randomElement() ?? "user")\(Int.random(in: 10...9999))@example.com"
            case .chinesePhone:
                let prefix = ["138", "139", "150", "158", "186", "188", "177"].randomElement() ?? "138"
                raw = "\(prefix)\(Int.random(in: 10000000...99999999))"
            case .chineseCity:
                raw = cities.randomElement() ?? "北京市朝阳区"
            case .ipv4:
                raw = "10.\(Int.random(in: 0...255)).\(Int.random(in: 0...255)).\(Int.random(in: 1...254))"
            case .url:
                raw = "https://example.com/\(words.randomElement() ?? "item")/\(Int.random(in: 1000...99999))"
            case .dateRange:
                let offsetDays = Double(Int.random(in: -365...0)) * 86400
                raw = dateFmt.string(from: now.addingTimeInterval(offsetDays))
            case .timestampRange:
                let offsetSec = Double(Int.random(in: -365 * 86400...0))
                raw = tsFmt.string(from: now.addingTimeInterval(offsetSec))
            case .enumChoice:
                let items = cfg.customChoices
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                raw = items.randomElement() ?? "1"
            case .foreignKeySample:
                if let refT = cfg.fkReferencedTable,
                   let refC = cfg.fkReferencedColumn,
                   let pool = fkPools["\(refT).\(refC)"],
                   let picked = pool.randomElement()
                {
                    raw = picked
                } else {
                    raw = "\(Int.random(in: 1...100))"
                }
            case .jsonObject:
                raw = "{\"seq\":\(index + 1),\"tag\":\"\(words.randomElement() ?? "sample")\"}"
            case .randomText:
                raw = "\(words.randomElement() ?? "sample")_\(words.randomElement() ?? "data")_\(index + 1)"
            case .fixedValue:
                raw = cfg.fixedText
            }

            if cfg.maxLength > 0 && raw.count > cfg.maxLength
                && cfg.rule != .intRange && cfg.rule != .decimalRange && cfg.rule != .sequenceInt
                && cfg.rule != .dateRange && cfg.rule != .timestampRange && cfg.rule != .boolean && cfg.rule != .jsonObject
            {
                return String(raw.prefix(cfg.maxLength))
            }
            return raw
        }
    }
}
