use crate::{
    NativeColumnInfo, NativeConnectionConfig, NativeDatabaseInfo, NativeDatabaseObject,
    NativeForeignKeyInfo, NativeIndexInfo, NativeQueryResult, NativeTableInfo,
};
use rusqlite::types::ValueRef;
use rusqlite::{Connection, InterruptHandle, OpenFlags};
use std::collections::BTreeMap;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Instant;
use tokio_util::sync::CancellationToken;

#[derive(Clone)]
pub struct SqlitePool {
    pub path: String,
    pub is_memory: bool,
    pub conn: Arc<Mutex<Connection>>,
    pub interrupt_handle: Arc<InterruptHandle>,
}

pub fn resolve_sqlite_path(config: &NativeConnectionConfig) -> Result<String, String> {
    let raw = config
        .database
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .or_else(|| {
            let h = config.host.trim();
            if h.is_empty() || h.eq_ignore_ascii_case("localhost") || h == "local" {
                None
            } else {
                Some(h)
            }
        })
        .ok_or_else(|| "请指定 SQLite 数据库文件路径（或输入 :memory:）".to_string())?;

    if raw.eq_ignore_ascii_case(":memory:") {
        return Ok(":memory:".to_string());
    }

    let stripped = raw.strip_prefix("file://").unwrap_or(raw);
    if let Some(rest) = stripped.strip_prefix("~/") {
        if let Ok(home) = std::env::var("HOME") {
            return Ok(format!("{home}/{rest}"));
        }
    }
    Ok(stripped.to_string())
}

fn open_connection_sync(path: &str) -> Result<Connection, String> {
    let conn = if path == ":memory:" {
        Connection::open_in_memory().map_err(|e| format!("无法打开内存 SQLite 数据库: {e}"))?
    } else {
        let rw_flags = OpenFlags::SQLITE_OPEN_READ_WRITE
            | OpenFlags::SQLITE_OPEN_CREATE
            | OpenFlags::SQLITE_OPEN_FULL_MUTEX;
        match Connection::open_with_flags(path, rw_flags) {
            Ok(c) => c,
            Err(rw_err) => {
                if Path::new(path).exists() {
                    let ro_flags =
                        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_FULL_MUTEX;
                    Connection::open_with_flags(path, ro_flags).map_err(|_| {
                        format!("无法打开 SQLite 文件 `{path}`: {rw_err}")
                    })?
                } else {
                    return Err(format!("无法打开或创建 SQLite 文件 `{path}`: {rw_err}"));
                }
            }
        }
    };

    let _ = conn.execute_batch("PRAGMA busy_timeout = 5000; PRAGMA foreign_keys = ON;");
    Ok(conn)
}

fn quote_ident(name: &str) -> String {
    format!("\"{}\"", name.replace('"', "\"\""))
}

fn quote_literal(val: &str) -> String {
    format!("'{}'", val.replace('\'', "''"))
}

fn normalize_db_name(database: &str) -> &str {
    let trimmed = database.trim();
    if trimmed.is_empty() {
        "main"
    } else {
        trimmed
    }
}

fn hex_encode(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

pub async fn connect(path: String) -> Result<SqlitePool, String> {
    let is_memory = path == ":memory:";
    let path_clone = path.clone();
    let conn = tokio::task::spawn_blocking(move || open_connection_sync(&path_clone))
        .await
        .map_err(|e| format!("SQLite 连接任务失败: {e}"))??;
    let interrupt_handle = Arc::new(conn.get_interrupt_handle());
    Ok(SqlitePool {
        path,
        is_memory,
        conn: Arc::new(Mutex::new(conn)),
        interrupt_handle,
    })
}

pub async fn test_connection(path: String) -> Result<String, String> {
    tokio::task::spawn_blocking(move || {
        let conn = open_connection_sync(&path)?;
        let version: String = conn
            .query_row("SELECT sqlite_version()", [], |r| r.get(0))
            .unwrap_or_else(|_| "3".to_string());
        let table_count: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'",
                [],
                |r| r.get(0),
            )
            .unwrap_or(0);
        Ok(format!("OK — SQLite {version} ({table_count} 张表)"))
    })
    .await
    .map_err(|e| format!("SQLite 测试连接任务失败: {e}"))?
}

