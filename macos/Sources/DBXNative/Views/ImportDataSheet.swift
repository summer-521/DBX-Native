import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ImportTarget: Identifiable {
    var id: String { "\(connectionID)::\(database)::\(schema ?? "")::\(tableName)" }
    let connectionID: String
    let database: String
    let schema: String?
    let tableName: String
}

private enum ImportSourceFormat: String, CaseIterable, Identifiable, Sendable {
    case txt
    case csv
    case json
    case excel

    var id: String { rawValue }

    var title: String {
        switch self {
        case .txt: "文本文件 (*.txt)"
        case .csv: "CSV 文件 (*.csv)"
        case .json: "JSON 文件 (*.json)"
        case .excel: "Excel 文件 (*.xlsx)"
        }
    }

    var allowedTypes: [UTType] {
        switch self {
        case .txt: [.plainText]
        case .csv: [.commaSeparatedText, .plainText]
        case .json: [.json]
        case .excel: [UTType(filenameExtension: "xlsx") ?? .data]
        }
    }

    var usesTextDelimiters: Bool {
        self == .csv || self == .txt
    }
}

private enum WizardStep: Int, CaseIterable {
    case format = 0
    case source = 1
    case delimiters = 2
    case options = 3
    case mapping = 4
    case mode = 5
    case result = 6
}

private enum TextEncodingOption: String, CaseIterable, Identifiable, Sendable {
    case utf8 = "65001 - [utf-8] Unicode (UTF-8)"
    case utf16 = "1200 - [utf-16] Unicode (UTF-16)"
    case gb18030 = "54936 - [gb18030] 简体中文 (GB18030 / GBK)"
    case latin1 = "28591 - [iso-8859-1] 西欧 (ISO)"

    var id: String { rawValue }

    var encoding: String.Encoding {
        switch self {
        case .utf8: .utf8
        case .utf16: .utf16
        case .gb18030: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        case .latin1: .isoLatin1
        }
    }
}

private enum RecordDelimiterOption: String, CaseIterable, Identifiable, Sendable {
    case auto = "自动 (LF / CRLF)"
    case lf = "LF"
    case crlf = "CRLF"
    case cr = "CR"

    var id: String { rawValue }
}

private enum FieldDelimiterOption: String, CaseIterable, Identifiable, Sendable {
    case comma = "逗号 (,)"
    case tab = "制表符 (Tab)"
    case semicolon = "分号 (;)"
    case pipe = "竖线 (|)"
    case space = "空格"
    case custom = "自定义"

    var id: String { rawValue }
}

private enum TextQualifierOption: String, CaseIterable, Identifiable, Sendable {
    case doubleQuote = "\""
    case singleQuote = "'"
    case none = "无"

    var id: String { rawValue }
}

private enum FieldValueStrategy: String, CaseIterable, Identifiable, Hashable, Sendable {
    case sourceValue = "使用源值"
    case autoIncrement = "数据库自增（忽略源值）"
    case uuid32 = "生成 UUID（32位）"
    case uuid36 = "生成 UUID（36位）"
    case uuid32IfEmpty = "空值补 UUID（32位）"
    case uuid36IfEmpty = "空值补 UUID（36位）"
    case currentTimestamp = "当前时间"
    case currentTimestampIfEmpty = "空值补当前时间"

    var id: String { rawValue }

    var generatesFreshPKValue: Bool {
        self == .uuid32 || self == .uuid36
    }

    var shortSummaryLabel: String {
        switch self {
        case .sourceValue: "使用源值"
        case .autoIncrement: "数据库自增"
        case .uuid32: "生成 UUID (32位)"
        case .uuid36: "生成 UUID (36位)"
        case .uuid32IfEmpty: "空值补 UUID (32位)"
        case .uuid36IfEmpty: "空值补 UUID (36位)"
        case .currentTimestamp: "当前时间"
        case .currentTimestampIfEmpty: "空值补当前时间"
        }
    }

    static func options(for column: ColumnMetadata?, hasSourceColumn: Bool) -> [FieldValueStrategy] {
        guard let column else { return [.sourceValue] }
        if column.isAutoIncrement {
            return hasSourceColumn ? [.autoIncrement, .sourceValue] : [.autoIncrement]
        }
        if column.isStringOrUUIDType {
            return hasSourceColumn
                ? [.sourceValue, .uuid32, .uuid36, .uuid32IfEmpty, .uuid36IfEmpty]
                : [.uuid32, .uuid36]
        }
        if column.isDateTimeType {
            return hasSourceColumn
                ? [.sourceValue, .currentTimestamp, .currentTimestampIfEmpty]
                : [.currentTimestamp]
        }
        return [.sourceValue]
    }
}

private struct FieldMappingRow: Identifiable, Hashable, Sendable {
    let id: String
    let sourceIndex: Int? // nil for virtual auto-generated columns not in source file
    let sourceName: String
    var targetColumn: String // "" means ignore
    var isPrimaryKey: Bool
    var valueStrategy: FieldValueStrategy
}

