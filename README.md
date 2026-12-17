# DBX Native

DBX Native 是一个面向 macOS 的原生数据库客户端。界面使用 SwiftUI，数据库连接、SQL 处理和 Redis 操作通过 Rust 实现的 `dbx-ffi` 提供。

## 已实现的功能

- 支持 **MySQL、MariaDB、PostgreSQL 和 Redis** 连接。
- 保存连接配置和分组；密码及 SSH 凭据存入 macOS Keychain。
- 支持 TLS / SSL 与 SSH 跳板机隧道。
- SQL 工作区：SQL 编辑器、语句拆分与执行、事务执行、风险检查、格式化、查询历史与已保存查询。
- 数据浏览与编辑：虚拟化结果表格、行详情、条件筛选与排序、插入/更新/删除行、生成 SQL、CSV/JSON 导出及数据导入向导。
- 对象管理：数据库与 Schema 浏览、表结构、索引、DDL 查看与表设计器。
- Redis 工作区：Keyspace 浏览、String/Hash/List/Set/ZSet 查看与编辑、TTL、重命名、删除及命令终端。

> 本项目在 Rust 驱动层复用了 [t8y2/dbx](https://github.com/t8y2/dbx) 的代码，并为其实现了独立的 SwiftUI 原生界面，并非上游官方仓库。上游项目及其贡献者的署名与许可信息见 [LICENSE](LICENSE) 和 [NOTICE](NOTICE)。

## 环境要求

- macOS 26 或更高版本
- Swift 6.2 或更高版本（Xcode / Command Line Tools）
- Rust 工具链（`cargo`、`rustc`）

## 构建与运行

在仓库根目录执行：

```bash
# 1. 编译 Rust 动态库并重新生成 UniFFI Swift 绑定
./scripts/build-rust-ffi.sh

# 2. 编译 SwiftUI 应用、打包并启动
./scripts/run-app.sh
```

仅构建并打包、不启动应用：

```bash
./scripts/run-app.sh --build-only
```

产物位于 `macos/DBX Native.app`。脚本会使用本机 ad-hoc 签名对应用包签名。

## 目录结构

```text
macos/                 SwiftUI 应用、UniFFI 绑定和 macOS 应用图标
rust/                  数据库驱动、SQL 核心、类型定义与 `dbx-ffi`
rust/plugins/          数据库方言与连接类型插件配置
scripts/               Rust FFI 构建脚本与应用打包脚本
```

`rust/target/`、`macos/.build/`、`macos/DBX Native.app/` 等构建产物已在 `.gitignore` 中排除。

## 许可

本项目按 Apache License 2.0 分发，详见 [LICENSE](LICENSE) 与 [NOTICE](NOTICE)。