pub async fn list_databases(pool: &SqlitePool) -> Result<Vec<NativeDatabaseInfo>, String> {
    let conn = pool.conn.clone();
    let fallback_path = pool.path.clone();
    tokio::task::spawn_blocking(move || {
        let guard = conn.lock().map_err(|_| "SQLite 连接锁已损坏".to_string())?;
        let mut stmt = guard
            .prepare("PRAGMA database_list")
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map([], |row| {
                let name: String = row.get(1)?;
                let file: String = row.get::<_, Option<String>>(2)?.unwrap_or_default();
                Ok((name, file))
            })
            .map_err(|e| e.to_string())?;

        let mut out = Vec::new();
        for item in rows {
            let (name, file) = item.map_err(|e| e.to_string())?;
            if name.eq_ignore_ascii_case("temp") {
                continue;
            }
            let size_bytes = if !file.is_empty() {
                std::fs::metadata(&file).ok().map(|m| m.len() as i64)
            } else {
                None
            };
            let comment = if !file.is_empty() {
                Some(file)
            } else {
                Some(fallback_path.clone())
            };
            out.push(NativeDatabaseInfo {
                name,
                size_bytes,
                comment,
            });
        }
        if out.is_empty() {
            out.push(NativeDatabaseInfo {
                name: "main".to_string(),
                size_bytes: None,
                comment: Some(fallback_path),
            });
        }
        Ok(out)
    })
    .await
    .map_err(|e| format!("SQLite list_databases 任务失败: {e}"))?
}

pub async fn list_tables(pool: &SqlitePool, database: &str) -> Result<Vec<NativeTableInfo>, String> {
    let conn = pool.conn.clone();
    let db = normalize_db_name(database).to_string();
    tokio::task::spawn_blocking(move || {
        let guard = conn.lock().map_err(|_| "SQLite 连接锁已损坏".to_string())?;
        let db_q = quote_ident(&db);
        let sql = format!(
            "SELECT name, type FROM {db_q}.sqlite_master \
             WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite_%' \
             ORDER BY CASE type WHEN 'table' THEN 0 ELSE 1 END, name"
        );
        let mut stmt = guard.prepare(&sql).map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map([], |row| {
                let name: String = row.get(0)?;
                let kind: String = row.get(1)?;
                let table_type = if kind.eq_ignore_ascii_case("view") {
                    "VIEW".to_string()
                } else {
                    "BASE TABLE".to_string()
                };
                Ok(NativeTableInfo {
                    name,
                    table_type,
                    comment: None,
                })
            })
            .map_err(|e| e.to_string())?;
        let mut out = Vec::new();
        for item in rows {
            out.push(item.map_err(|e| e.to_string())?);
        }
        Ok(out)
    })
    .await
    .map_err(|e| format!("SQLite list_tables 任务失败: {e}"))?
}

pub async fn list_database_objects(
    pool: &SqlitePool,
    database: &str,
) -> Result<Vec<NativeDatabaseObject>, String> {
    let conn = pool.conn.clone();
    let db = normalize_db_name(database).to_string();
    tokio::task::spawn_blocking(move || {
        let guard = conn.lock().map_err(|_| "SQLite 连接锁已损坏".to_string())?;
        let db_q = quote_ident(&db);
        let sql = format!(
            "SELECT name, type, tbl_name FROM {db_q}.sqlite_master \
             WHERE type IN ('table', 'view', 'trigger') AND name NOT LIKE 'sqlite_%' \
             ORDER BY CASE type WHEN 'table' THEN 0 WHEN 'view' THEN 1 ELSE 2 END, name"
        );
        let mut stmt = guard.prepare(&sql).map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map([], |row| {
                let name: String = row.get(0)?;
                let kind: String = row.get(1)?;
                let tbl_name: Option<String> = row.get(2)?;
                let (object_type, engine, comment) = match kind.to_ascii_lowercase().as_str() {
                    "view" => ("VIEW".to_string(), None, None),
                    "trigger" => (
                        "TRIGGER".to_string(),
                        None,
                        tbl_name.map(|t| format!("ON {t}")),
                    ),
                    _ => ("TABLE".to_string(), Some("SQLite".to_string()), None),
                };
                Ok(NativeDatabaseObject {
                    name,
                    object_type,
                    engine,
                    row_count: None,
                    comment,
                    size_bytes: None,
                    created_at: None,
                    updated_at: None,
                    collation: None,
                })
            })
            .map_err(|e| e.to_string())?;
        let mut out = Vec::new();
        for item in rows {
            out.push(item.map_err(|e| e.to_string())?);
        }
        Ok(out)
    })
    .await
    .map_err(|e| format!("SQLite list_database_objects 任务失败: {e}"))?
}