/// Navicat 风格 6 步数据导入向导（支持 CSV / TXT / JSON / Excel .xlsx）
struct ImportDataSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState
    let target: ImportTarget

    @State private var step: WizardStep = .format
    @State private var sourceFormat: ImportSourceFormat = .csv

    // Step 2: 源文件与编码/工作表
    @State private var fileURL: URL?
    @State private var textEncoding: TextEncodingOption = .utf8
    @State private var workbookSheets: [XLSXSheetData] = []
    @State private var selectedSheetIndex: Int = 0

    // Step 3: 分隔符
    @State private var recordDelimiter: RecordDelimiterOption = .auto
    @State private var fieldDelimiter: FieldDelimiterOption = .comma
    @State private var customDelimiter: String = ","
    @State private var textQualifier: TextQualifierOption = .doubleQuote

    // Step 4: 行选项
    @State private var hasHeaderRow: Bool = true
    @State private var headerRowText: String = "1"
    @State private var dataStartRowText: String = "2"
    @State private var dataEndRowText: String = ""
    @State private var reparseDebounceTask: Task<Void, Never>? = nil

    // Step 5: 字段映射
    @State private var targetColumns: [ColumnMetadata] = []
    @State private var mappings: [FieldMappingRow] = []

    // Step 6: 导入模式
    @State private var importMode: ImportMode = .append

    // 解析与执行状态
    @State private var parsedColumns: [String] = []
    @State private var parsedRows: [[String?]] = []
    @State private var previewIsTruncated: Bool = false
    @State private var sourceFileByteSize: Int64 = 0
    @State private var parseError: String?
    @State private var parseTask: Task<Void, Never>?
    @State private var isParsingFile: Bool = false
    @State private var importError: String?
    @State private var isImporting: Bool = false
    @State private var showDestructiveImportConfirm: Bool = false
    @State private var importTask: Task<Void, Never>?
    @State private var importSucceeded: Bool = false
    @State private var importedRowCount: Int = 0
    @State private var importDurationSeconds: Double = 0
    @State private var importLogs: [String] = []

    private var formattedFileSize: String {
        ByteCountFormatter.string(fromByteCount: sourceFileByteSize, countStyle: .file)
    }

    private var activeSteps: [WizardStep] {
        sourceFormat.usesTextDelimiters
            ? [.format, .source, .delimiters, .options, .mapping, .mode]
            : [.format, .source, .options, .mapping, .mode]
    }

    private var currentStepPos: Int {
        activeSteps.firstIndex(of: step) ?? 0
    }

    private var effectiveMappedCount: Int {
        mappings.filter { !$0.targetColumn.isEmpty && $0.valueStrategy != .autoIncrement }.count
    }

    private var selectedPKColumns: [String] {
        mappings.filter { !$0.targetColumn.isEmpty && $0.isPrimaryKey && $0.valueStrategy != .autoIncrement }.map(\.targetColumn)
    }

    private var duplicateTargetColumns: [String] {
        var counts: [String: Int] = [:]
        for row in mappings where !row.targetColumn.isEmpty {
            counts[row.targetColumn, default: 0] += 1
        }
        return counts.filter { $0.value > 1 }.keys.sorted()
    }

    private var pkStrategyWarning: String? {
        guard importMode.requiresPrimaryKey else { return nil }
        let mappedPKRows = mappings.filter { !$0.targetColumn.isEmpty && $0.isPrimaryKey }
        if mappedPKRows.contains(where: { $0.valueStrategy == .autoIncrement }) && selectedPKColumns.isEmpty {
            return "当前主键设为「数据库自增（忽略源值）」，无法按主键匹配已有记录；请在上一步将主键策略切换为「使用源值」，或改用「追加」模式。"
        }
        if mappedPKRows.contains(where: { $0.valueStrategy.generatesFreshPKValue }) {
            return "当前主键设为每次生成新 UUID，无法按原主键匹配已有记录；请在上一步改为「使用源值」或「空值补 UUID」，或改用「追加」模式。"
        }
        if selectedPKColumns.isEmpty {
            return "「\(importMode == .delete ? "删除" : "更新")」模式需要在上一步「字段映射」中至少勾选一个主键列。"
        }
        return nil
    }

    private var unmappedGeneratableTargetColumns: [ColumnMetadata] {
        let mappedNames = Set(mappings.map(\.targetColumn).filter { !$0.isEmpty })
        return targetColumns.filter { col in
            !mappedNames.contains(col.name) && (col.isStringOrUUIDType || col.isDateTimeType)
        }
    }

    private var activeSpecialStrategySummaries: [String] {
        mappings.compactMap { row -> String? in
            guard !row.targetColumn.isEmpty, row.valueStrategy != .sourceValue else { return nil }
            return "\(row.targetColumn): \(row.valueStrategy.shortSummaryLabel)"
        }
    }

    private var canProceedNext: Bool {
        guard !isParsingFile else { return false }
        switch step {
        case .format:
            return true
        case .source:
            return fileURL != nil && parseError == nil && !parsedColumns.isEmpty
        case .delimiters, .options:
            return !parsedColumns.isEmpty
        case .mapping:
            return effectiveMappedCount > 0 && duplicateTargetColumns.isEmpty && !parsedRows.isEmpty
        case .mode, .result:
            return false
        }
    }

    private var isReadOnlyTarget: Bool {
        appState.isReadOnlyConnection(target.connectionID)
    }

    private var canStartImport: Bool {
        guard !isReadOnlyTarget,
              !isImporting,
              !isParsingFile,
              fileURL != nil,
              parseError == nil,
              effectiveMappedCount > 0,
              duplicateTargetColumns.isEmpty,
              !parsedRows.isEmpty,
              pkStrategyWarning == nil
        else { return false }
        return true
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            if isReadOnlyTarget {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(.orange)
                    Text("当前连接已开启「只读保护模式」，无法向目标表导入数据。")
                        .font(.callout)
                        .foregroundStyle(.orange)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.1))
            }
            Divider()

            Group {
                switch step {
                case .format:
                    stepFormatView
                case .source:
                    stepSourceView
                case .delimiters:
                    stepDelimitersView
                case .options:
                    stepOptionsView
                case .mapping:
                    stepMappingView
                case .mode:
                    stepModeView
                case .result:
                    stepResultView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Divider()
            footerBar
        }
        .frame(width: 790, height: 540)
        .interactiveDismissDisabled(isImporting)
        .task {
            targetColumns = await appState.loadTargetColumnsForImport(
                connectionID: target.connectionID,
                database: target.database,
                schema: target.schema,
                tableName: target.tableName
            )
            rebuildMappings()
        }
        .onDisappear {
            parseTask?.cancel()
            parseTask = nil
            importTask?.cancel()
            importTask = nil
        }
        .alert(
            importMode == .copy ? "确认清空目标表并重新导入？" : "确认按导入文件批量删除目标表记录？",
            isPresented: $showDestructiveImportConfirm
        ) {
            Button("取消", role: .cancel) {}
            Button(importMode == .copy ? "清空并导入" : "确认删除", role: .destructive) {
                importTask?.cancel()
                importTask = Task { await executeImport() }
            }
        } message: {
            if importMode == .copy {
                Text("当前选择了「复制」模式，开始前将先清空表「\(target.tableName)」中的全部现有数据，再导入新数据。此操作不可撤销。")
            } else {
                Text("当前选择了「删除」模式，将根据匹配主键删除表「\(target.tableName)」中对应的记录。此操作不可撤销。")
            }
        }
    }

    // MARK: - 顶部标题与步骤条

    private var headerBar: some View {
        HStack {
            let scope = target.schema.map { "\(target.database).\($0)" } ?? target.database
            Label("导入向导 — \(scope).\(target.tableName)", systemImage: "square.and.arrow.down.on.square")
                .font(.headline)
            Spacer()
            Text(step == .result ? "导入结果" : "步骤 \(currentStepPos + 1) / \(activeSteps.count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.quaternary.opacity(0.6), in: Capsule())
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(.bar)
    }

    // MARK: - 第 1 步：选择导入格式

    private var stepFormatView: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("这个向导允许你指定如何导入数据。你要选择哪种数据导入格式？")
                .font(.callout.weight(.semibold))

            Text("导入类型：")
                .font(.callout)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 10) {
                ForEach(ImportSourceFormat.allCases) { fmt in
                    WizardRadioRow(title: fmt.title, isSelected: sourceFormat == fmt) {
                        if sourceFormat != fmt {
                            sourceFormat = fmt
                            fileURL = nil
                            parsedColumns = []
                            parsedRows = []
                            workbookSheets = []
                            parseError = nil
                            if fmt == .txt {
                                fieldDelimiter = .tab
                                if hasHeaderRow && dataStartRowText == "1" { dataStartRowText = "2" }
                            } else if fmt == .csv {
                                fieldDelimiter = .comma
                                if hasHeaderRow && dataStartRowText == "1" { dataStartRowText = "2" }
                            } else if fmt == .json {
                                dataStartRowText = "1"
                            } else if hasHeaderRow && dataStartRowText == "1" {
                                dataStartRowText = "2"
                            }
                        }
                    }
                }
            }
            .padding(.leading, 4)

            Spacer()
        }
        .padding(24)
    }

    // MARK: - 第 2 步：选择导入文件与编码 / 工作表

    private var stepSourceView: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("请提供要导入的文件。")
                .font(.callout.weight(.semibold))

            VStack(spacing: 0) {
                HStack {
                    Text("导入源")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(.bar)

                Divider()

                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if let url = fileURL {
                            HStack(spacing: 8) {
                                Image(systemName: sourceFormat == .excel ? "tablecells.badge.ellipsis" : "doc.text")
                                    .foregroundStyle(Color.accentColor)
                                Text(url.path)
                                    .font(.callout.monospaced())
                                    .textSelection(.enabled)
                                Spacer()
                            }
                            .padding(10)
                        } else {
                            Text("尚未选择 \(sourceFormat.title) 文件，请点击下方「添加文件…」按钮选择。")
                                .font(.callout)
                                .foregroundStyle(.tertiary)
                                .padding(14)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(Color(nsColor: .textBackgroundColor))
            }
            .frame(height: 220)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))

            HStack(spacing: 10) {
                Button("添加文件…") {
                    pickSourceFile()
                }
                .buttonStyle(.bordered)

                if let parseError {
                    Text(parseError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                } else if !parsedColumns.isEmpty {
                    Text(previewIsTruncated
                         ? "已识别 \(parsedColumns.count) 列 · 流式预览前 \(parsedRows.count) 行（文件 \(formattedFileSize)）"
                         : "已解析 \(parsedColumns.count) 列 · \(parsedRows.count) 行")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.green)
                }
            }

            if sourceFormat == .excel && !workbookSheets.isEmpty {
                HStack(spacing: 10) {
                    Text("工作表:")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    FixedWidthPopUpButton(
                        items: Array(workbookSheets.enumerated()).map { ($0.offset, "\($0.element.name) (\($0.element.rows.count) 行)") },
                        selection: $selectedSheetIndex
                    )
                    .frame(width: 300, height: 24)
                    .onChange(of: selectedSheetIndex) { _, _ in
                        reparseCurrentSource()
                    }
                }
            } else if sourceFormat.usesTextDelimiters {
                HStack(spacing: 10) {
                    Text("编码:")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    FixedWidthPopUpButton(
                        items: TextEncodingOption.allCases.map { ($0, $0.rawValue) },
                        selection: $textEncoding
                    )
                    .frame(width: 300, height: 24)
                    .onChange(of: textEncoding) { _, _ in
                        reparseCurrentSource()
                    }
                }
            }

            Spacer()
        }
        .padding(24)
    }

    // MARK: - 第 3 步：分隔符设置（CSV / TXT）

    private var stepDelimitersView: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("你的字段要用什么分隔符来分隔？请选择合适的分隔符。")
                .font(.callout.weight(.semibold))

            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                GridRow {
                    Text("记录分隔符:")
                        .foregroundStyle(.secondary)
                        .gridColumnAlignment(.trailing)
                    FixedWidthPopUpButton(
                        items: RecordDelimiterOption.allCases.map { ($0, $0.rawValue) },
                        selection: $recordDelimiter
                    )
                    .frame(width: 220, height: 24)
                    .onChange(of: recordDelimiter) { _, _ in reparseCurrentSource() }
                }

                GridRow {
                    Text("字段分隔符:")
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        FixedWidthPopUpButton(
                            items: FieldDelimiterOption.allCases.map { ($0, $0.rawValue) },
                            selection: $fieldDelimiter
                        )
                        .frame(width: 220, height: 24)
                        .onChange(of: fieldDelimiter) { _, _ in reparseCurrentSource() }

                        if fieldDelimiter == .custom {
                            TextField(",", text: $customDelimiter)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 60)
                                .onChange(of: customDelimiter) { _, _ in scheduleDebouncedReparse() }
                        }
                    }
                }

                GridRow {
                    Text("文本识别符号:")
                        .foregroundStyle(.secondary)
                    FixedWidthPopUpButton(
                        items: TextQualifierOption.allCases.map { ($0, $0.rawValue) },
                        selection: $textQualifier
                    )
                    .frame(width: 220, height: 24)
                    .onChange(of: textQualifier) { _, _ in reparseCurrentSource() }
                }
            }

            if !parsedColumns.isEmpty {
                Divider()
                Text("当前分隔效果预览（共识别 \(parsedColumns.count) 列）：\(parsedColumns.joined(separator: " | "))")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }

            Spacer()
        }
        .padding(24)
    }

    private func scheduleDebouncedReparse() {
        reparseDebounceTask?.cancel()
        reparseDebounceTask = Task {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            reparseCurrentSource()
        }
    }

    // MARK: - 第 4 步：附加选项与数据预览

    private var stepOptionsView: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("你可以为源定义一些附加的选项。")
                .font(.callout.weight(.semibold))

            VStack(alignment: .leading, spacing: 10) {
                if sourceFormat != .json {
                    HStack(spacing: 10) {
                        Toggle("字段名称行:", isOn: $hasHeaderRow)
                            .toggleStyle(.checkbox)
                            .onChange(of: hasHeaderRow) { _, _ in reparseCurrentSource() }
                        Text("行")
                            .foregroundStyle(.secondary)
                        TextField("1", text: $headerRowText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 72)
                            .disabled(!hasHeaderRow)
                            .onChange(of: headerRowText) { _, _ in scheduleDebouncedReparse() }
                    }
                }

                HStack(spacing: 10) {
                    Text("数据行: 行")
                        .foregroundStyle(.secondary)
                    TextField(sourceFormat == .json ? "1" : "2", text: $dataStartRowText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 72)
                        .onChange(of: dataStartRowText) { _, _ in scheduleDebouncedReparse() }
                    Text("~ 行")
                        .foregroundStyle(.secondary)
                    TextField("文件结束", text: $dataEndRowText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 100)
                        .onChange(of: dataEndRowText) { _, _ in scheduleDebouncedReparse() }
                }
            }

            Divider()

            Text(previewIsTruncated
                 ? "数据预览（大文件流式预览：已采样 \(parsedRows.count) 行，下方展示前 8 行，导入时后台分块读取全量）"
                 : "数据预览（共 \(parsedRows.count) 行，下方展示前 8 行）")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if parsedColumns.isEmpty {
                ContentUnavailableView("暂无可预览数据", systemImage: "tablecells")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView([.horizontal, .vertical]) {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 12) {
                            ForEach(Array(parsedColumns.enumerated()), id: \.offset) { _, col in
                                Text(col)
                                    .font(.caption.monospaced().weight(.bold))
                                    .frame(width: 130, alignment: .leading)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.bar)

                        Divider()

                        ForEach(Array(parsedRows.prefix(8).enumerated()), id: \.offset) { _, row in
                            HStack(spacing: 12) {
                                ForEach(0..<parsedColumns.count, id: \.self) { cIdx in
                                    let val = cIdx < row.count ? row[cIdx] : nil
                                    Text(val ?? "NULL")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(val == nil ? .tertiary : .primary)
                                        .frame(width: 130, alignment: .leading)
                                        .lineLimit(1)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            Divider().opacity(0.4)
                        }
                    }
                }
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))
            }
        }
        .padding(24)
    }

    // MARK: - 第 5 步：字段映射

    private var stepMappingView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("你可以定义字段映射。设置映射来指定源字段和目的字段之间的对应关系。")
                .font(.callout.weight(.semibold))

            HStack(spacing: 8) {
                Image(systemName: "tablecells")
                    .foregroundStyle(Color.accentColor)
                Text("\(target.tableName)  <-  \(fileURL?.lastPathComponent ?? "")")
                    .font(.callout.monospaced().weight(.medium))
                Spacer()
                if !unmappedGeneratableTargetColumns.isEmpty {
                    Menu("+ 添加生成列") {
                        ForEach(unmappedGeneratableTargetColumns) { col in
                            Button("\(col.name) (\(col.dataType))") {
                                addVirtualGeneratedColumn(col)
                            }
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
                Text("已映射 \(effectiveMappedCount) / \(mappings.count) 列")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))

            if !duplicateTargetColumns.isEmpty {
                Label(
                    "目标字段重复映射：\(duplicateTargetColumns.joined(separator: "、"))，请修改映射或忽略重复列。",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.red)
            }

            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Text("源字段")
                        .frame(width: 165, alignment: .leading)
                    Divider().frame(height: 14)
                    Text("目标字段")
                        .padding(.leading, 10)
                        .frame(width: 215, alignment: .leading)
                    Divider().frame(height: 14)
                    Text("值策略")
                        .padding(.leading, 10)
                        .frame(width: 205, alignment: .leading)
                    Divider().frame(height: 14)
                    Text("主键")
                        .frame(width: 52, alignment: .center)
                    Spacer()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(.bar)

                Divider()

                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach($mappings) { $row in
                            let rowID = row.id
                            FieldMappingRowView(
                                row: $row,
                                targetColumns: targetColumns,
                                onRemoveVirtual: {
                                    mappings.removeAll { $0.id == rowID }
                                }
                            )
                            Divider().opacity(0.45)
                        }
                    }
                }
                .background(Color(nsColor: .textBackgroundColor))
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))

            if !activeSpecialStrategySummaries.isEmpty {
                Text("策略摘要：\(activeSpecialStrategySummaries.joined(separator: " · "))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(24)
    }

    // MARK: - 第 6 步：导入模式

    private var stepModeView: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("请选择一个所需的导入模式。")
                .font(.callout.weight(.semibold))

            Text("导入模式：")
                .font(.callout)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 10) {
                ForEach(ImportMode.allCases) { mode in
                    WizardRadioRow(title: mode.title, isSelected: importMode == mode) {
                        importMode = mode
                    }
                }
            }
            .padding(.leading, 4)

            if let pkStrategyWarning {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(pkStrategyWarning)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                .padding(.top, 4)
            }

            if let importError {
                Text(importError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            Spacer()

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    Label("目标：\(target.tableName)", systemImage: "tablecells")
                    Label("映射字段：\(effectiveMappedCount) 列", systemImage: "arrow.left.arrow.right")
                    Label(previewIsTruncated ? "待处理：流式全量（\(formattedFileSize)）" : "待处理：\(parsedRows.count) 行", systemImage: "list.number")
                }
                if !activeSpecialStrategySummaries.isEmpty {
                    Text("值策略：\(activeSpecialStrategySummaries.joined(separator: " · "))")
                        .lineLimit(2)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
        }
        .padding(24)
    }

    // MARK: - 第 7 步：执行与导入结果

    private var stepResultView: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                if isImporting {
                    ProgressView()
                        .controlSize(.regular)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(previewIsTruncated
                             ? "正在后台分块流式导入（已处理 \(importedRowCount) 行）…"
                             : "正在事务导入 \(parsedRows.count) 行数据…")
                            .font(.headline)
                        Text("请勿关闭窗口，正在写入 \(target.tableName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if importSucceeded {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("导入完成")
                            .font(.headline)
                        Text("已成功处理 \(importedRowCount) 行数据（事务已提交）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(.red)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("导入失败")
                            .font(.headline)
                        Text(importedRowCount > 0
                            ? "当前批次已回滚，但此前已分批提交 \(importedRowCount) 行数据，请检查目标表"
                            : "事务已回滚，目标表数据未被修改")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }

            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("目标表")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(target.tableName)
                        .font(.caption.monospaced().weight(.medium))
                }
                Divider().frame(height: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("导入模式")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(importMode.title)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                }
                Divider().frame(height: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("处理行数")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(previewIsTruncated ? "\(importedRowCount) 行" : "\(importedRowCount) / \(parsedRows.count)")
                        .font(.caption.monospacedDigit().weight(.medium))
                }
                Divider().frame(height: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("耗时")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(String(format: "%.2f 秒", importDurationSeconds))
                        .font(.caption.monospacedDigit().weight(.medium))
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))

            if let importError, !importSucceeded {
                Text(importError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .lineLimit(4)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("执行日志")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(importLogs.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption.monospaced())
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(10)
                }
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))
            }
        }
        .padding(24)
    }

    // MARK: - 底部向导导航栏

    private var footerBar: some View {
        HStack {
            if step == .result {
                if isImporting {
                    ProgressView().controlSize(.small)
                    Text("正在执行事务导入…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("取消导入", role: .destructive) {
                        importTask?.cancel()
                    }
                    .buttonStyle(.bordered)
                } else if importSucceeded {
                    Spacer()
                    Button("关闭") { dismiss() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("返回修改") {
                        step = .mode
                    }
                    Spacer()
                    Button("关闭") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            } else {
                if isImporting {
                    ProgressView().controlSize(.small)
                    Text(previewIsTruncated
                         ? "正在后台分块流式导入（已处理 \(importedRowCount) 行）…"
                         : "正在事务导入 \(parsedRows.count) 行数据…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("取消导入", role: .destructive) {
                        importTask?.cancel()
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button("取消") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    if isParsingFile {
                        ProgressView().controlSize(.small)
                        Text("正在解析文件…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Button("上一步") {
                    if currentStepPos > 0 {
                        step = activeSteps[currentStepPos - 1]
                    }
                }
                .disabled(isImporting || currentStepPos == 0)

                Button("下一步") {
                    if currentStepPos + 1 < activeSteps.count {
                        step = activeSteps[currentStepPos + 1]
                    }
                }
                .disabled(isImporting || !canProceedNext || currentStepPos >= activeSteps.count - 1)

                Button("开始") {
                    if importMode == .copy || importMode == .delete {
                        showDestructiveImportConfirm = true
                    } else {
                        importTask?.cancel()
                        importTask = Task { await executeImport() }
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint((importMode == .copy || importMode == .delete) ? .red : nil)
                .disabled(!canStartImport)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    // MARK: - 文件选择、多格式解析与映射构建

    private func pickSourceFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = sourceFormat.allowedTypes
        guard panel.runModal() == .OK, let url = panel.url else { return }
        fileURL = url
        selectedSheetIndex = 0
        workbookSheets = []
        mappings = []
        reparseCurrentSource()
    }

    private func reparseCurrentSource() {
        parseTask?.cancel()
        parseTask = nil
        parseError = nil
        importError = nil
        parsedColumns = []
        parsedRows = []
        previewIsTruncated = false
        sourceFileByteSize = 0

        guard let url = fileURL else {
            isParsingFile = false
            return
        }

        isParsingFile = true
        let format = sourceFormat
        let cachedSheets = workbookSheets
        let sheetIdx = selectedSheetIndex
        let encoding = textEncoding.encoding
        let recDelim = recordDelimiter
        let fldDelim = fieldDelimiter
        let custDelim = customDelimiter
        let qualifier = textQualifier
        let hasHeader = hasHeaderRow
        let headerRowStr = headerRowText
        let dataStartStr = dataStartRowText
        let dataEndStr = dataEndRowText

        parseTask = Task { @MainActor in
            defer {
                if !Task.isCancelled {
                    isParsingFile = false
                }
            }
            do {
                struct ParsedPayload: Sendable {
                    let sheets: [XLSXSheetData]?
                    let columns: [String]
                    let rows: [[String?]]
                    let isTruncated: Bool
                    let fileByteSize: Int64
                    let error: String?
                }

                let worker = Task.detached(priority: .userInitiated) { () async throws -> ParsedPayload in
                    let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                    var loadedSheets: [XLSXSheetData]? = nil
                    var rawTableRows: [[String?]] = []
                    var reachedEOF = true

                    switch format {
                    case .excel:
                        let sheets: [XLSXSheetData]
                        if cachedSheets.isEmpty {
                            sheets = try XLSXCodec.readWorkbook(from: url)
                            loadedSheets = sheets
                        } else {
                            sheets = cachedSheets
                        }
                        try Task.checkCancellation()
                        let safeIdx = min(max(0, sheetIdx), max(0, sheets.count - 1))
                        if safeIdx < sheets.count {
                            rawTableRows = sheets[safeIdx].rows
                        }

                    case .json:
                        let data = try Data(contentsOf: url)
                        try Task.checkCancellation()
                        guard let array = try JSONSerialization.jsonObject(with: data) as? [[String: Any]], !array.isEmpty else {
                            return ParsedPayload(sheets: nil, columns: [], rows: [], isTruncated: false, fileByteSize: fileSize, error: "JSON 文件必须是非空的对象数组（[{\"col\": \"val\"}]）")
                        }
                        try Task.checkCancellation()
                        var orderedKeys: [String] = []
                        var seenKeys = Set<String>()
                        for item in array {
                            for k in item.keys.sorted() where seenKeys.insert(k).inserted {
                                orderedKeys.append(k)
                            }
                        }
                        let startRow1Based = max(1, Int(dataStartStr) ?? 1)
                        let startOffset = startRow1Based - 1
                        let endOffset = Int(dataEndStr).map { max(startOffset, $0) } ?? array.count
                        let slice = array[min(startOffset, array.count)..<min(endOffset, array.count)]
                        let rows = slice.map { dict in
                            orderedKeys.map { key -> String? in
                                guard let v = dict[key], !(v is NSNull) else { return nil }
                                if let b = v as? Bool {
                                    return b ? "true" : "false"
                                }
                                if let num = v as? NSNumber {
                                    if CFGetTypeID(num) == CFBooleanGetTypeID() {
                                        return num.boolValue ? "true" : "false"
                                    }
                                    return num.stringValue
                                }
                                if let s = v as? String {
                                    return s
                                }
                                if JSONSerialization.isValidJSONObject(v),
                                   let nestedData = try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .withoutEscapingSlashes]),
                                   let nestedStr = String(data: nestedData, encoding: .utf8) {
                                    return nestedStr
                                }
                                return "\(v)"
                            }
                        }
                        return ParsedPayload(sheets: nil, columns: orderedKeys, rows: rows, isTruncated: false, fileByteSize: fileSize, error: nil)

                    case .csv, .txt:
                        let headerIdx = max(0, (Int(headerRowStr) ?? 1) - 1)
                        let defaultStart = hasHeader ? (headerIdx + 2) : 1
                        let startIdx = max(0, (Int(dataStartStr) ?? defaultStart) - 1)
                        let previewRowLimit = max(200, startIdx + 50)
                        let previewByteLimit: Int64 = 512 * 1024

                        let reader = try DelimitedStreamReader(
                            url: url,
                            encoding: encoding,
                            recordDelimiter: recDelim,
                            fieldDelimiter: fldDelim,
                            customDelimiter: custDelim,
                            textQualifier: qualifier
                        )
                        let preview = try await reader.readPreview(maxRows: previewRowLimit, maxBytes: previewByteLimit)
                        await reader.close()
                        rawTableRows = preview.rows
                        reachedEOF = preview.reachedEOF
                    }

                    try Task.checkCancellation()
                    guard !rawTableRows.isEmpty else {
                        return ParsedPayload(sheets: loadedSheets, columns: [], rows: [], isTruncated: false, fileByteSize: fileSize, error: "文件中没有数据行。")
                    }

                    let headerIndex = max(0, (Int(headerRowStr) ?? 1) - 1)
                    let maxWidth = rawTableRows.map(\.count).max() ?? 0
                    guard maxWidth > 0 else {
                        return ParsedPayload(sheets: loadedSheets, columns: [], rows: [], isTruncated: false, fileByteSize: fileSize, error: "未识别到有效列。")
                    }

                    let cols: [String]
                    if hasHeader, headerIndex < rawTableRows.count {
                        let headerRow = rawTableRows[headerIndex]
                        cols = (0..<maxWidth).map { i in
                            let raw = (i < headerRow.count ? headerRow[i] : nil)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            return raw.isEmpty ? "column_\(i + 1)" : raw
                        }
                    } else {
                        cols = (0..<maxWidth).map { "column_\($0 + 1)" }
                    }

                    let defaultStart = hasHeader ? (headerIndex + 2) : 1
                    let startRow1Based = Int(dataStartStr) ?? defaultStart
                    let startIdx = max(0, startRow1Based - 1)
                    let parsedEndRow = Int(dataEndStr)
                    let endIdx = parsedEndRow.map { min(rawTableRows.count, max(startIdx, $0)) } ?? rawTableRows.count

                    let rows: [[String?]]
                    if startIdx < endIdx {
                        rows = rawTableRows[startIdx..<endIdx].filter { row in
                            row.contains { ($0?.isEmpty == false) }
                        }
                    } else {
                        rows = []
                    }

                    let endRowAlreadyReached = parsedEndRow.map { rawTableRows.count >= $0 } ?? false
                    let isTruncated = !reachedEOF && !endRowAlreadyReached

                    return ParsedPayload(
                        sheets: loadedSheets,
                        columns: cols,
                        rows: rows,
                        isTruncated: isTruncated,
                        fileByteSize: fileSize,
                        error: nil
                    )
                }

                let payload = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }

                guard !Task.isCancelled else { return }
                sourceFileByteSize = payload.fileByteSize
                if let sheets = payload.sheets {
                    workbookSheets = sheets
                }
                if let err = payload.error {
                    parseError = err
                    return
                }
                parsedColumns = payload.columns
                parsedRows = payload.rows
                previewIsTruncated = payload.isTruncated
                rebuildMappings()
            } catch {
                guard !Task.isCancelled else { return }
                parseError = "解析文件失败：\(error.localizedDescription)"
            }
        }
    }

    private func addVirtualGeneratedColumn(_ col: ColumnMetadata) {
        let strategy: FieldValueStrategy = if col.isAutoIncrement {
            .autoIncrement
        } else if col.isDateTimeType {
            .currentTimestamp
        } else {
            col.preferredUUIDCompact ? .uuid32 : .uuid36
        }
        let row = FieldMappingRow(
            id: "gen:\(col.name)",
            sourceIndex: nil,
            sourceName: "<自动生成>",
            targetColumn: col.name,
            isPrimaryKey: col.isPrimaryKey,
            valueStrategy: strategy
        )
        mappings.insert(row, at: 0)
    }

    private func rebuildMappings() {
        let validTargetNames = Set(targetColumns.map(\.name))
        let existingBySourceName: [String: FieldMappingRow] = Dictionary(
            mappings.compactMap { row in
                guard row.sourceIndex != nil else { return nil }
                return (row.sourceName.lowercased(), row)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let preservedVirtualRows = mappings.filter { row in
            row.sourceIndex == nil && (row.targetColumn.isEmpty || validTargetNames.contains(row.targetColumn))
        }

        var usedTargets = Set<String>(preservedVirtualRows.map(\.targetColumn).filter { !$0.isEmpty })
        var result: [FieldMappingRow] = parsedColumns.enumerated().map { idx, srcName in
            if let existing = existingBySourceName[srcName.lowercased()],
               existing.targetColumn.isEmpty || validTargetNames.contains(existing.targetColumn)
            {
                if !existing.targetColumn.isEmpty {
                    usedTargets.insert(existing.targetColumn)
                }
                return FieldMappingRow(
                    id: "src:\(idx)",
                    sourceIndex: idx,
                    sourceName: srcName,
                    targetColumn: existing.targetColumn,
                    isPrimaryKey: existing.isPrimaryKey,
                    valueStrategy: existing.valueStrategy
                )
            }
            let matched = targetColumns.first { $0.name.caseInsensitiveCompare(srcName) == .orderedSame }
            let targetName: String
            let isPK: Bool
            let strategy: FieldValueStrategy
            if let matched, usedTargets.insert(matched.name).inserted {
                targetName = matched.name
                isPK = matched.isPrimaryKey
                strategy = matched.isAutoIncrement ? .autoIncrement : .sourceValue
            } else {
                targetName = ""
                isPK = false
                strategy = .sourceValue
            }
            return FieldMappingRow(
                id: "src:\(idx)",
                sourceIndex: idx,
                sourceName: srcName,
                targetColumn: targetName,
                isPrimaryKey: isPK,
                valueStrategy: strategy
            )
        }

        if !preservedVirtualRows.isEmpty {
            result.insert(contentsOf: preservedVirtualRows, at: 0)
        } else {
            // 若目标表存在字符/UUID 主键且源文件中无此列，自动补充虚拟生成列（默认生成 UUID）
            var virtualPKRows: [FieldMappingRow] = []
            for col in targetColumns where col.isPrimaryKey && !col.isAutoIncrement && col.isStringOrUUIDType && !usedTargets.contains(col.name) {
                usedTargets.insert(col.name)
                virtualPKRows.append(
                    FieldMappingRow(
                        id: "gen:\(col.name)",
                        sourceIndex: nil,
                        sourceName: "<自动生成>",
                        targetColumn: col.name,
                        isPrimaryKey: true,
                        valueStrategy: col.preferredUUIDCompact ? .uuid32 : .uuid36
                    )
                )
            }
            result.insert(contentsOf: virtualPKRows, at: 0)
        }
        mappings = result
    }

    private func parseDelimitedText(_ content: String) -> [[String?]] {
        Self.parseDelimitedTextStatic(
            content,
            recordDelimiter: recordDelimiter,
            fieldDelimiter: fieldDelimiter,
            customDelimiter: customDelimiter,
            textQualifier: textQualifier
        )
    }

    nonisolated private static func parseDelimitedTextStatic(
        _ content: String,
        recordDelimiter: RecordDelimiterOption,
        fieldDelimiter: FieldDelimiterOption,
        customDelimiter: String,
        textQualifier: TextQualifierOption
    ) -> [[String?]] {
        let normalizedContent: String
        switch recordDelimiter {
        case .auto:
            normalizedContent = content.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        case .crlf:
            normalizedContent = content.replacingOccurrences(of: "\r\n", with: "\n")
        case .cr:
            normalizedContent = content.replacingOccurrences(of: "\r", with: "\n")
        case .lf:
            normalizedContent = content
        }

        let delimiterChar: Character = switch fieldDelimiter {
        case .comma: ","
        case .tab: "\t"
        case .semicolon: ";"
        case .pipe: "|"
        case .space: " "
        case .custom: customDelimiter.first ?? ","
        }

        let quoteChar: Character? = switch textQualifier {
        case .doubleQuote: "\""
        case .singleQuote: "'"
        case .none: nil
        }

        var rows: [[String?]] = []
        var currentRow: [String?] = []
        var currentField = ""
        var inQuotes = false
        var fieldWasQuoted = false
        var i = normalizedContent.startIndex
        let end = normalizedContent.endIndex
        var stepCount = 0

        while i < end {
            if stepCount & 2047 == 0 && Task.isCancelled {
                return []
            }
            stepCount &+= 1
            let ch = normalizedContent[i]
            let next = normalizedContent.index(after: i)
            if let q = quoteChar, ch == q {
                if inQuotes && next < end && normalizedContent[next] == q {
                    currentField.append(q)
                    i = normalizedContent.index(after: next)
                    continue
                } else {
                    if !inQuotes { fieldWasQuoted = true }
                    inQuotes.toggle()
                }
            } else if ch == delimiterChar && !inQuotes {
                currentRow.append((!fieldWasQuoted && currentField.isEmpty) ? nil : currentField)
                currentField = ""
                fieldWasQuoted = false
            } else if ch == "\n" && !inQuotes {
                currentRow.append((!fieldWasQuoted && currentField.isEmpty) ? nil : currentField)
                if currentRow.contains(where: { $0 != nil }) {
                    rows.append(currentRow)
                }
                currentRow = []
                currentField = ""
                fieldWasQuoted = false
            } else {
                currentField.append(ch)
            }
            i = next
        }

        if fieldWasQuoted || !currentField.isEmpty || !currentRow.isEmpty {
            currentRow.append((!fieldWasQuoted && currentField.isEmpty) ? nil : currentField)
            if currentRow.contains(where: { $0 != nil }) {
                rows.append(currentRow)
            }
        }
        return rows
    }

    private func executeImport() async {
        let activeMappings = mappings.filter { !$0.targetColumn.isEmpty && $0.valueStrategy != .autoIncrement }
        guard !activeMappings.isEmpty else { return }

        let logTimeFormatter = DateFormatter()
        logTimeFormatter.locale = Locale(identifier: "en_US_POSIX")
        logTimeFormatter.dateFormat = "HH:mm:ss"

        func appendLog(_ message: String) {
            importLogs.append("[\(logTimeFormatter.string(from: Date()))] \(message)")
        }

        step = .result
        isImporting = true
        importSucceeded = false
        importedRowCount = 0
        importDurationSeconds = 0
        importError = nil
        importLogs = []

        let startTime = Date()
        let isStreamedTextImport = previewIsTruncated && sourceFormat.usesTextDelimiters && fileURL != nil
        appendLog("开始导入：源文件 \(fileURL?.lastPathComponent ?? "") -> 目标表 \(target.tableName)")
        if isStreamedTextImport {
            appendLog("导入模式：\(importMode.title)，大文件流式分块读取（\(formattedFileSize)），写入 \(activeMappings.count) 列")
        } else {
            appendLog("导入模式：\(importMode.title)，待处理 \(parsedRows.count) 行，写入 \(activeMappings.count) 列")
        }
        if !activeSpecialStrategySummaries.isEmpty {
            appendLog("值策略：\(activeSpecialStrategySummaries.joined(separator: "；"))")
        }

        let now = Date()
        let dateTimeFormatter = DateFormatter()
        dateTimeFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateTimeFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"

        let dateOnlyFormatter = DateFormatter()
        dateOnlyFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateOnlyFormatter.dateFormat = "yyyy-MM-dd"

        let nowDateTime = dateTimeFormatter.string(from: now)
        let nowDateOnly = dateOnlyFormatter.string(from: now)
        let dateOnlyTargetCols = Set(targetColumns.filter(\.isDateOnlyType).map(\.name))
        let targetCols = activeMappings.map(\.targetColumn)
        let chunkSize = 500

        defer {
            isImporting = false
            importTask = nil
            importDurationSeconds = Date().timeIntervalSince(startTime)
        }

        do {
            let count: Int
            if isStreamedTextImport, let url = fileURL {
                let headerIndex = max(0, (Int(headerRowText) ?? 1) - 1)
                let defaultStart = hasHeaderRow ? (headerIndex + 2) : 1
                let startIdx = max(0, (Int(dataStartRowText) ?? defaultStart) - 1)
                let endIdx = Int(dataEndRowText).map { max(startIdx, $0) }
                let reader = try DelimitedStreamReader(
                    url: url,
                    encoding: textEncoding.encoding,
                    recordDelimiter: recordDelimiter,
                    fieldDelimiter: fieldDelimiter,
                    customDelimiter: customDelimiter,
                    textQualifier: textQualifier
                )

                do {
                    count = try await appState.importStreamedChunksIntoTable(
                        connectionID: target.connectionID,
                        database: target.database,
                        schema: target.schema,
                        tableName: target.tableName,
                        columns: targetCols,
                        totalExpectedRows: nil,
                        mode: importMode,
                        primaryKeyColumns: selectedPKColumns,
                        nextChunk: {
                            guard let rawChunk = try await reader.readNextDataChunk(
                                chunkSize: chunkSize,
                                startRowIndex: startIdx,
                                endRowIndex: endIdx
                            ) else {
                                return nil
                            }
                            return ImportRowProjector.projectChunk(
                                rawChunk,
                                mappings: activeMappings,
                                dateOnlyTargetCols: dateOnlyTargetCols,
                                nowDateTime: nowDateTime,
                                nowDateOnly: nowDateOnly
                            )
                        },
                        onProgress: { processed, _ in
                            importedRowCount = processed
                            appendLog("已流式分块提交 \(processed) 行…")
                        }
                    )
                    await reader.close()
                } catch {
                    await reader.close()
                    throw error
                }
            } else {
                let cachedRows = parsedRows
                let totalCount = cachedRows.count
                let producer = InMemoryChunkProducer(rows: cachedRows, chunkSize: chunkSize)
                count = try await appState.importStreamedChunksIntoTable(
                    connectionID: target.connectionID,
                    database: target.database,
                    schema: target.schema,
                    tableName: target.tableName,
                    columns: targetCols,
                    totalExpectedRows: totalCount,
                    mode: importMode,
                    primaryKeyColumns: selectedPKColumns,
                    nextChunk: {
                        guard let rawChunk = await producer.nextChunk() else {
                            return nil
                        }
                        return ImportRowProjector.projectChunk(
                            rawChunk,
                            mappings: activeMappings,
                            dateOnlyTargetCols: dateOnlyTargetCols,
                            nowDateTime: nowDateTime,
                            nowDateOnly: nowDateOnly
                        )
                    },
                    onProgress: { processed, total in
                        importedRowCount = processed
                        if let total, processed < total {
                            appendLog("已分批提交 \(processed) / \(total) 行…")
                        }
                    }
                )
            }

            importedRowCount = count
            importSucceeded = true
            let elapsed = String(format: "%.2f", Date().timeIntervalSince(startTime))
            appendLog("导入成功：共处理 \(count) 行，事务已提交，耗时 \(elapsed) 秒。")
        } catch is CancellationError {
            importError = "导入已由用户取消。"
            importSucceeded = false
            let elapsed = String(format: "%.2f", Date().timeIntervalSince(startTime))
            if importedRowCount > 0 {
                appendLog("导入已取消（前 \(importedRowCount) 行已提交，当前批次已回滚，耗时 \(elapsed) 秒）。")
            } else {
                appendLog("导入已取消（未提交任何记录，耗时 \(elapsed) 秒）。")
            }
        } catch {
            let errText = appState.formatError(error)
            importError = errText
            importSucceeded = false
            let elapsed = String(format: "%.2f", Date().timeIntervalSince(startTime))
            if importedRowCount > 0 {
                appendLog("导入中断（前 \(importedRowCount) 行已提交，当前批次已回滚，耗时 \(elapsed) 秒）：\(errText)")
            } else {
                appendLog("导入失败（事务已回滚，耗时 \(elapsed) 秒）：\(errText)")
            }
        }
    }
}

private struct FieldMappingRowView: View {
    @Binding var row: FieldMappingRow
    let targetColumns: [ColumnMetadata]
    let onRemoveVirtual: () -> Void

    private var targetMetadata: ColumnMetadata? {
        targetColumns.first { $0.name == row.targetColumn }
    }

    private var strategyOptions: [FieldValueStrategy] {
        FieldValueStrategy.options(for: targetMetadata, hasSourceColumn: row.sourceIndex != nil)
    }

    private var targetMenuItems: [(value: String, title: String)] {
        [("", "<忽略此列>")] + targetColumns.map { ($0.name, "\($0.name) (\($0.dataType))") }
    }

    var body: some View {
        HStack(spacing: 0) {
            Group {
                if row.sourceIndex == nil {
                    Text(row.sourceName)
                        .font(.callout.monospaced().italic())
                        .foregroundStyle(Color.accentColor)
                } else {
                    Text(row.sourceName)
                        .font(.callout.monospaced())
                }
            }
            .lineLimit(1)
            .frame(width: 165, alignment: .leading)

            Divider().frame(height: 16).opacity(0.4)

            FixedWidthPopUpButton(items: targetMenuItems, selection: $row.targetColumn)
                .frame(width: 201, height: 24)
                .padding(.leading, 10)
                .padding(.trailing, 4)
                .onChange(of: row.targetColumn) { _, newTarget in
                    if let matched = targetColumns.first(where: { $0.name == newTarget }) {
                        row.isPrimaryKey = matched.isPrimaryKey
                        if matched.isAutoIncrement {
                            row.valueStrategy = .autoIncrement
                        } else if row.sourceIndex == nil {
                            if matched.isDateTimeType {
                                row.valueStrategy = .currentTimestamp
                            } else {
                                row.valueStrategy = matched.preferredUUIDCompact ? .uuid32 : .uuid36
                            }
                        } else {
                            row.valueStrategy = .sourceValue
                        }
                    } else {
                        row.isPrimaryKey = false
                        row.valueStrategy = .sourceValue
                    }
                }

            Divider().frame(height: 16).opacity(0.4)

            Group {
                if strategyOptions.count > 1 || row.valueStrategy != .sourceValue {
                    FixedWidthPopUpButton(
                        items: strategyOptions.map { ($0, $0.rawValue) },
                        selection: $row.valueStrategy,
                        isEnabled: !row.targetColumn.isEmpty
                    )
                    .frame(width: 191, height: 24)
                } else {
                    Text(FieldValueStrategy.sourceValue.rawValue)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 8)
                        .frame(width: 191, alignment: .leading)
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, 4)

            Divider().frame(height: 16).opacity(0.4)

            Toggle("", isOn: $row.isPrimaryKey)
                .labelsHidden()
                .toggleStyle(.checkbox)
                .disabled(row.targetColumn.isEmpty || row.valueStrategy == .autoIncrement)
                .frame(width: 52, alignment: .center)

            if row.sourceIndex == nil {
                Button(action: onRemoveVirtual) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("移除此生成列")
                .padding(.trailing, 4)
            }

            Spacer()
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
    }
}

private struct FixedWidthPopUpButton<Value: Hashable>: NSViewRepresentable {
    let items: [(value: Value, title: String)]
    @Binding var selection: Value
    var isEnabled: Bool = true

    func makeCoordinator() -> Coordinator {
        Coordinator(items: items, selection: $selection)
    }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.controlSize = .regular
        button.font = .systemFont(ofSize: NSFont.systemFontSize(for: .regular))
        button.lineBreakMode = .byTruncatingTail
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.target = context.coordinator
        button.action = #selector(Coordinator.selectionChanged(_:))
        return button
    }

    func updateNSView(_ nsView: NSPopUpButton, context: Context) {
        context.coordinator.items = items
        context.coordinator.selection = $selection

        let titles = items.map(\.title)
        if nsView.itemTitles != titles {
            nsView.removeAllItems()
            nsView.addItems(withTitles: titles)
        }

        if let idx = items.firstIndex(where: { $0.value == selection }),
           nsView.indexOfSelectedItem != idx {
            nsView.selectItem(at: idx)
        }
        nsView.isEnabled = isEnabled
    }

    @MainActor
    final class Coordinator: NSObject {
        var items: [(value: Value, title: String)]
        var selection: Binding<Value>

        init(items: [(value: Value, title: String)], selection: Binding<Value>) {
            self.items = items
            self.selection = selection
        }

        @objc func selectionChanged(_ sender: NSPopUpButton) {
            let idx = sender.indexOfSelectedItem
            guard idx >= 0, idx < items.count else { return }
            selection.wrappedValue = items[idx].value
        }
    }
}

private struct WizardRadioRow: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.45), lineWidth: 1.5)
                        .frame(width: 15, height: 15)
                    if isSelected {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 15, height: 15)
                        Circle()
                            .fill(Color.white)
                            .frame(width: 5.5, height: 5.5)
                    }
                }
                Text(title)
                    .font(.callout)
                    .foregroundStyle(.primary)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 纯后台行投影工具：将原始行按字段映射与值策略（UUID / 时间戳）转换为目标列值
private enum ImportRowProjector {
    static func projectChunk(
        _ rawRows: [[String?]],
        mappings: [FieldMappingRow],
        dateOnlyTargetCols: Set<String>,
        nowDateTime: String,
        nowDateOnly: String
    ) -> [[String?]] {
        rawRows.map { srcRow in
            mappings.map { mapRow in
                let srcVal: String? = if let idx = mapRow.sourceIndex, idx < srcRow.count {
                    srcRow[idx]
                } else {
                    nil
                }
                let isEmptySource = srcVal?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
                let nowFormatted = dateOnlyTargetCols.contains(mapRow.targetColumn) ? nowDateOnly : nowDateTime

                switch mapRow.valueStrategy {
                case .sourceValue:
                    return srcVal
                case .autoIncrement:
                    return nil
                case .uuid32:
                    return UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                case .uuid36:
                    return UUID().uuidString.lowercased()
                case .uuid32IfEmpty:
                    return isEmptySource ? UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() : srcVal
                case .uuid36IfEmpty:
                    return isEmptySource ? UUID().uuidString.lowercased() : srcVal
                case .currentTimestamp:
                    return nowFormatted
                case .currentTimestampIfEmpty:
                    return isEmptySource ? nowFormatted : srcVal
                }
            }
        }
    }
}

/// 将已解析的内存行按块切分，便于在后台线程增量投影并提交
private actor InMemoryChunkProducer {
    private let rows: [[String?]]
    private let chunkSize: Int
    private var offset: Int = 0

    init(rows: [[String?]], chunkSize: Int) {
        self.rows = rows
        self.chunkSize = max(1, chunkSize)
    }

    func nextChunk() -> [[String?]]? {
        guard offset < rows.count else { return nil }
        let end = min(offset + chunkSize, rows.count)
        let slice = Array(rows[offset..<end])
        offset = end
        return slice
    }
}

/// 增量式 CSV / TXT 流式读取器（按 64KB 分块读取，安全处理跨块多字节编码与引号/CRLF 转义）
private actor DelimitedStreamReader {
    private let fileHandle: FileHandle
    private let encoding: String.Encoding
    private let recordDelimiter: RecordDelimiterOption
    private let delimiterChar: Character
    private let quoteChar: Character?
    private let ioChunkSize: Int = 65_536

    private var pendingBytes = Data()
    private var hasStrippedBOM = false
    private var eofReached = false
    private var totalBytesRead: Int64 = 0

    // 增量状态机
    private var inQuotes = false
    private var pendingQuote = false
    private var pendingCR = false
    private var fieldWasQuoted = false
    private var currentField = ""
    private var currentRow: [String?] = []

    // 已解析待消费的行队列
    private var queuedRows: [[String?]] = []
    private var queueHead: Int = 0
    private var rawRowIndex: Int = 0

    init(
        url: URL,
        encoding: String.Encoding,
        recordDelimiter: RecordDelimiterOption,
        fieldDelimiter: FieldDelimiterOption,
        customDelimiter: String,
        textQualifier: TextQualifierOption
    ) throws {
        self.fileHandle = try FileHandle(forReadingFrom: url)
        self.encoding = encoding
        self.recordDelimiter = recordDelimiter
        self.delimiterChar = switch fieldDelimiter {
        case .comma: ","
        case .tab: "\t"
        case .semicolon: ";"
        case .pipe: "|"
        case .space: " "
        case .custom: customDelimiter.first ?? ","
        }
        self.quoteChar = switch textQualifier {
        case .doubleQuote: "\""
        case .singleQuote: "'"
        case .none: nil
        }
    }

    deinit {
        try? fileHandle.close()
    }

    func close() {
        try? fileHandle.close()
    }

    /// 仅流式读取文件头部预览行（最多 maxRows 行或 maxBytes 字节），避免大文件全量读入内存
    func readPreview(maxRows: Int, maxBytes: Int64) throws -> (rows: [[String?]], reachedEOF: Bool) {
        var result: [[String?]] = []
        result.reserveCapacity(min(maxRows, 256))

        while result.count < maxRows {
            try Task.checkCancellation()
            if let row = popQueuedRow() {
                result.append(row)
                continue
            }
            if eofReached {
                break
            }
            if totalBytesRead >= maxBytes && result.count >= 2 {
                break
            }
            try pumpNextIOChunk()
        }

        let fullyRead = eofReached && queueHead >= queuedRows.count
        return (result, fullyRead)
    }

    /// 按块流式读取数据行（自动跳过 startRowIndex 之前行、截断 endRowIndex 之后行并过滤空行）
    func readNextDataChunk(
        chunkSize: Int,
        startRowIndex: Int,
        endRowIndex: Int?
    ) throws -> [[String?]]? {
        var chunk: [[String?]] = []
        chunk.reserveCapacity(chunkSize)

        while chunk.count < chunkSize {
            try Task.checkCancellation()
            if let endRowIndex, rawRowIndex >= endRowIndex {
                break
            }
            if let row = popQueuedRow() {
                let idx = rawRowIndex
                rawRowIndex += 1
                if idx < startRowIndex {
                    continue
                }
                if row.contains(where: { $0?.isEmpty == false }) {
                    chunk.append(row)
                }
                continue
            }
            if eofReached {
                break
            }
            try pumpNextIOChunk()
        }

        return chunk.isEmpty ? nil : chunk
    }

    private func popQueuedRow() -> [String?]? {
        guard queueHead < queuedRows.count else { return nil }
        let row = queuedRows[queueHead]
        queueHead += 1
        if queueHead >= 256 && queueHead * 2 >= queuedRows.count {
            queuedRows.removeFirst(queueHead)
            queueHead = 0
        }
        return row
    }

    private func pumpNextIOChunk() throws {
        guard !eofReached else { return }
        let data = try fileHandle.read(upToCount: ioChunkSize) ?? Data()
        if data.isEmpty {
            eofReached = true
            if !pendingBytes.isEmpty {
                let text = try decodeCombinedData(pendingBytes, isEOF: true)
                pendingBytes.removeAll(keepingCapacity: false)
                if !text.isEmpty {
                    feedString(text)
                }
            }
            finalizeEOF()
            return
        }

        totalBytesRead += Int64(data.count)
        var combined: Data
        if pendingBytes.isEmpty {
            combined = data
        } else {
            combined = pendingBytes
            combined.append(data)
            pendingBytes.removeAll(keepingCapacity: true)
        }

        let text = try decodeCombinedData(combined, isEOF: false)
        if !text.isEmpty {
            feedString(text)
        }
    }

    private func decodeCombinedData(_ combined: Data, isEOF: Bool) throws -> String {
        guard !combined.isEmpty else { return "" }

        var decoded: String?
        if isEOF {
            decoded = String(data: combined, encoding: encoding) ?? String(data: combined, encoding: .utf8)
        } else if encoding == .utf8 {
            let splitCount = utf8CompletePrefixLength(combined)
            if splitCount < combined.count {
                pendingBytes = Data(combined.suffix(combined.count - splitCount))
            }
            let prefix = combined.prefix(splitCount)
            decoded = prefix.isEmpty ? "" : String(data: prefix, encoding: .utf8)
        } else if encoding == .utf16 {
            let evenCount = combined.count - (combined.count % 2)
            if evenCount < combined.count {
                pendingBytes = Data(combined.suffix(combined.count - evenCount))
            }
            let prefix = combined.prefix(evenCount)
            decoded = prefix.isEmpty ? "" : String(data: prefix, encoding: .utf16)
        } else if encoding == .isoLatin1 {
            decoded = String(data: combined, encoding: .isoLatin1)
        } else {
            // GB18030 等变长多字节编码：若尾部截断了单个字符，最多回退 3 字节留待下一块拼接
            let maxTrim = min(3, combined.count - 1)
            for trim in 0...max(0, maxTrim) {
                let candidate = combined.prefix(combined.count - trim)
                if let str = String(data: candidate, encoding: encoding) {
                    if trim > 0 {
                        pendingBytes = Data(combined.suffix(trim))
                    }
                    decoded = str
                    break
                }
            }
            if decoded == nil {
                decoded = String(data: combined, encoding: .utf8)
            }
        }

        guard var text = decoded else {
            throw NSError(
                domain: "DBXImportStream",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "无法使用所选编码读取文本文件。"]
            )
        }

        if !hasStrippedBOM {
            hasStrippedBOM = true
            if text.hasPrefix("\u{FEFF}") {
                text.removeFirst()
            }
        }
        return text
    }

    private func utf8CompletePrefixLength(_ data: Data) -> Int {
        let count = data.count
        guard count > 0 else { return 0 }
        // 向前最多检查 3 个字节，定位最后一个 UTF-8 起始字节
        let maxBack = min(3, count)
        for back in 1...maxBack {
            let byte = data[data.index(data.startIndex, offsetBy: count - back)]
            if (byte & 0xC0) != 0x80 {
                // 找到起始字节
                let expectedLen: Int
                if (byte & 0x80) == 0 {
                    expectedLen = 1
                } else if (byte & 0xE0) == 0xC0 {
                    expectedLen = 2
                } else if (byte & 0xF0) == 0xE0 {
                    expectedLen = 3
                } else if (byte & 0xF8) == 0xF0 {
                    expectedLen = 4
                } else {
                    return count
                }
                return back < expectedLen ? (count - back) : count
            }
        }
        return count
    }

    private func feedString(_ text: String) {
        for ch in text {
            if pendingQuote {
                pendingQuote = false
                if let q = quoteChar, ch == q {
                    currentField.append(q)
                    continue
                } else {
                    inQuotes = false
                }
            }

            if pendingCR {
                pendingCR = false
                if ch == "\n" {
                    if recordDelimiter == .auto {
                        continue
                    } else if recordDelimiter == .crlf {
                        finishRow()
                        continue
                    }
                } else if recordDelimiter == .crlf {
                    currentField.append("\r")
                }
            }

            if inQuotes {
                if let q = quoteChar, ch == q {
                    pendingQuote = true
                } else {
                    currentField.append(ch)
                }
                continue
            }

            if let q = quoteChar, ch == q {
                if currentField.isEmpty {
                    fieldWasQuoted = true
                }
                inQuotes = true
            } else if ch == delimiterChar {
                finishField()
            } else if ch == "\r" {
                switch recordDelimiter {
                case .auto:
                    finishRow()
                    pendingCR = true
                case .cr:
                    finishRow()
                case .crlf:
                    pendingCR = true
                case .lf:
                    currentField.append(ch)
                }
            } else if ch == "\n" {
                switch recordDelimiter {
                case .auto, .lf:
                    finishRow()
                case .crlf, .cr:
                    currentField.append(ch)
                }
            } else {
                currentField.append(ch)
            }
        }
    }

    private func finishField() {
        currentRow.append((!fieldWasQuoted && currentField.isEmpty) ? nil : currentField)
        currentField = ""
        fieldWasQuoted = false
    }

    private func finishRow() {
        finishField()
        if currentRow.contains(where: { $0 != nil }) {
            queuedRows.append(currentRow)
        }
        currentRow = []
    }

    private func finalizeEOF() {
        if pendingQuote {
            inQuotes = false
            pendingQuote = false
        }
        if pendingCR {
            if recordDelimiter == .crlf {
                currentField.append("\r")
            }
            pendingCR = false
        }
        if fieldWasQuoted || !currentField.isEmpty || !currentRow.isEmpty {
            finishRow()
        }
    }
}
