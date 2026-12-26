# DBX Native

DBX Native 是一个面向 macOS 的原生数据库客户端。界面使用 SwiftUI，数据库连接、SQL 处理和 Redis 操作通过 Rust 实现的 `dbx-ffi` 提供。

## 已实现的功能

- 支持 **MySQL、MariaDB、PostgreSQL 和 Redis** 连接。
- 保存连接配置和分组；密码及 SSH 凭据存入 macOS Keychain。
- 支持 TLS / SSL 与 SSH 跳板机隧道。
- SQL 工作区：SQL 编辑器（语法高亮与上下文智能补全）、语句拆分与执行、事务执行、风险检查、格式化、查询历史与已保存查询。
- 数据浏览与编辑：带序号列与多选的虚拟化结果表格、行详情/结构/DDL 检查器、条件筛选与排序、插入/更新/批量删除行、DBeaver 风格生成 SQL、`CSV / Excel (.xlsx) / JSON / SQL INSERT` 导出及 6 步向导式导入（支持主键 UUID 生成、自增列跳过与当前时间策略）。
- 对象管理：紧凑树形目录浏览、数据库与 Schema 浏览、表结构、索引、DDL 查看与表设计器。
- Redis 工作区：多库页签与快照秒切、冒号层级树形浏览与搜索、TTL 格式化与临期提醒、String/Hash/List/Set/ZSet 编辑、常用解码器（GZip / Zlib / Deflate / Base64 / URL / Unicode / Protobuf / Msgpack / PHP Serialize）、命令行与慢日志。

> 本项目在 Rust 驱动层复用了 [t8y2/dbx](https://github.com/t8y2/dbx) 的代码，并为其实现了独立的 SwiftUI 原生界面，并非上游官方仓库。上游项目及其贡献者的署名与许可信息见 [LICENSE](LICENSE) 和 [NOTICE](NOTICE)。

## 环境要求

- macOS 26 或更高版本
- Swift 6.2 或更高版本（Xcode / Command Line Tools）
- Rust 工具链（`cargo`、`rustc`）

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

- **命令行一键签名、公证、生成 `appcast.xml` 与发布**（需先用 `xcrun notarytool store-credentials "DBX-Notary" ...` 存入公证凭证）：

  ```bash
  ./scripts/release-macos.sh \
    --version 0.2.0 \
    --team-id "<你的TeamID>" \
    --notary-profile "DBX-Notary" \
    --notes-file ./CHANGELOG.md \
    --publish
  ```

  - 支持通过环境变量 `DBX_TEAM_ID`、`DBX_NOTARY_PROFILE`、`DBX_NOTES_FILE` 省略参数；未传 `--build-number` 时按 `major*10000 + minor*100 + patch` 自动计算递增构建号；不传 `--notes-file`（或 `--changelog`）时自动生成 Release Notes；不加 `--publish` 时仅本地打包验收并输出到 `dist/`（含 `.zip`、`.dmg`、`.sha256` 与 `appcast.xml`）。
  - 传入 `--universal` 可同时编译 `arm64 + x86_64` 双架构通用包（需先执行 `rustup target add x86_64-apple-darwin`）。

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
