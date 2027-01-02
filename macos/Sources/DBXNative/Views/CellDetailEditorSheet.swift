import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct CellDetailRequest: Identifiable {
    let id = UUID()
    let rowIndex: Int
    let colIndex: Int
    let columnName: String
    let columnType: String
    var isPostgreSQL: Bool = false
    let initialValue: String?
    let isEditable: Bool
}

private enum CellViewMode: String, CaseIterable, Identifiable {
    case text = "文本"
    case jsonTree = "JSON 树"
    case hex = "Hex 视图"
    case image = "图片预览"

    var id: String { rawValue }
}

struct CellDetailEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let request: CellDetailRequest
    var onSave: (String?) -> Void
    var onSaveExpression: ((String) -> Void)? = nil

    @State private var text: String = ""
    @State private var isNull: Bool = false
    @State private var formatNotice: String? = nil
    @State private var viewMode: CellViewMode = .text
    @State private var jsonTreeFilter: String = ""
    @State private var showTimestampPicker: Bool = false
    @State private var timestampPickerDate: Date = Date()
    @State private var cachedJSONNodes: [JSONTreeNode]? = nil
    @State private var cachedTimestampInfo: UnixTimestampInfo? = nil
    @State private var cachedBinaryPayload: BinaryPayloadInfo? = nil
    @State private var stagedBinaryExpression: String? = nil
    @State private var inspectDebounceTask: Task<Void, Never>? = nil
    @State private var showDiscardConfirm: Bool = false

    private var hasUnsavedChanges: Bool {
        guard request.isEditable else { return false }
        if stagedBinaryExpression != nil { return true }
        if request.initialValue == nil {
            return !isNull
        }
        return isNull || text != request.initialValue
    }

    private var looksLikeJSON: Bool {
        SmartValueInspector.looksLikeJSON(text)
            || request.columnType.lowercased().contains("json")
    }

    private var jsonValidationResult: (isValid: Bool, errorMessage: String?)? {
        guard !isNull && looksLikeJSON && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return SmartValueInspector.validateJSON(text)
    }

    private var parsedJSONNodes: [JSONTreeNode]? {
        isNull ? nil : cachedJSONNodes
    }

    private var timestampInfo: UnixTimestampInfo? {
        isNull ? nil : cachedTimestampInfo
    }

    private var dropdownOptions: [String]? {
        SmartValueInspector.dropdownOptions(
            forColumnType: request.columnType,
            isPostgreSQL: request.isPostgreSQL
        )
    }

    private var setOptions: [String]? {
        SmartValueInspector.setOptions(forColumnType: request.columnType)
    }

    private var isBinaryColumn: Bool {
        SmartValueInspector.isBinaryColumnType(request.columnType)
    }

    private var spatialInfo: String? {
        isNull ? nil : SmartValueInspector.detectSpatialInfo(text, columnType: request.columnType)
    }

    private var binaryPayload: BinaryPayloadInfo? {
        isNull ? nil : cachedBinaryPayload
    }

    private func refreshSmartInspectors(for currentText: String) {
        guard !isNull else {
            cachedJSONNodes = nil
            cachedTimestampInfo = nil
            cachedBinaryPayload = nil
            return
        }
        cachedBinaryPayload = SmartValueInspector.decodeBinaryPayload(currentText, columnType: request.columnType)
        cachedJSONNodes = SmartValueInspector.parseJSONTree(currentText)
        cachedTimestampInfo = SmartValueInspector.detectUnixTimestamp(
            currentText,
            columnType: request.columnType,
            columnName: request.columnName
        )
    }

    private var availableModes: [CellViewMode] {
        var modes: [CellViewMode] = [.text]
        if parsedJSONNodes != nil {
            modes.append(.jsonTree)
        }
        if let bin = binaryPayload {
            modes.append(.hex)
            if bin.isImage {
                modes.append(.image)
            }
        }
        return modes
    }

    var body: some View {
        VStack(spacing: 0) {
            // 顶部标题栏（两行清晰排版，避免窄屏时状态徽章与按钮挤压折行）
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                    Text("单元格详情 — \(request.columnName)")
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 12)

                    if !isNull && availableModes.count > 1 {
                        Picker("", selection: $viewMode) {
                            ForEach(availableModes) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .fixedSize()
                    }
                }

                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Text("第 #\(request.rowIndex + 1) 行")
                            .fixedSize()
                        if !request.columnType.isEmpty {
                            Text("· \(request.columnType)")
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        if isNull {
                            Text("· NULL")
                                .foregroundStyle(.orange)
                                .fixedSize()
                        } else if let bin = binaryPayload {
                            Text("· \(bin.detectedFormat) · \(ByteCountFormatter.string(fromByteCount: Int64(bin.data.count), countStyle: .file))")
                                .foregroundStyle(.blue)
                                .fixedSize()
                        } else {
                            Text("· \(text.count) 字符 (\(text.utf8.count) B)")
                                .fixedSize()
                        }
                        if let jsonVal = jsonValidationResult {
                            Label(
                                jsonVal.isValid ? "JSON 有效" : "JSON 语法错误",
                                systemImage: jsonVal.isValid ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                            )
                            .foregroundStyle(jsonVal.isValid ? .green : .red)
                            .fixedSize()
                            .help(jsonVal.errorMessage ?? "JSON 语法校验通过")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    Spacer(minLength: 8)

                    HStack(spacing: 6) {
                        if request.isEditable && (isBinaryColumn || binaryPayload != nil) {
                            Button {
                                loadBinaryFromFile()
                            } label: {
                                Label("从文件导入…", systemImage: "square.and.arrow.up")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize()
                            .help("从本地文件读取二进制内容并按十六进制写入 BLOB/BYTEA 字段")
                        }

                        if !isNull && viewMode == .text && looksLikeJSON {
                            Button {
                                formatJSON(pretty: true)
                            } label: {
                                Label("格式化", systemImage: "curlybraces")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize()

                            Button {
                                formatJSON(pretty: false)
                            } label: {
                                Text("压缩")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize()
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
                        .fixedSize()
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)

            // Unix 时间戳智能提示条
            if let ts = timestampInfo {
                Divider()
                HStack(spacing: 10) {
                    Image(systemName: "clock.badge.checkmark")
                        .foregroundStyle(.blue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("本地时间：\(ts.localFormatted) (\(ts.timeZoneLabel)) · \(ts.relativeText)")
                            .font(.callout.weight(.medium).monospacedDigit())
                        Text("UTC：\(ts.utcFormatted) · \(ts.isMilliseconds ? "13位毫秒级" : "10位秒级") Unix 时间戳")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if request.isEditable {
                        Button("选择时间…") {
                            timestampPickerDate = ts.date
                            showTimestampPicker.toggle()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .popover(isPresented: $showTimestampPicker, arrowEdge: .bottom) {
                            VStack(spacing: 10) {
                                DatePicker(
                                    "选择本地时间",
                                    selection: $timestampPickerDate,
                                    displayedComponents: [.date, .hourAndMinute]
                                )
                                .datePickerStyle(.graphical)
                                .labelsHidden()
                                HStack {
                                    Button("当前时间") {
                                        timestampPickerDate = Date()
                                    }
                                    .controlSize(.small)
                                    Spacer()
                                    Button("填入时间戳") {
                                        let sec = timestampPickerDate.timeIntervalSince1970
                                        let newVal = ts.isMilliseconds ? Int64(sec * 1000.0) : Int64(sec)
                                        text = String(newVal)
                                        showTimestampPicker = false
                                        formatNotice = "已更新为 \(ts.isMilliseconds ? "13位毫秒" : "10位秒")时间戳"
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }
                            }
                            .padding(12)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.blue.opacity(0.07))
            }

            // ENUM / BOOLEAN 快捷选择器
            if let options = dropdownOptions, !isNull {
                Divider()
                HStack(spacing: 10) {
                    Label("枚举 / 布尔快捷选择", systemImage: "checklist")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    if options.count <= 4 {
                        Picker("", selection: $text) {
                            ForEach(options, id: \.self) { opt in
                                Text(opt).tag(opt)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 320)
                        .disabled(!request.isEditable)
                    } else {
                        Picker("", selection: $text) {
                            ForEach(options, id: \.self) { opt in
                                Text(opt).tag(opt)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 260)
                        .disabled(!request.isEditable)
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.bar.opacity(0.5))
            }

            // MySQL SET(...) 多选选择器（即便当前为 NULL 也展示，点选任意芯片自动取消 NULL）
            if let options = setOptions {
                let selectedSet: Set<String> = isNull ? [] : Set(
                    text.split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                )
                Divider()
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Label("SET 多选", systemImage: "checklist.checked")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        ForEach(options, id: \.self) { opt in
                            let isSelected = selectedSet.contains(opt)
                            Button {
                                guard request.isEditable else { return }
                                var next = selectedSet
                                if isSelected {
                                    next.remove(opt)
                                } else {
                                    next.insert(opt)
                                }
                                isNull = false
                                text = options.filter { next.contains($0) }.joined(separator: ",")
                                stagedBinaryExpression = nil
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                                        .font(.caption2)
                                    Text(opt)
                                        .font(.caption)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(
                                    isSelected ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.08),
                                    in: Capsule()
                                )
                                .foregroundStyle(isSelected ? Color.accentColor : .primary)
                            }
                            .buttonStyle(.plain)
                            .disabled(!request.isEditable)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .background(.bar.opacity(0.5))
            }

            // WKT / EWKB 空间数据提示条与 2D 矢量预览
            if let spatial = spatialInfo {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: "map.fill")
                            .foregroundStyle(.teal)
                        Text("空间几何数据：\(spatial)")
                            .font(.caption.weight(.medium))
                        Spacer()
                        Button("复制几何文本") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                            formatNotice = "已复制空间数据"
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    if let wktPreview = WKTGeometryPreview(wkt: text) {
                        wktPreview
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color.teal.opacity(0.07))
            }

            Divider()

            // 主内容区
            if isNull {
                ContentUnavailableView(
                    "NULL 值",
                    systemImage: "circle.slash",
                    description: Text(request.isEditable ? "取消勾选下方“设为 NULL”即可编辑非空内容。" : "当前单元格值为 NULL。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                switch viewMode {
                case .text:
                    TextEditor(text: $text)
                        .font(.system(size: 12.5, design: .monospaced))
                        .autocorrectionDisabled(true)
                        .scrollContentBackground(.hidden)
                        .padding(10)
                        .background(Color(nsColor: .textBackgroundColor))
                        .disabled(!request.isEditable)

                case .jsonTree:
                    jsonTreeContentView

                case .hex:
                    hexContentView

                case .image:
                    imagePreviewContentView
                }
            }

            Divider()

            // 底部操作栏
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
                    if hasUnsavedChanges {
                        showDiscardConfirm = true
                    } else {
                        dismiss()
                    }
                }
                .keyboardShortcut(.cancelAction)

                if request.isEditable {
                    Button("应用修改 (⌘↩)") {
                        if !isNull, let expr = stagedBinaryExpression, let onSaveExpression {
                            onSaveExpression(expr)
                        } else {
                            onSave(isNull ? nil : text)
                        }
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 600, idealWidth: 700, minHeight: 420, idealHeight: 520)
        .interactiveDismissDisabled(hasUnsavedChanges)
        .alert("放弃未应用的修改？", isPresented: $showDiscardConfirm) {
            Button("继续编辑", role: .cancel) {}
            Button("放弃并关闭", role: .destructive) {
                dismiss()
            }
        } message: {
            Text("当前单元格内容已修改但尚未应用到表格，关闭窗口将丢失本次编辑。")
        }
        .onAppear {
            if let val = request.initialValue {
                isNull = false
                text = val
                refreshSmartInspectors(for: val)
                if let bin = cachedBinaryPayload {
                    viewMode = bin.isImage ? .image : .hex
                } else if cachedJSONNodes != nil {
                    viewMode = .jsonTree
                } else {
                    viewMode = .text
                }
            } else {
                isNull = true
                text = ""
                refreshSmartInspectors(for: "")
                viewMode = .text
            }
        }
        .onChange(of: text) { _, newValue in
            inspectDebounceTask?.cancel()
            inspectDebounceTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
                refreshSmartInspectors(for: newValue)
            }
        }
        .onChange(of: isNull) { _, _ in
            inspectDebounceTask?.cancel()
            refreshSmartInspectors(for: text)
        }
        .onDisappear {
            inspectDebounceTask?.cancel()
            inspectDebounceTask = nil
        }
    }

    // MARK: - JSON 树形视图

    @ViewBuilder
    private var jsonTreeContentView: some View {
        if let nodes = parsedJSONNodes {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("搜索键名或值…", text: $jsonTreeFilter)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !jsonTreeFilter.isEmpty {
                        Button {
                            jsonTreeFilter = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                    Text("右键或点击右侧按钮可复制 JSONPath / 值")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.bar.opacity(0.5))

                Divider()

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filteredJSONNodes(nodes)) { node in
                            JSONTreeRowView(node: node, depth: 0) { copiedText, label in
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(copiedText, forType: .string)
                                formatNotice = "已复制\(label)"
                            }
                        }
                    }
                    .padding(10)
                }
                .background(Color(nsColor: .textBackgroundColor))
            }
        } else {
            ContentUnavailableView(
                "JSON 解析失败",
                systemImage: "exclamationmark.triangle",
                description: Text("请切换回「文本」模式修正 JSON 语法。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func filteredJSONNodes(_ nodes: [JSONTreeNode]) -> [JSONTreeNode] {
        let kw = jsonTreeFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !kw.isEmpty else { return nodes }
        func matches(_ node: JSONTreeNode) -> Bool {
            if node.key.lowercased().contains(kw) || node.rawJSONValue.lowercased().contains(kw) {
                return true
            }
            return node.children?.contains(where: matches) ?? false
        }
        return nodes.filter(matches)
    }

    // MARK: - Hex 视图

    @ViewBuilder
    private var hexContentView: some View {
        if let bin = binaryPayload {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Text("格式：\(bin.detectedFormat)")
                        .font(.caption.weight(.semibold))
                    Text("总大小：\(bin.data.count) 字节 (\(ByteCountFormatter.string(fromByteCount: Int64(bin.data.count), countStyle: .file)))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        saveBinaryData(bin.data, suggestedExtension: extensionForFormat(bin.detectedFormat))
                    } label: {
                        Label("导出二进制文件…", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.bar.opacity(0.5))

                Divider()

                ScrollView([.vertical, .horizontal]) {
                    Text(bin.hexDumpPreview)
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .background(Color(nsColor: .textBackgroundColor))
            }
        }
    }

    // MARK: - 图片预览视图

    @ViewBuilder
    private var imagePreviewContentView: some View {
        if let bin = binaryPayload, let nsImage = NSImage(data: bin.data) {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Text("\(bin.detectedFormat) 图片")
                        .font(.caption.weight(.semibold))
                    Text("\(Int(nsImage.size.width)) × \(Int(nsImage.size.height)) px")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text("· \(ByteCountFormatter.string(fromByteCount: Int64(bin.data.count), countStyle: .file))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.writeObjects([nsImage])
                        formatNotice = "图片已复制到剪贴板"
                    } label: {
                        Label("复制图片", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        saveBinaryData(bin.data, suggestedExtension: extensionForFormat(bin.detectedFormat))
                    } label: {
                        Label("保存图片…", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.bar.opacity(0.5))

                Divider()

                ScrollView([.vertical, .horizontal]) {
                    Image(nsImage: nsImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: 620, maxHeight: 360)
                        .padding(16)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(Color(nsColor: .underPageBackgroundColor))
            }
        } else {
            ContentUnavailableView(
                "无法解码为图片",
                systemImage: "photo.badge.exclamationmark",
                description: Text("请切换到「Hex 视图」查看原始字节。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func loadBinaryFromFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "载入二进制文件"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            if data.count > 16 * 1024 * 1024 {
                formatNotice = "文件超过 16 MB 限制，请使用 SQL 导入"
                return
            }
            let hex = data.map { String(format: "%02x", $0) }.joined()
            isNull = false
            if request.isPostgreSQL {
                text = "\\x\(hex)"
                stagedBinaryExpression = "decode('\(hex)', 'hex')"
            } else {
                text = "0x\(hex)"
                stagedBinaryExpression = "X'\(hex)'"
            }
            refreshSmartInspectors(for: text)
            if let bin = cachedBinaryPayload {
                viewMode = bin.isImage ? .image : .hex
            }
            formatNotice = "已载入 \(url.lastPathComponent)（\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))），点击「应用修改」将按十六进制表达式写入"
        } catch {
            formatNotice = "读取文件失败：\(error.localizedDescription)"
        }
    }

    private func saveBinaryData(_ data: Data, suggestedExtension: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(request.columnName)-row\(request.rowIndex + 1).\(suggestedExtension)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url, options: .atomic)
            formatNotice = "已保存到 \(url.lastPathComponent)"
        } catch {
            formatNotice = "保存失败：\(error.localizedDescription)"
        }
    }

    private func extensionForFormat(_ fmt: String) -> String {
        switch fmt.uppercased() {
        case "PNG": "png"
        case "JPEG": "jpg"
        case "GIF": "gif"
        case "WEBP": "webp"
        case "BMP": "bmp"
        case "TIFF": "tiff"
        case "PDF": "pdf"
        case "GZIP": "gz"
        case "ZIP": "zip"
        default: "bin"
        }
    }

    private func prettyJSONIfValid(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (trimmed.hasPrefix("{") && trimmed.hasSuffix("}"))
                || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")),
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let formatted = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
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
        let opts: JSONSerialization.WritingOptions = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.withoutEscapingSlashes]
        if let encoded = try? JSONSerialization.data(withJSONObject: obj, options: opts),
           let str = String(data: encoded, encoding: .utf8) {
            text = str
            formatNotice = pretty ? "已格式化 JSON" : "已压缩 JSON"
        }
    }
}

// MARK: - 可复用 JSON 折叠树行组件

struct JSONTreeRowView: View {
    let node: JSONTreeNode
    let depth: Int
    var onCopy: (String, String) -> Void

    @State private var isExpanded: Bool = true

    init(node: JSONTreeNode, depth: Int, onCopy: @escaping (String, String) -> Void) {
        self.node = node
        self.depth = depth
        self.onCopy = onCopy
        _isExpanded = State(initialValue: depth < 2)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                if node.isContainer {
                    Button {
                        withAnimation(.easeInOut(duration: 0.12)) {
                            isExpanded.toggle()
                        }
                    } label: {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 12)
                    }
                    .buttonStyle(.plain)
                } else {
                    Spacer().frame(width: 12)
                }

                Text(node.key)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.purple)

                Text(":")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)

                valueView

                Spacer(minLength: 8)

                Button {
                    onCopy(node.rawJSONValue, "节点值")
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("复制值")
            }
            .padding(.leading, CGFloat(depth) * 14)
            .padding(.vertical, 1.5)
            .contextMenu {
                Button("复制值") {
                    onCopy(node.rawJSONValue, "节点值")
                }
                Button("复制 JSONPath (\(node.path))") {
                    onCopy(node.path, "JSONPath")
                }
            }

            if isExpanded, let children = node.children {
                ForEach(children) { child in
                    JSONTreeRowView(node: child, depth: depth + 1, onCopy: onCopy)
                }
            }
        }
    }

    @ViewBuilder
    private var valueView: some View {
        switch node.kind {
        case .object(let count):
            Text("{ \(count) 个键 }")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
        case .array(let count):
            Text("[ \(count) 项 ]")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
        case .string(let s):
            Text("\"\(s)\"")
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.green)
                .lineLimit(2)
                .textSelection(.enabled)
        case .number(let n):
            Text(n)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.blue)
                .textSelection(.enabled)
        case .bool(let b):
            Text(b ? "true" : "false")
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.orange)
        case .null:
            Text("null")
                .font(.system(size: 11.5, design: .monospaced).italic())
                .foregroundStyle(.tertiary)
        }
    }
}

/// 轻量级 WKT 空间几何 2D 矢量预览（支持 POINT / LINESTRING / POLYGON / MULTI*，可选 SRID 前缀）
private struct WKTGeometryPreview: View {
    let rings: [[CGPoint]]
    let isPolygon: Bool
    let isPoint: Bool
    let minX: Double
    let maxX: Double
    let minY: Double
    let maxY: Double
    let vertexCount: Int

    init?(wkt raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let semiIdx = text.firstIndex(of: ";"), text[..<semiIdx].uppercased().contains("SRID") {
            text = String(text[text.index(after: semiIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let upper = text.uppercased()
        let isPoly = upper.hasPrefix("POLYGON") || upper.hasPrefix("MULTIPOLYGON")
        let isPt = upper.hasPrefix("POINT") || upper.hasPrefix("MULTIPOINT")
        let isLine = upper.hasPrefix("LINESTRING") || upper.hasPrefix("MULTILINESTRING")
        guard isPoly || isPt || isLine else { return nil }

        // Extract innermost parenthesized coordinate groups "(x1 y1, x2 y2, ...)"
        guard let regex = try? NSRegularExpression(pattern: #"\(([^()]+)\)"#) else { return nil }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        var parsedRings: [[CGPoint]] = []
        var totalVerts = 0
        var loX = Double.greatestFiniteMagnitude
        var hiX = -Double.greatestFiniteMagnitude
        var loY = Double.greatestFiniteMagnitude
        var hiY = -Double.greatestFiniteMagnitude

        for match in matches {
            guard match.numberOfRanges >= 2 else { continue }
            let group = nsText.substring(with: match.range(at: 1))
            var pts: [CGPoint] = []
            for pairStr in group.split(separator: ",") {
                let nums = pairStr.split(whereSeparator: { $0.isWhitespace })
                if nums.count >= 2, let x = Double(nums[0]), let y = Double(nums[1]), x.isFinite, y.isFinite {
                    pts.append(CGPoint(x: x, y: y))
                    loX = min(loX, x); hiX = max(hiX, x)
                    loY = min(loY, y); hiY = max(hiY, y)
                }
            }
            if !pts.isEmpty {
                totalVerts += pts.count
                parsedRings.append(pts)
            }
        }
        guard !parsedRings.isEmpty, loX.isFinite, hiX.isFinite else { return nil }
        self.rings = parsedRings
        self.isPolygon = isPoly
        self.isPoint = isPt
        self.minX = loX
        self.maxX = hiX
        self.minY = loY
        self.maxY = hiY
        self.vertexCount = totalVerts
    }

    var body: some View {
        HStack(spacing: 10) {
            Canvas { ctx, size in
                let pad: CGFloat = 12
                let drawW = max(1, size.width - pad * 2)
                let drawH = max(1, size.height - pad * 2)
                let spanX = maxX - minX
                let spanY = maxY - minY

                func project(_ pt: CGPoint) -> CGPoint {
                    let nx: CGFloat = spanX > 1e-12 ? CGFloat((Double(pt.x) - minX) / spanX) : 0.5
                    let ny: CGFloat = spanY > 1e-12 ? CGFloat((Double(pt.y) - minY) / spanY) : 0.5
                    return CGPoint(x: pad + nx * drawW, y: size.height - pad - ny * drawH)
                }

                for ring in rings {
                    if isPoint || ring.count == 1 {
                        for pt in ring {
                            let p = project(pt)
                            let dot = Path(ellipseIn: CGRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7))
                            ctx.fill(dot, with: .color(.teal))
                        }
                    } else {
                        var path = Path()
                        for (idx, pt) in ring.enumerated() {
                            let p = project(pt)
                            if idx == 0 {
                                path.move(to: p)
                            } else {
                                path.addLine(to: p)
                            }
                        }
                        if isPolygon {
                            path.closeSubpath()
                            ctx.fill(path, with: .color(.teal.opacity(0.22)))
                        }
                        ctx.stroke(path, with: .color(.teal), lineWidth: 1.5)
                    }
                }
            }
            .frame(width: 150, height: 76)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.teal.opacity(0.3), lineWidth: 0.75))

            VStack(alignment: .leading, spacing: 3) {
                Text("顶点数：\(vertexCount)（\(rings.count) 组坐标）")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.primary)
                Text(String(format: "X: [%.4f, %.4f]", minX, maxX))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                Text(String(format: "Y: [%.4f, %.4f]", minY, maxY))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