pub async fn get_columns(
    pool: &SqlitePool,
    database: &str,
    table: &str,
) -> Result<Vec<NativeColumnInfo>, String> {
    let conn = pool.conn.clone();
    let db = normalize_db_name(database).to_string();
    let table_name = table.to_string();
    tokio::task::spawn_blocking(move || {
        let guard = conn.lock().map_err(|_| "SQLite 连接锁已损坏".to_string())?;
        let db_q = quote_ident(&db);
        let tbl_lit = quote_literal(&table_name);

        let create_sql: Option<String> = guard
            .query_row(
                &format!(
                    "SELECT sql FROM {db_q}.sqlite_master WHERE type IN ('table', 'view') AND name = ?1 LIMIT 1"
                ),
                [&table_name],
                |r| r.get(0),
            )
            .ok()
            .flatten();
        let has_autoincrement = create_sql
            .as_deref()
            .map(|s| s.to_ascii_uppercase().contains("AUTOINCREMENT"))
            .unwrap_or(false);

        let sql = format!("PRAGMA {db_q}.table_info({tbl_lit})");
        let mut stmt = guard.prepare(&sql).map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map([], |row| {
                let name: String = row.get(1)?;
                let raw_type: String = row.get::<_, Option<String>>(2)?.unwrap_or_default();
                let notnull: i64 = row.get(3)?;
                let dflt_value: Option<String> = row.get(4)?;
                let pk: i64 = row.get(5)?;
                Ok((name, raw_type, notnull, dflt_value, pk))
            })
            .map_err(|e| e.to_string())?;

        let mut out = Vec::new();
        for item in rows {
            let (name, raw_type, notnull, dflt_value, pk) = item.map_err(|e| e.to_string())?;
            let data_type = if raw_type.trim().is_empty() {
                "TEXT".to_string()
            } else {
                raw_type
            };
            let is_pk = pk > 0;
            let is_integer_pk = is_pk && data_type.trim().eq_ignore_ascii_case("INTEGER");
            let extra = if is_integer_pk && has_autoincrement {
                Some("AUTOINCREMENT".to_string())
            } else {
                None
            };
            out.push(NativeColumnInfo {
                name,
                data_type,
                is_nullable: notnull == 0 && !is_integer_pk,
                is_primary_key: is_pk,
                column_default: dflt_value,
                comment: None,
                extra,
                character_set: None,
                collation: None,
            });
        }
        Ok(out)
    })
    .await
    .map_err(|e| format!("SQLite get_columns 任务失败: {e}"))?
}

