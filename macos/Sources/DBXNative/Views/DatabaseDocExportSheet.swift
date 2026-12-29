import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DatabaseDocTarget: Identifiable, Hashable {
    let id = UUID()
    let connectionID: String
    let database: String
    let schema: String?
}

enum DatabaseDocFormat: String, CaseIterable, Identifiable, Sendable {
    case markdown = "Markdown (.md)"
    case html = "独立网页 (.html)"

    var id: String { rawValue }

    var fileExtension: String {
        switch self {
        case .markdown: "md"
        case .html: "html"
        }
    }

    var contentType: UTType {
        switch self {
        case .markdown: UTType(filenameExtension: "md") ?? .plainText
        case .html: .html
        }
    }
}

struct DatabaseDocTableSnapshot: Sendable {
    let name: String
    let engine: String?
    let rowCount: Int64?
    let collation: String?
    let comment: String?
    let columns: [ColumnMetadata]
    let indexes: [IndexMetadata]
    let foreignKeys: [ForeignKeyMetadata]
    let ddl: String?
}

enum DatabaseDocRenderer {
    static func renderMarkdown(
        connectionName: String,
        engineName: String,
        database: String,
        schema: String?,
        tables: [DatabaseDocTableSnapshot],
        includeIndexes: Bool,
        includeDDL: Bool
    ) -> String {
        let nowStr = ISO8601DateFormatter().string(from: Date())
        let scopeTitle = (schema?.isEmpty == false) ? "\(database).\(schema!)" : database

        var lines: [String] = []
        lines.append("# 数据库结构文档：\(scopeTitle)")
        lines.append("")
        lines.append("- **连接名称**：\(connectionName)（\(engineName)）")
        lines.append("- **数据库**：`\(database)`")
        if let schema, !schema.isEmpty {
            lines.append("- **Schema**：`\(schema)`")
        }
        lines.append("- **包含表数量**：\(tables.count)")
        lines.append("- **生成时间**：\(nowStr)")
        lines.append("")

        // 1. 表目录总览
        lines.append("## 表目录总览")
        lines.append("")
        lines.append("| # | 表名 | 引擎 | 预估行数 | 排序规则 | 注释 |")
        lines.append("| ---: | --- | --- | ---: | --- | --- |")
        for (idx, t) in tables.enumerated() {
            let anchor = markdownAnchor("\(idx + 1). \(t.name)")
            let eng = escMD(t.engine ?? "—")
            let rows = t.rowCount.map { "\($0)" } ?? "—"
            let coll = escMD(t.collation ?? "—")
            let comment = escMD(t.comment ?? "")
            lines.append("| \(idx + 1) | [`\(escMD(t.name))`](#\(anchor)) | \(eng) | \(rows) | \(coll) | \(comment) |")
        }
        lines.append("")

        // 1.5 内嵌 Mermaid ERD（存在外键或表数 <= 30 时自动生成）
        let allFKs = tables.flatMap { t in t.foreignKeys.map { (table: t.name, fk: $0) } }
        if !allFKs.isEmpty || tables.count <= 30 {
            let safeID: (String) -> String = { raw in
                let cleaned = raw.map { ($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_")) ? $0 : "_" }
                return String(cleaned)
            }
            lines.append("## 实体关系图 (Mermaid ERD)")
            lines.append("")
            lines.append("```mermaid")
            lines.append("erDiagram")
            for t in tables {
                lines.append("    \(safeID(t.name)) {")
                for col in t.columns.prefix(20) {
                    let typ = safeID(col.dataType.split(separator: "(").first.map(String.init) ?? col.dataType)
                    let pkFlag = col.isPrimaryKey ? " PK" : ""
                    lines.append("        \(typ.isEmpty ? "string" : typ) \(safeID(col.name))\(pkFlag)")
                }
                lines.append("    }")
            }
            for item in allFKs {
                let label = "\(item.fk.columns.joined(separator: ",")) -> \(item.fk.referencedColumns.joined(separator: ","))"
                lines.append("    \(safeID(item.table)) }o--|| \(safeID(item.fk.referencedTable)) : \"\(label)\"")
            }
            lines.append("```")
            lines.append("")
        }

        // 2. 逐表详细定义
        for (idx, t) in tables.enumerated() {
            lines.append("---")
            lines.append("")
            lines.append("## \(idx + 1). \(t.name)")
            lines.append("")
            if let comment = t.comment, !comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines.append("> \(comment)")
                lines.append("")
            }
            var metaParts: [String] = []
            if let eng = t.engine, !eng.isEmpty { metaParts.append("引擎：`\(eng)`") }
            if let rows = t.rowCount { metaParts.append("预估行数：`\(rows)`") }
            if let coll = t.collation, !coll.isEmpty { metaParts.append("排序规则：`\(coll)`") }
            if !metaParts.isEmpty {
                lines.append(metaParts.joined(separator: " · "))
                lines.append("")
            }

            lines.append("### 字段结构")
            lines.append("")
            lines.append("| # | 字段名 | 数据类型 | 主键 | 允许空 | 默认值 | 扩展 | 注释 |")
            lines.append("| ---: | --- | --- | :---: | :---: | --- | --- | --- |")
            for (cIdx, col) in t.columns.enumerated() {
                let pk = col.isPrimaryKey ? "PK" : ""
                let nullable = col.isNullable ? "YES" : "NO"
                let defVal = col.columnDefault.map { "`\(escMD($0))`" } ?? "—"
                let extra = escMD(col.extra ?? "")
                let comment = escMD(col.comment ?? "")
                lines.append("| \(cIdx + 1) | `\(escMD(col.name))` | `\(escMD(col.dataType))` | \(pk) | \(nullable) | \(defVal) | \(extra) | \(comment) |")
            }
            lines.append("")

            if !t.foreignKeys.isEmpty {
                lines.append("### 外键关系")
                lines.append("")
                lines.append("| 约束名 | 本表列 | 引用表 | 引用列 | ON DELETE | ON UPDATE |")
                lines.append("| --- | --- | --- | --- | --- | --- |")
                for fk in t.foreignKeys {
                    let refTable = (fk.referencedSchema?.isEmpty == false) ? "\(fk.referencedSchema!).\(fk.referencedTable)" : fk.referencedTable
                    lines.append("| `\(escMD(fk.name))` | `\(escMD(fk.columns.joined(separator: ", ")))` | `\(escMD(refTable))` | `\(escMD(fk.referencedColumns.joined(separator: ", ")))` | \(escMD(fk.onDelete)) | \(escMD(fk.onUpdate)) |")
                }
                lines.append("")
            }

            if includeIndexes && !t.indexes.isEmpty {
                lines.append("### 索引信息")
                lines.append("")
                lines.append("| 索引名 | 类型 | 唯一性 | 包含列 |")
                lines.append("| --- | --- | :---: | --- |")
                for ix in t.indexes {
                    let uniq = ix.isPrimary ? "PRIMARY" : (ix.isUnique ? "UNIQUE" : "INDEX")
                    let cols = ix.columns.map { "`\(escMD($0))`" }.joined(separator: ", ")
                    lines.append("| `\(escMD(ix.name))` | \(escMD(ix.indexType ?? "")) | \(uniq) | \(cols) |")
                }
                lines.append("")
            }

            if includeDDL, let ddl = t.ddl?.trimmingCharacters(in: .whitespacesAndNewlines), !ddl.isEmpty {
                lines.append("### 建表 DDL")
                lines.append("")
                lines.append("```sql")
                lines.append(ddl)
                lines.append("```")
                lines.append("")
            }
        }

        return lines.joined(separator: "\n")
    }

    static func renderHTML(
        connectionName: String,
        engineName: String,
        database: String,
        schema: String?,
        tables: [DatabaseDocTableSnapshot],
        includeIndexes: Bool,
        includeDDL: Bool
    ) -> String {
        let nowStr = ISO8601DateFormatter().string(from: Date())
        let scopeTitle = (schema?.isEmpty == false) ? "\(database).\(schema!)" : database

        var navItems = ""
        var summaryRows = ""
        var tableSections = ""

        for (idx, t) in tables.enumerated() {
            let anchor = "tbl-\(idx)"
            let safeName = escHTML(t.name)
            let safeComment = escHTML(t.comment ?? "")
            navItems += """
            <a class="nav-item" href="#\(anchor)" data-name="\(safeName.lowercased()) \(safeComment.lowercased())">
              <span class="nav-name">\(safeName)</span>
              \(safeComment.isEmpty ? "" : "<span class=\"nav-comment\">\(safeComment)</span>")
            </a>\n
            """

            summaryRows += """
            <tr>
              <td class="num">\(idx + 1)</td>
              <td><a href="#\(anchor)"><code>\(safeName)</code></a></td>
              <td>\(escHTML(t.engine ?? "—"))</td>
              <td class="num">\(t.rowCount.map { "\($0)" } ?? "—")</td>
              <td>\(escHTML(t.collation ?? "—"))</td>
              <td>\(safeComment)</td>
            </tr>\n
            """

            var colRows = ""
            for (cIdx, col) in t.columns.enumerated() {
                let pkBadge = col.isPrimaryKey ? "<span class=\"badge pk\">PK</span>" : ""
                let nullBadge = col.isNullable
                    ? "<span class=\"badge muted\">NULL</span>"
                    : "<span class=\"badge warn\">NOT NULL</span>"
                let defVal = col.columnDefault.map { "<code>\(escHTML($0))</code>" } ?? "<span class=\"muted\">—</span>"
                colRows += """
                <tr>
                  <td class="num">\(cIdx + 1)</td>
                  <td><code>\(escHTML(col.name))</code> \(pkBadge)</td>
                  <td><code>\(escHTML(col.dataType))</code></td>
                  <td>\(nullBadge)</td>
                  <td>\(defVal)</td>
                  <td>\(escHTML(col.extra ?? ""))</td>
                  <td>\(escHTML(col.comment ?? ""))</td>
                </tr>\n
                """
            }

            var indexBlock = ""
            if includeIndexes && !t.indexes.isEmpty {
                var ixRows = ""
                for ix in t.indexes {
                    let badge: String
                    if ix.isPrimary {
                        badge = "<span class=\"badge pk\">PRIMARY</span>"
                    } else if ix.isUnique {
                        badge = "<span class=\"badge uniq\">UNIQUE</span>"
                    } else {
                        badge = "<span class=\"badge muted\">INDEX</span>"
                    }
                    let cols = ix.columns.map { "<code>\(escHTML($0))</code>" }.joined(separator: ", ")
                    ixRows += """
                    <tr>
                      <td><code>\(escHTML(ix.name))</code></td>
                      <td>\(escHTML(ix.indexType ?? ""))</td>
                      <td>\(badge)</td>
                      <td>\(cols)</td>
                    </tr>\n
                    """
                }
                indexBlock = """
                <h3>索引信息</h3>
                <table>
                  <thead><tr><th>索引名</th><th>类型</th><th>唯一性</th><th>包含列</th></tr></thead>
                  <tbody>\(ixRows)</tbody>
                </table>
                """
            }

            var ddlBlock = ""
            if includeDDL, let ddl = t.ddl?.trimmingCharacters(in: .whitespacesAndNewlines), !ddl.isEmpty {
                ddlBlock = """
                <h3>建表 DDL</h3>
                <pre><code>\(escHTML(ddl))</code></pre>
                """
            }

            var metaBadges = ""
            if let eng = t.engine, !eng.isEmpty { metaBadges += "<span class=\"meta-pill\">引擎: \(escHTML(eng))</span>" }
            if let rows = t.rowCount { metaBadges += "<span class=\"meta-pill\">预估行数: \(rows)</span>" }
            if let coll = t.collation, !coll.isEmpty { metaBadges += "<span class=\"meta-pill\">\(escHTML(coll))</span>" }

            tableSections += """
            <section class="table-card" id="\(anchor)">
              <div class="table-card-header">
                <h2>\(idx + 1). \(safeName)</h2>
                <div class="meta-pills">\(metaBadges)</div>
              </div>
              \(safeComment.isEmpty ? "" : "<p class=\"table-comment\">\(safeComment)</p>")
              <h3>字段结构（\(t.columns.count) 列）</h3>
              <table>
                <thead>
                  <tr><th class="num">#</th><th>字段名</th><th>数据类型</th><th>空值</th><th>默认值</th><th>扩展</th><th>注释</th></tr>
                </thead>
                <tbody>\(colRows)</tbody>
              </table>
              \(indexBlock)
              \(ddlBlock)
            </section>\n
            """
        }

        return """
        <!DOCTYPE html>
        <html lang="zh-CN">
        <head>
          <meta charset="UTF-8" />
          <meta name="viewport" content="width=device-width, initial-scale=1.0" />
          <title>数据库结构文档 - \(escHTML(scopeTitle))</title>
          <style>
            :root {
              --bg: #f8f9fb; --card: #ffffff; --sidebar: #f1f3f7; --border: #e2e6ee;
              --text: #1c2430; --muted: #647084; --accent: #2563eb;
              --code-bg: #eef2f8; --pk-bg: #dbeafe; --pk-fg: #1d4ed8;
              --uniq-bg: #ede9fe; --uniq-fg: #6d28d9; --warn-bg: #fef3c7; --warn-fg: #b45309;
            }
            @media (prefers-color-scheme: dark) {
              :root {
                --bg: #11151c; --card: #181e27; --sidebar: #141922; --border: #273142;
                --text: #e6edf7; --muted: #94a3b8; --accent: #60a5fa;
                --code-bg: #222b38; --pk-bg: #1e3a8a; --pk-fg: #93c5fd;
                --uniq-bg: #4c1d95; --uniq-fg: #c4b5fd; --warn-bg: #78350f; --warn-fg: #fcd34d;
              }
            }
            * { box-sizing: border-box; }
            body { margin: 0; font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif; background: var(--bg); color: var(--text); display: flex; min-height: 100vh; }
            aside { width: 270px; flex-shrink: 0; background: var(--sidebar); border-right: 1px solid var(--border); position: sticky; top: 0; height: 100vh; display: flex; flex-direction: column; }
            .aside-head { padding: 16px; border-bottom: 1px solid var(--border); }
            .aside-head h1 { margin: 0 0 6px; font-size: 15px; }
            .aside-head .sub { font-size: 12px; color: var(--muted); }
            .aside-search { width: 100%; margin-top: 10px; padding: 6px 10px; border-radius: 6px; border: 1px solid var(--border); background: var(--card); color: var(--text); font-size: 12.5px; }
            nav { overflow-y: auto; padding: 8px; flex: 1; }
            .nav-item { display: block; padding: 6px 10px; border-radius: 6px; text-decoration: none; color: var(--text); font-size: 12.5px; margin-bottom: 2px; }
            .nav-item:hover { background: var(--code-bg); }
            .nav-name { display: block; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-weight: 500; word-break: break-all; }
            .nav-comment { display: block; font-size: 11px; color: var(--muted); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
            main { flex: 1; padding: 28px 36px; max-width: 1180px; }
            .hero { margin-bottom: 24px; }
            .hero h1 { margin: 0 0 8px; font-size: 24px; }
            .hero-meta { display: flex; flex-wrap: wrap; gap: 12px; font-size: 12.5px; color: var(--muted); }
            .table-card { background: var(--card); border: 1px solid var(--border); border-radius: 10px; padding: 18px 20px; margin-bottom: 20px; }
            .table-card-header { display: flex; align-items: center; justify-content: space-between; flex-wrap: wrap; gap: 8px; margin-bottom: 6px; }
            .table-card h2 { margin: 0; font-size: 17px; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
            .table-card h3 { margin: 16px 0 8px; font-size: 13px; color: var(--muted); text-transform: uppercase; letter-spacing: 0.03em; }
            .table-comment { margin: 4px 0 12px; color: var(--muted); font-size: 13px; }
            .meta-pills { display: flex; gap: 6px; flex-wrap: wrap; }
            .meta-pill { font-size: 11px; padding: 2px 8px; border-radius: 999px; background: var(--code-bg); color: var(--muted); }
            table { width: 100%; border-collapse: collapse; font-size: 12.5px; }
            th, td { text-align: left; padding: 7px 10px; border-bottom: 1px solid var(--border); vertical-align: top; }
            th { background: var(--sidebar); font-weight: 600; font-size: 12px; color: var(--muted); }
            td.num, th.num { text-align: right; font-variant-numeric: tabular-nums; width: 44px; color: var(--muted); }
            code { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12px; background: var(--code-bg); padding: 1px 5px; border-radius: 4px; }
            pre { background: var(--code-bg); padding: 12px 14px; border-radius: 8px; overflow-x: auto; font-size: 12px; line-height: 1.5; }
            pre code { background: none; padding: 0; }
            .badge { display: inline-block; font-size: 10px; font-weight: 600; padding: 1px 6px; border-radius: 4px; }
            .badge.pk { background: var(--pk-bg); color: var(--pk-fg); }
            .badge.uniq { background: var(--uniq-bg); color: var(--uniq-fg); }
            .badge.warn { background: var(--warn-bg); color: var(--warn-fg); }
            .badge.muted { background: var(--code-bg); color: var(--muted); }
            .muted { color: var(--muted); }
            a { color: var(--accent); text-decoration: none; }
            @media print {
              aside { display: none; }
              main { max-width: none; padding: 0; }
              .table-card { break-inside: avoid; border: 1px solid #ccc; }
            }
          </style>
        </head>
        <body>
          <aside>
            <div class="aside-head">
              <h1>\(escHTML(scopeTitle))</h1>
              <div class="sub">\(escHTML(connectionName)) · \(tables.count) 张表</div>
              <input class="aside-search" id="tableSearch" type="search" placeholder="搜索表名或注释…" />
            </div>
            <nav id="tableNav">
              <a class="nav-item" href="#overview" data-name="overview 总览"><span class="nav-name">📋 表目录总览</span></a>
              \(navItems)
            </nav>
          </aside>
          <main>
            <div class="hero" id="overview">
              <h1>数据库结构文档：\(escHTML(scopeTitle))</h1>
              <div class="hero-meta">
                <span>连接：\(escHTML(connectionName))（\(escHTML(engineName))）</span>
                <span>表数量：\(tables.count)</span>
                <span>生成时间：\(escHTML(nowStr))</span>
              </div>
            </div>
            <section class="table-card">
              <h2>表目录总览</h2>
              <table>
                <thead><tr><th class="num">#</th><th>表名</th><th>引擎</th><th class="num">预估行数</th><th>排序规则</th><th>注释</th></tr></thead>
                <tbody>\(summaryRows)</tbody>
              </table>
            </section>
            \(tableSections)
          </main>
          <script>
            document.getElementById('tableSearch').addEventListener('input', function(e) {
              const q = e.target.value.trim().toLowerCase();
              document.querySelectorAll('#tableNav .nav-item').forEach(function(el) {
                const text = el.getAttribute('data-name') || '';
                el.style.display = (!q || text.includes(q)) ? 'block' : 'none';
              });
            });
          </script>
        </body>
        </html>
        """
    }

    private static func escMD(_ text: String) -> String {
        text.replacingOccurrences(of: "|", with: "\\|")
            .replacingOccurrences(of: "`", with: "\\`")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    private static func markdownAnchor(_ heading: String) -> String {
        var out = ""
        out.reserveCapacity(heading.count)
        for ch in heading.lowercased() {
            if ch == " " {
                out.append("-")
            } else if ch == "-" || ch == "_" || ch.isLetter || ch.isNumber {
                out.append(ch)
            }
        }
        return out
    }

    private static func escHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

struct DatabaseDocExportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: AppState
    let target: DatabaseDocTarget

    @State private var allTables: [DatabaseObjectItem] = []
    @State private var selectedTableNames: Set<String> = []
    @State private var searchText: String = ""
    @State private var format: DatabaseDocFormat = .markdown
    @State private var includeIndexes: Bool = true
    @State private var includeDDL: Bool = false
    @State private var openAfterExport: Bool = true

    @State private var isLoadingTables: Bool = false
    @State private var isExporting: Bool = false
    @State private var progressCurrent: Int = 0
    @State private var progressTotal: Int = 0
    @State private var progressLabel: String = ""
    @State private var errorText: String? = nil
    @State private var exportTask: Task<Void, Never>? = nil

    private var connectionProfile: ConnectionProfile? {
        appState.profile(for: target.connectionID)
    }

    private var filteredTables: [DatabaseObjectItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return allTables }
        return allTables.filter {
            $0.name.localizedCaseInsensitiveContains(q)
                || ($0.comment?.localizedCaseInsensitiveContains(q) == true)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "doc.richtext.fill")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("自动生成数据库文档")
                        .font(.headline)
                    let scope = (target.schema?.isEmpty == false) ? "\(target.database).\(target.schema!)" : target.database
                    Text("\(connectionProfile?.name ?? "连接") / \(scope)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(.bar)

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                // 格式与选项
                HStack(spacing: 16) {
                    Picker("导出格式", selection: $format) {
                        ForEach(DatabaseDocFormat.allCases) { f in
                            Text(f.rawValue).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 280)
                    .disabled(isExporting)

                    Spacer()

                    Toggle("包含索引", isOn: $includeIndexes)
                        .toggleStyle(.checkbox)
                        .disabled(isExporting)
                    Toggle("包含建表 DDL", isOn: $includeDDL)
                        .toggleStyle(.checkbox)
                        .disabled(isExporting)
                }
                .font(.callout)

                // 表选择区域
                HStack(spacing: 8) {
                    TextField("搜索表名或注释…", text: $searchText)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                    Button("全选") {
                        selectedTableNames = Set(filteredTables.map(\.name))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isExporting || filteredTables.isEmpty)
                    Button("取消全选") {
                        selectedTableNames.subtract(filteredTables.map(\.name))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isExporting || selectedTableNames.isEmpty)
                    Text("已选 \(selectedTableNames.count) / \(allTables.count) 张表")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if isLoadingTables {
                    ProgressView("正在加载数据表列表…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if allTables.isEmpty {
                    ContentUnavailableView("当前库暂无数据表", systemImage: "tablecells")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(filteredTables) { item in
                        let checked = selectedTableNames.contains(item.name)
                        HStack(spacing: 8) {
                            Button {
                                if checked {
                                    selectedTableNames.remove(item.name)
                                } else {
                                    selectedTableNames.insert(item.name)
                                }
                            } label: {
                                Image(systemName: checked ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(checked ? Color.accentColor : .secondary)
                            }
                            .buttonStyle(.plain)
                            .disabled(isExporting)

                            Text(item.name)
                                .font(.system(size: 12, design: .monospaced))
                                .lineLimit(1)

                            if let comment = item.comment, !comment.isEmpty {
                                Text(comment)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if let rows = item.rowCount {
                                Text("\(rows) 行")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            guard !isExporting else { return }
                            if checked {
                                selectedTableNames.remove(item.name)
                            } else {
                                selectedTableNames.insert(item.name)
                            }
                        }
                    }
                    .listStyle(.inset)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary, lineWidth: 1))
                }

                if isExporting {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: progressTotal > 0 ? Double(progressCurrent) / Double(progressTotal) : 0)
                        Text(progressLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let errorText {
                    Text(errorText)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .padding(18)

            Divider()

            HStack {
                Toggle("导出后自动打开", isOn: $openAfterExport)
                    .toggleStyle(.checkbox)
                    .font(.callout)
                    .disabled(isExporting)

                Spacer()

                if isExporting {
                    Button("中止", role: .destructive) {
                        exportTask?.cancel()
                        isExporting = false
                    }
                    .buttonStyle(.bordered)
                }

                Button("关闭") {
                    exportTask?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    startExport()
                } label: {
                    Label(isExporting ? "生成中…" : "生成并导出文档…", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.borderedProminent)
                .disabled(isExporting || selectedTableNames.isEmpty)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(.bar)
        }
        .frame(width: 640, height: 500)
        .task {
            await loadTables()
        }
        .onDisappear {
            exportTask?.cancel()
        }
    }

    private func loadTables() async {
        isLoadingTables = true
        defer { isLoadingTables = false }
        let scopeKey = appState.objectCacheKey(
            connectionID: target.connectionID,
            database: target.database,
            schema: target.schema
        )
        if let cached = appState.objectsByDatabase[scopeKey], !cached.isEmpty {
            let tbls = cached.filter { $0.kind == .table }
            allTables = tbls
            selectedTableNames = Set(tbls.map(\.name))
            return
        }
        do {
            let objs = try await appState.backend.listDatabaseObjects(
                connectionId: target.connectionID,
                database: target.database,
                schema: target.schema
            )
            let tbls = objs.filter { $0.kind == .table }
            allTables = tbls
            selectedTableNames = Set(tbls.map(\.name))
        } catch {
            errorText = appState.formatError(error)
        }
    }

    private func startExport() {
        let chosen = allTables.filter { selectedTableNames.contains($0.name) }
        guard !chosen.isEmpty else { return }

        let panel = NSSavePanel()
        let baseName = (target.schema?.isEmpty == false)
            ? "\(target.database)_\(target.schema!)_schema_doc"
            : "\(target.database)_schema_doc"
        panel.nameFieldStringValue = "\(baseName).\(format.fileExtension)"
        panel.allowedContentTypes = [format.contentType]
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let chosenFormat = format
        let withIndexes = includeIndexes
        let withDDL = includeDDL
        let shouldOpen = openAfterExport
        let connName = connectionProfile?.name ?? "数据库连接"
        let engName = connectionProfile?.engine.displayName ?? "SQL"

        isExporting = true
        errorText = nil
        progressCurrent = 0
        progressTotal = chosen.count
        progressLabel = "正在准备生成文档…"

        exportTask?.cancel()
        exportTask = Task { @MainActor in
            defer { isExporting = false }
            do {
                let backend = appState.backend
                let connID = target.connectionID
                let dbName = target.database
                let schemaName = target.schema
                let totalCount = chosen.count
                let maxConcurrency = min(4, max(1, totalCount))

                var orderedSnapshots = Array<DatabaseDocTableSnapshot?>(repeating: nil, count: totalCount)
                var completedCount = 0

                try await withThrowingTaskGroup(of: (Int, DatabaseDocTableSnapshot).self) { group in
                    var nextIndex = 0

                    func enqueueNext() {
                        guard nextIndex < totalCount else { return }
                        let idx = nextIndex
                        let item = chosen[idx]
                        nextIndex += 1
                        group.addTask {
                            try Task.checkCancellation()
                            async let colsTask = backend.getColumns(
                                connectionId: connID,
                                database: dbName,
                                schema: schemaName,
                                table: item.name
                            )
                            async let indexesTask: [IndexMetadata] = withIndexes
                                ? ((try? await backend.listTableIndexes(
                                    connectionId: connID,
                                    database: dbName,
                                    schema: schemaName,
                                    table: item.name
                                )) ?? [])
                                : []
                            async let fksTask: [ForeignKeyMetadata] = (try? await backend.listTableForeignKeys(
                                connectionId: connID,
                                database: dbName,
                                schema: schemaName,
                                table: item.name
                            )) ?? []
                            async let ddlTask: String? = withDDL
                                ? (try? await backend.getTableDDL(
                                    connectionId: connID,
                                    database: dbName,
                                    schema: schemaName,
                                    table: item.name
                                ))
                                : nil

                            let (cols, indexes, fks, ddl) = try await (colsTask, indexesTask, fksTask, ddlTask)
                            let snapshot = DatabaseDocTableSnapshot(
                                name: item.name,
                                engine: item.engine,
                                rowCount: item.rowCount,
                                collation: item.collation,
                                comment: item.comment,
                                columns: cols,
                                indexes: indexes,
                                foreignKeys: fks,
                                ddl: ddl
                            )
                            return (idx, snapshot)
                        }
                    }

                    for _ in 0..<maxConcurrency {
                        enqueueNext()
                    }

                    while let (idx, snapshot) = try await group.next() {
                        orderedSnapshots[idx] = snapshot
                        completedCount += 1
                        progressCurrent = completedCount
                        progressLabel = "正在读取表结构 (\(completedCount)/\(totalCount))：\(snapshot.name)…"
                        enqueueNext()
                    }
                }

                let finalSnapshots = orderedSnapshots.compactMap { $0 }
                progressLabel = "正在渲染并写入 \(url.lastPathComponent)…"
                let content: String = await Task.detached(priority: .userInitiated) {
                    switch chosenFormat {
                    case .markdown:
                        return DatabaseDocRenderer.renderMarkdown(
                            connectionName: connName,
                            engineName: engName,
                            database: target.database,
                            schema: target.schema,
                            tables: finalSnapshots,
                            includeIndexes: withIndexes,
                            includeDDL: withDDL
                        )
                    case .html:
                        return DatabaseDocRenderer.renderHTML(
                            connectionName: connName,
                            engineName: engName,
                            database: target.database,
                            schema: target.schema,
                            tables: finalSnapshots,
                            includeIndexes: withIndexes,
                            includeDDL: withDDL
                        )
                    }
                }.value

                try content.write(to: url, atomically: true, encoding: .utf8)
                appState.statusMessage = "已生成数据库文档：\(url.lastPathComponent)（共 \(finalSnapshots.count) 张表）"
                if shouldOpen {
                    NSWorkspace.shared.open(url)
                }
                dismiss()
            } catch is CancellationError {
                progressLabel = "已取消文档生成"
            } catch {
                errorText = appState.formatError(error)
            }
        }
    }
}
