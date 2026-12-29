# DBX Native

DBX Native 是一个面向 macOS 的原生数据库客户端。界面使用 SwiftUI，数据库连接、SQL 处理和 Redis 操作通过 Rust 实现的 `dbx-ffi` 提供。

## 已实现的功能

- 支持 **MySQL、MariaDB、PostgreSQL、SQLite（本地单文件与 `:memory:`，支持拖放 `.db/.sqlite/.sqlite3` 打开）和 Redis（单机 / 集群 / 哨兵）** 连接。
- 连接管理：分组、环境标识（DEV/TEST/PROD）、只读保护、侧边栏「显示数据库」按连接筛选与系统库隐藏、支持从 Navicat / TablePlus / DBeaver 导入与加密备份；密码及 SSH 凭据存入 macOS Keychain。
- 支持 TLS / SSL（`require` / `verify-ca` / `verify-full` / 自签名）与 SSH 跳板机隧道（含 `~/.ssh/config` 读取、SSH Agent 与主机指纹校验）。
- SQL 工作区：原生 AppKit SQL 编辑器（语法高亮、上下文智能补全、自动成对补全、补全自动空格、函数参数示例、自动表别名）、语句拆分与多语句执行、手动事务会话、风险检查、格式化、`EXPLAIN` 计划、查询历史、已保存查询与自定义代码片段；支持将查询 Tab / ER 图拆出为独立窗口。
- 数据浏览与编辑：支持左侧冻结列的虚拟化结果表格、行详情（含 JSON 树 / Hex 预览）/结构/DDL 检查器、条件筛选与排序、外键 `⌘+点击` 跳转、插入/更新/批量删除行、结果快照固定（Pin）与结果集/行级 Diff、DBeaver 风格生成 SQL、`CSV / Excel (.xlsx) / JSON / SQL INSERT` 导出与 6 步向导式导入。
- 架构与数据工具：紧凑树形目录与对象浏览器、表设计器、可视化 ER 关系图（支持多表选择、Dagre 分层布局、智能推断逻辑关联与自定义关联）、跨连接数据传输、Mock 测试数据生成器、数据库文档导出（Markdown / HTML）、逻辑备份与活动进程监控。
- Redis 工作区：多库页签与快照秒切、冒号层级树形浏览与搜索、TTL 格式化与临期提醒、String/Hash/List/Set/ZSet/Stream 编辑、常用解码器（GZip / Zlib / Deflate / Base64 / URL / Unicode / Protobuf / Msgpack / PHP Serialize）、Pub/Sub、命令行与慢日志。