pub async fn list_table_indexes(
    pool: &SqlitePool,
    database: &str,
    table: &str,
) -> Result<Vec<NativeIndexInfo>, String> {
    let conn = pool.conn.clone();
    let db = normalize_db_name(database).to_string();
    let table_name = table.to_string();
    tokio::task::spawn_blocking(move || {
        let guard = conn.lock().map_err(|_| "SQLite 连接锁已损坏".to_string())?;
        let db_q = quote_ident(&db);
        let tbl_lit = quote_literal(&table_name);

        let mut stmt = guard
            .prepare(&format!("PRAGMA {db_q}.index_list({tbl_lit})"))
            .map_err(|e| e.to_string())?;
        let raw_indexes: Vec<(String, bool, String, bool)> = stmt
            .query_map([], |row| {
                let name: String = row.get(1)?;
                let unique: i64 = row.get(2)?;
                let origin: String = row.get::<_, Option<String>>(3)?.unwrap_or_default();
                let partial: i64 = row.get::<_, i64>(4).unwrap_or(0);
                Ok((name, unique != 0, origin, partial != 0))
            })
            .map_err(|e| e.to_string())?
            .collect::<Result<Vec<_>, _>>()
            .map_err(|e| e.to_string())?;

        let mut out = Vec::new();
        let mut saw_pk = false;
        for (idx_name, is_unique, origin, is_partial) in raw_indexes {
            let idx_lit = quote_literal(&idx_name);
            let mut info_stmt = guard
                .prepare(&format!("PRAGMA {db_q}.index_info({idx_lit})"))
                .map_err(|e| e.to_string())?;
            let cols: Vec<(i64, String)> = info_stmt
                .query_map([], |row| {
                    let seqno: i64 = row.get(0)?;
                    let col_name: String = row
                        .get::<_, Option<String>>(2)?
                        .unwrap_or_else(|| "<expr>".to_string());
                    Ok((seqno, col_name))
                })
                .map_err(|e| e.to_string())?
                .collect::<Result<Vec<_>, _>>()
                .map_err(|e| e.to_string())?;
            let mut sorted_cols = cols;
            sorted_cols.sort_by_key(|(seq, _)| *seq);
            let columns: Vec<String> = sorted_cols.into_iter().map(|(_, c)| c).collect();

            let is_primary = origin == "pk";
            if is_primary {
                saw_pk = true;
            }
            out.push(NativeIndexInfo {
                name: idx_name,
                columns,
                is_unique,
                is_primary,
                index_type: Some(if is_partial {
                    "PARTIAL".to_string()
                } else {
                    "BTREE".to_string()
                }),
            });
        }

        // INTEGER PRIMARY KEY (rowid alias) does not appear in PRAGMA index_list.
        if !saw_pk {
            let mut pk_stmt = guard
                .prepare(&format!("PRAGMA {db_q}.table_info({tbl_lit})"))
                .map_err(|e| e.to_string())?;
            let mut pk_cols: Vec<(i64, String)> = pk_stmt
                .query_map([], |row| {
                    let name: String = row.get(1)?;
                    let pk: i64 = row.get(5)?;
                    Ok((pk, name))
                })
                .map_err(|e| e.to_string())?
                .filter_map(|r| r.ok())
                .filter(|(pk, _)| *pk > 0)
                .collect();
            if !pk_cols.is_empty() {
                pk_cols.sort_by_key(|(pk, _)| *pk);
                out.insert(
                    0,
                    NativeIndexInfo {
                        name: "PRIMARY".to_string(),
                        columns: pk_cols.into_iter().map(|(_, n)| n).collect(),
                        is_unique: true,
                        is_primary: true,
                        index_type: Some("ROWID".to_string()),
                    },
                );
            }
        }

        Ok(out)
    })
    .await
    .map_err(|e| format!("SQLite list_table_indexes 任务失败: {e}"))?
}

pub async fn list_table_foreign_keys(
    pool: &SqlitePool,
    database: &str,
    table: &str,
) -> Result<Vec<NativeForeignKeyInfo>, String> {
    let conn = pool.conn.clone();
    let db = normalize_db_name(database).to_string();
    let table_name = table.to_string();
    tokio::task::spawn_blocking(move || {
        let guard = conn.lock().map_err(|_| "SQLite 连接锁已损坏".to_string())?;
        let db_q = quote_ident(&db);
        let tbl_lit = quote_literal(&table_name);

        let mut stmt = guard
            .prepare(&format!("PRAGMA {db_q}.foreign_key_list({tbl_lit})"))
            .map_err(|e| e.to_string())?;
        let rows: Vec<(i64, i64, String, String, Option<String>, String, String)> = stmt
            .query_map([], |row| {
                Ok((
                    row.get::<_, i64>(0)?,
                    row.get::<_, i64>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, String>(3)?,
                    row.get::<_, Option<String>>(4)?,
                    row.get::<_, Option<String>>(5)?
                        .unwrap_or_else(|| "NO ACTION".to_string()),
                    row.get::<_, Option<String>>(6)?
                        .unwrap_or_else(|| "NO ACTION".to_string()),
                ))
            })
            .map_err(|e| e.to_string())?
            .collect::<Result<Vec<_>, _>>()
            .map_err(|e| e.to_string())?;

        // Group by FK id
        let mut grouped: BTreeMap<
            i64,
            (String, String, String, Vec<(i64, String, Option<String>)>),
        > = BTreeMap::new();
        for (id, seq, ref_table, from_col, to_col, on_update, on_delete) in rows {
            let entry = grouped
                .entry(id)
                .or_insert_with(|| (ref_table, on_update, on_delete, Vec::new()));
            entry.3.push((seq, from_col, to_col));
        }

        let mut out = Vec::new();
        for (id, (ref_table, on_update, on_delete, mut cols)) in grouped {
            cols.sort_by_key(|(seq, _, _)| *seq);
            let columns: Vec<String> = cols.iter().map(|(_, f, _)| f.clone()).collect();
            let mut referenced_columns: Vec<String> = cols
                .iter()
                .filter_map(|(_, _, t)| t.clone())
                .collect();

            // If SQLite omitted `to` column(s), resolve referenced table's primary key columns
            if referenced_columns.len() != columns.len() {
                let ref_lit = quote_literal(&ref_table);
                if let Ok(mut pk_stmt) = guard.prepare(&format!("PRAGMA {db_q}.table_info({ref_lit})")) {
                    let mut pks: Vec<(i64, String)> = pk_stmt
                        .query_map([], |row| Ok((row.get::<_, i64>(5)?, row.get::<_, String>(1)?)))
                        .ok()
                        .map(|iter| {
                            iter.filter_map(|r| r.ok())
                                .filter(|(pk, _)| *pk > 0)
                                .collect()
                        })
                        .unwrap_or_default();
                    pks.sort_by_key(|(pk, _)| *pk);
                    if !pks.is_empty() {
                        referenced_columns = pks.into_iter().map(|(_, n)| n).collect();
                    }
                }
            }

            out.push(NativeForeignKeyInfo {
                name: format!("fk_{table_name}_{id}"),
                columns,
                referenced_schema: None,
                referenced_table: ref_table,
                referenced_columns,
                on_delete,
                on_update,
            });
        }
        Ok(out)
    })
    .await
    .map_err(|e| format!("SQLite list_table_foreign_keys 任务失败: {e}"))?
}

pub async fn get_table_ddl(
    pool: &SqlitePool,
    database: &str,
    table: &str,
) -> Result<String, String> {
    let conn = pool.conn.clone();
    let db = normalize_db_name(database).to_string();
    let table_name = table.to_string();
    tokio::task::spawn_blocking(move || {
        let guard = conn.lock().map_err(|_| "SQLite 连接锁已损坏".to_string())?;
        let db_q = quote_ident(&db);
        let table_ddl: Option<String> = guard
            .query_row(
                &format!(
                    "SELECT sql FROM {db_q}.sqlite_master WHERE type = 'table' AND name = ?1 LIMIT 1"
                ),
                [&table_name],
                |r| r.get(0),
            )
            .ok()
            .flatten();

        let mut parts = Vec::new();
        if let Some(ddl) = table_ddl {
            let trimmed = ddl.trim();
            if !trimmed.is_empty() {
                parts.push(if trimmed.ends_with(';') {
                    trimmed.to_string()
                } else {
                    format!("{trimmed};")
                });
            }
        }

        let mut idx_stmt = guard
            .prepare(&format!(
                "SELECT sql FROM {db_q}.sqlite_master \
                 WHERE type = 'index' AND tbl_name = ?1 AND sql IS NOT NULL \
                 ORDER BY name"
            ))
            .map_err(|e| e.to_string())?;
        let idx_ddls: Vec<String> = idx_stmt
            .query_map([&table_name], |r| r.get::<_, String>(0))
            .map_err(|e| e.to_string())?
            .filter_map(|r| r.ok())
            .map(|s| {
                let t = s.trim();
                if t.ends_with(';') {
                    t.to_string()
                } else {
                    format!("{t};")
                }
            })
            .collect();
        parts.extend(idx_ddls);
        Ok(parts.join("\n\n"))
    })
    .await
    .map_err(|e| format!("SQLite get_table_ddl 任务失败: {e}"))?
}