> 本项目在 Rust 驱动层复用了 [t8y2/dbx](https://github.com/t8y2/dbx) 的代码，并为其实现了独立的 SwiftUI 原生界面，并非上游官方仓库。上游项目及其贡献者的署名与许可信息见 [LICENSE](LICENSE) 和 [NOTICE](NOTICE)。

## 环境要求

- **运行环境**：**macOS 14.0 (Sonoma) 或更高版本**，提供 **Apple Silicon (`arm64`)** 与 **Intel (`x86_64`)** 独立安装包（macOS 26 自动启用 Liquid Glass 视觉效果）
- **开发编译**：Swift 6.2 或更高版本（Xcode / Command Line Tools）、Rust 工具链（`cargo`、`rustc`；跨架构编译 Intel 包需安装 `rustup` 并添加 `x86_64-apple-darwin` target）

## 构建与运行

### 方式一：Xcode 项目（推荐用于日常开发与调试）

在仓库根目录先编译 Rust 并生成 `macos/Frameworks/dbx_ffi.xcframework`：

```bash
# 生成 Debug 版 XCFramework（或传入 release / --universal）
./scripts/build-xcframework.sh
```

随后直接用 Xcode 打开 `macos/DBXNative.xcodeproj`，选择 `DBXNative` Scheme 后按 `Cmd+R` 即可编译运行、调试或使用 SwiftUI Previews。

### 方式二：SwiftPM + 打包脚本

在仓库根目录执行：

```bash
# 1. 编译 Rust 动态库、重新生成 UniFFI Swift 绑定并同步更新 XCFramework
./scripts/build-rust-ffi.sh

# 2. 编译 SwiftUI 应用、打包并启动
./scripts/run-app.sh
```

仅构建并打包、不启动应用：

```bash
./scripts/run-app.sh --build-only
```

产物位于 `macos/DBX Native.app`。脚本会使用本机 ad-hoc 签名对应用包签名。

### 打 Release 包

#### 1. 无开发者证书（本机自用，ad-hoc 签名）

无需 Apple Developer 账号，以下任选一种方式即可生成本机自用的 Release 包：

- **方式 A（基于 Xcode 工程一键归档，输出 ZIP、DMG 与 SHA-256 到 `dist/`）**：

  ```bash
  ./scripts/release-macos.sh --version 0.2.0
  ```

- **方式 B（基于 SwiftPM + 打包脚本，直接生成 `macos/DBX Native.app`）**：

  ```bash
  ./scripts/build-rust-ffi.sh release
  ./scripts/run-app.sh --release --build-only
  open "macos/DBX Native.app"
  ```

  如果希望构建后直接启动，省略 `--build-only` 即可。需要自定义版本号时：

  ```bash
  DBX_VERSION=0.2.0 DBX_BUILD_NUMBER=2 ./scripts/run-app.sh --release --build-only
  ```

  脚本会移除构建目录的绝对 rpath，让应用包只加载 `Contents/Frameworks/libdbx_ffi.dylib`，随后使用本机 ad-hoc 签名。该应用包可直接拖入“应用程序”目录在本机使用；如需压缩留档：

  ```bash
  mkdir -p dist
  ditto -c -k --norsrc --noextattr --keepParent \
    "macos/DBX Native.app" "dist/DBX-Native-0.2.0-$(uname -m).zip"
  ```

#### 2. 有开发者证书（Developer ID 签名 + Apple 公证 + Sparkle 自动更新，适合公开分发）

前提：本机登录钥匙串已导入 `Developer ID Application` 证书与 Sparkle EdDSA 私钥（用于签名 `appcast.xml` 更新包）。

- **命令行一键签名、公证、生成 Sparkle appcast 与分架构发布**（需先用 `xcrun notarytool store-credentials "DBX-Notary" ...` 存入公证凭证）：

  ```bash
  # 1. 发布 Apple Silicon (arm64) 包 + appcast.xml
  ./scripts/release-macos.sh \
    --version 0.2.0 \
    --arch arm64 \
    --team-id "<你的TeamID>" \
    --notary-profile "DBX-Notary" \
    --notes-file ./CHANGELOG.md \
    --publish

  # 2. 追加发布 Intel (x86_64) 包 + appcast-x86_64.xml 到同一个 GitHub Release
  # （需先安装 rustup 并执行 rustup target add x86_64-apple-darwin）
  ./scripts/release-macos.sh \
    --version 0.2.0 \
    --arch x86_64 \
    --team-id "<你的TeamID>" \
    --notary-profile "DBX-Notary" \
    --notes-file ./CHANGELOG.md \
    --publish
  ```

  - 支持通过环境变量 `DBX_TEAM_ID`、`DBX_NOTARY_PROFILE`、`DBX_NOTES_FILE` 省略参数；未传 `--build-number` 时按 `major*10000 + minor*100 + patch` 自动计算递增构建号；不传 `--notes-file`（或 `--changelog`）时自动生成 Release Notes；不加 `--publish` 时仅本地打包验收并输出到 `dist/`。
  - 若同一个 Release Tag 已存在，第二次 `--publish` 会自动以 `--clobber` 追加上传另一架构产物，实现 Apple Silicon（`appcast.xml`）与 Intel（`appcast-x86_64.xml`）分架构独立安装包与自动更新。
  - 如需打双架构合包，也可传入 `--universal`。

- **Xcode 界面方式**：先执行 `./scripts/build-xcframework.sh release`，打开 `macos/DBXNative.xcodeproj` 并在 `DBXNative` Target 的 **Signing & Capabilities** 选择自己的 Team，再执行 **Product → Archive → Distribute App → Direct Distribution**，等待公证完成后点击 **Export** 导出成品。

## 目录结构

```text
macos/                 SwiftUI 应用、Xcode 工程（DBXNative.xcodeproj）、UniFFI 绑定与应用资源
rust/                  数据库驱动、SQL 核心、类型定义与 `dbx-ffi`
rust/plugins/          数据库方言与连接类型插件配置
scripts/               Rust FFI / XCFramework 构建脚本、应用打包与 Release 发布脚本
```

`rust/target/`、`macos/.build/`、`macos/DBX Native.app/`、`macos/Frameworks/dbx_ffi.xcframework/` 等构建产物已在 `.gitignore` 中排除。

## 许可

本项目按 Apache License 2.0 分发，详见 [LICENSE](LICENSE) 与 [NOTICE](NOTICE)。