pub async fn get_object_ddl(
    pool: &SqlitePool,
    database: &str,
    object_name: &str,
    object_type: &str,
) -> Result<String, String> {
    let conn = pool.conn.clone();
    let db = normalize_db_name(database).to_string();
    let name = object_name.to_string();
    let kind = object_type.trim().to_ascii_lowercase();
    tokio::task::spawn_blocking(move || {
        let guard = conn.lock().map_err(|_| "SQLite 连接锁已损坏".to_string())?;
        let db_q = quote_ident(&db);
        let ddl: Option<String> = guard
            .query_row(
                &format!(
                    "SELECT sql FROM {db_q}.sqlite_master WHERE lower(type) = ?1 AND name = ?2 LIMIT 1"
                ),
                rusqlite::params![kind, name],
                |r| r.get(0),
            )
            .ok()
            .flatten();
        Ok(ddl
            .map(|s| {
                let t = s.trim();
                if t.is_empty() || t.ends_with(';') {
                    t.to_string()
                } else {
                    format!("{t};")
                }
            })
            .unwrap_or_default())
    })
    .await
    .map_err(|e| format!("SQLite get_object_ddl 任务失败: {e}"))?
}

fn execute_sql_on_conn_sync(
    conn: &Connection,
    sql: &str,
    max_rows: Option<usize>,
    max_bytes: usize,
) -> Result<NativeQueryResult, String> {
    let started = Instant::now();
    let trimmed = sql.trim();
    if trimmed.is_empty() {
        return Ok(NativeQueryResult {
            columns: Vec::new(),
            column_types: Vec::new(),
            rows_json: Vec::new(),
            affected_rows: 0,
            execution_time_ms: 0,
            truncated: false,
        });
    }

    let mut stmt = conn.prepare(trimmed).map_err(|e| e.to_string())?;
    let col_count = stmt.column_count();

    if col_count == 0 {
        let changed = stmt.execute([]).map_err(|e| e.to_string())?;
        return Ok(NativeQueryResult {
            columns: Vec::new(),
            column_types: Vec::new(),
            rows_json: Vec::new(),
            affected_rows: changed as u64,
            execution_time_ms: started.elapsed().as_millis() as u64,
            truncated: false,
        });
    }

    let columns: Vec<String> = (0..col_count)
        .map(|i| stmt.column_name(i).unwrap_or("").to_string())
        .collect();
    let mut column_types: Vec<String> = stmt
        .columns()
        .into_iter()
        .map(|c| {
            c.decl_type()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .unwrap_or_default()
        })
        .collect();
    if column_types.len() < col_count {
        column_types.resize(col_count, String::new());
    }

    let mut rows_out: Vec<Vec<Option<String>>> = Vec::new();
    let mut total_bytes: usize = 0;
    let mut truncated = false;

    let mut rows = stmt.query([]).map_err(|e| e.to_string())?;
    while let Some(row) = rows.next().map_err(|e| e.to_string())? {
        if let Some(limit) = max_rows {
            if rows_out.len() >= limit {
                truncated = true;
                break;
            }
        }
        let mut row_vals = Vec::with_capacity(col_count);
        let mut row_bytes = 0usize;
        for i in 0..col_count {
            let val = row.get_ref(i).map_err(|e| e.to_string())?;
            let (cell, inferred_type) = match val {
                ValueRef::Null => (None, None),
                ValueRef::Integer(v) => (Some(v.to_string()), Some("INTEGER")),
                ValueRef::Real(v) => (Some(v.to_string()), Some("REAL")),
                ValueRef::Text(bytes) => (
                    Some(String::from_utf8_lossy(bytes).into_owned()),
                    Some("TEXT"),
                ),
                ValueRef::Blob(bytes) => (Some(format!("0x{}", hex_encode(bytes))), Some("BLOB")),
            };
            if column_types[i].is_empty() {
                if let Some(t) = inferred_type {
                    column_types[i] = t.to_string();
                }
            }
            if let Some(ref s) = cell {
                row_bytes = row_bytes.saturating_add(s.len());
            }
            row_vals.push(cell);
        }
        if total_bytes.saturating_add(row_bytes) > max_bytes && !rows_out.is_empty() {
            truncated = true;
            break;
        }
        total_bytes = total_bytes.saturating_add(row_bytes);
        rows_out.push(row_vals);
    }

    for ct in &mut column_types {
        if ct.is_empty() {
            *ct = "TEXT".to_string();
        }
    }

    Ok(NativeQueryResult {
        columns,
        column_types,
        affected_rows: rows_out.len() as u64,
        rows_json: rows_out,
        execution_time_ms: started.elapsed().as_millis() as u64,
        truncated,
    })
}

pub async fn execute_sql(
    conn: Arc<Mutex<Connection>>,
    interrupt_handle: Arc<InterruptHandle>,
    sql: String,
    max_rows: Option<usize>,
    max_bytes: usize,
    cancel_token: Option<CancellationToken>,
) -> Result<NativeQueryResult, String> {
    let cancel_watcher = cancel_token.as_ref().map(|token| {
        let t = token.clone();
        let ih = interrupt_handle.clone();
        tokio::spawn(async move {
            t.cancelled().await;
            ih.interrupt();
        })
    });

    let res = tokio::task::spawn_blocking(move || {
        let guard = conn.lock().map_err(|_| "SQLite 连接锁已损坏".to_string())?;
        execute_sql_on_conn_sync(&guard, &sql, max_rows, max_bytes)
    })
    .await
    .map_err(|e| format!("SQLite 执行任务失败: {e}"))?;

    if let Some(watcher) = cancel_watcher {
        watcher.abort();
    }

    if let Some(token) = cancel_token {
        if token.is_cancelled() {
            return Err(dbx_driver_support::execution::QUERY_CANCELED.to_string());
        }
    }
    res
}

pub async fn execute_sql_transaction(
    pool: &SqlitePool,
    statements: Vec<String>,
) -> Result<u64, String> {
    let conn = pool.conn.clone();
    tokio::task::spawn_blocking(move || {
        let guard = conn.lock().map_err(|_| "SQLite 连接锁已损坏".to_string())?;
        guard
            .execute_batch("BEGIN IMMEDIATE")
            .map_err(|e| e.to_string())?;
        let mut total_affected = 0u64;
        for stmt_sql in &statements {
            match guard.execute(stmt_sql, []) {
                Ok(changed) => {
                    total_affected = total_affected.saturating_add(changed as u64);
                }
                Err(err) => {
                    let _ = guard.execute_batch("ROLLBACK");
                    return Err(err.to_string());
                }
            }
        }
        if let Err(err) = guard.execute_batch("COMMIT") {
            let _ = guard.execute_batch("ROLLBACK");
            return Err(err.to_string());
        }
        Ok(total_affected)
    })
    .await
    .map_err(|e| format!("SQLite 事务任务失败: {e}"))?
}

pub async fn open_tx_connection(
    pool: &SqlitePool,
) -> Result<(Arc<Mutex<Connection>>, Arc<InterruptHandle>), String> {
    if pool.is_memory {
        let conn = pool.conn.clone();
        let ih = pool.interrupt_handle.clone();
        tokio::task::spawn_blocking(move || {
            let guard = conn.lock().map_err(|_| "SQLite 连接锁已损坏".to_string())?;
            guard.execute_batch("BEGIN").map_err(|e| e.to_string())
        })
        .await
        .map_err(|e| format!("SQLite 开启事务失败: {e}"))??;
        return Ok((pool.conn.clone(), ih));
    }

    let path = pool.path.clone();
    tokio::task::spawn_blocking(move || {
        let conn = open_connection_sync(&path)?;
        let _ = conn.pragma_update(None, "journal_mode", "WAL");
        conn.execute_batch("BEGIN").map_err(|e| e.to_string())?;
        let ih = Arc::new(conn.get_interrupt_handle());
        Ok((Arc::new(Mutex::new(conn)), ih))
    })
    .await
    .map_err(|e| format!("SQLite 开启事务连接失败: {e}"))?
}

pub async fn exec_simple(conn: Arc<Mutex<Connection>>, sql: &'static str) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        let guard = conn.lock().map_err(|_| "SQLite 连接锁已损坏".to_string())?;
        guard.execute_batch(sql).map_err(|e| e.to_string())
    })
    .await
    .map_err(|e| format!("SQLite 事务命令失败: {e}"))?
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn sqlite_end_to_end_introspection_and_queries() {
        let pool = connect(":memory:".to_string()).await.expect("connect memory");
        let dbs = list_databases(&pool).await.expect("list_databases");
        assert!(dbs.iter().any(|d| d.name == "main"));

        let ddl = "CREATE TABLE users (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, email TEXT UNIQUE)";
        execute_sql(
            pool.conn.clone(),
            pool.interrupt_handle.clone(),
            ddl.to_string(),
            None,
            1024 * 1024,
            None,
        )
        .await
        .expect("create users");

        let ddl2 = "CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE, amount REAL DEFAULT 0.0)";
        execute_sql(
            pool.conn.clone(),
            pool.interrupt_handle.clone(),
            ddl2.to_string(),
            None,
            1024 * 1024,
            None,
        )
        .await
        .expect("create orders");

        let affected = execute_sql_transaction(
            &pool,
            vec![
                "INSERT INTO users (name, email) VALUES ('Alice', 'a@example.com')".to_string(),
                "INSERT INTO orders (id, user_id, amount) VALUES (10, 1, 99.5)".to_string(),
            ],
        )
        .await
        .expect("tx insert");
        assert_eq!(affected, 2);

        let tables = list_tables(&pool, "main").await.expect("list_tables");
        assert_eq!(tables.len(), 2);

        let cols = get_columns(&pool, "main", "users").await.expect("get_columns");
        assert_eq!(cols.len(), 3);
        assert!(cols[0].is_primary_key);
        assert_eq!(cols[0].extra.as_deref(), Some("AUTOINCREMENT"));

        let indexes = list_table_indexes(&pool, "main", "users")
            .await
            .expect("list_table_indexes");
        assert!(indexes.iter().any(|i| i.is_primary));
        assert!(indexes.iter().any(|i| i.is_unique && i.columns == vec!["email"]));

        let fks = list_table_foreign_keys(&pool, "main", "orders")
            .await
            .expect("list_table_foreign_keys");
        assert_eq!(fks.len(), 1);
        assert_eq!(fks[0].referenced_table, "users");
        assert_eq!(fks[0].referenced_columns, vec!["id"]);
        assert_eq!(fks[0].on_delete, "CASCADE");

        let table_ddl = get_table_ddl(&pool, "main", "users")
            .await
            .expect("get_table_ddl");
        assert!(table_ddl.contains("CREATE TABLE users"));

        let res = execute_sql(
            pool.conn.clone(),
            pool.interrupt_handle.clone(),
            "SELECT id, name, email FROM users".to_string(),
            Some(10),
            1024 * 1024,
            None,
        )
        .await
        .expect("select users");
        assert_eq!(res.columns, vec!["id", "name", "email"]);
        assert_eq!(res.rows_json.len(), 1);
        assert_eq!(res.rows_json[0][1].as_deref(), Some("Alice"));
    }
}
