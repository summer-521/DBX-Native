mod ssh_tunnel;

use dbx_driver_mysql::mysql as mysql_driver;
use dbx_driver_postgres as pg_driver;
use dbx_driver_redis as redis_driver;
use dbx_sql_core::{sql as sql_core, sql_risk};
use dbx_types::models::connection::DatabaseType;
use percent_encoding::{utf8_percent_encode, NON_ALPHANUMERIC};
use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::RwLock;

uniffi::setup_scaffolding!();

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum DbxError {
    #[error("Connection error: {message}")]
    Connection { message: String },
    #[error("Query error: {message}")]
    Query { message: String },
    #[error("Unsupported engine: {message}")]
    Unsupported { message: String },
    #[error("Not connected: {connection_id}")]
    NotConnected { connection_id: String },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum NativeEngineKind {
    MySql,
    MariaDb,
    PostgreSql,
    Redis,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct NativeSshTunnelConfig {
    pub host: String,
    pub port: u16,
    pub username: String,
    pub password: Option<String>,
    pub private_key_path: Option<String>,
    pub passphrase: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct NativeConnectionConfig {
    pub id: String,
    pub name: String,
    pub engine: NativeEngineKind,
    pub host: String,
    pub port: u16,
    pub username: String,
    pub password: String,
    pub database: Option<String>,
    pub use_tls: bool,
    pub ssh_tunnel: Option<NativeSshTunnelConfig>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct NativeDatabaseInfo {
    pub name: String,
    pub size_bytes: Option<i64>,
    pub comment: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct NativeTableInfo {
    pub name: String,
    pub table_type: String,
    pub comment: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct NativeDatabaseObject {
    pub name: String,
    /// "TABLE" | "VIEW" | "PROCEDURE" | "FUNCTION" | "TRIGGER" | "EVENT"
    pub object_type: String,
    pub engine: Option<String>,
    pub row_count: Option<i64>,
    pub comment: Option<String>,
    pub size_bytes: Option<i64>,
    pub created_at: Option<String>,
    pub updated_at: Option<String>,
    pub collation: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct NativeColumnInfo {
    pub name: String,
    pub data_type: String,
    pub is_nullable: bool,
    pub is_primary_key: bool,
    pub column_default: Option<String>,
    pub comment: Option<String>,
    pub extra: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct NativeIndexInfo {
    pub name: String,
    pub columns: Vec<String>,
    pub is_unique: bool,
    pub is_primary: bool,
    pub index_type: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct NativeQueryResult {
    pub columns: Vec<String>,
    pub column_types: Vec<String>,
    /// Rows encoded as optional strings for zero-loss Swift interop (None -> NULL)
    pub rows_json: Vec<Vec<Option<String>>>,
    pub affected_rows: u64,
    pub execution_time_ms: u64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct NativeRedisKey {
    pub key: String,
    pub key_type: String,
    pub ttl: i64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct NativeRedisScanPage {
    pub next_cursor: u64,
    pub keys: Vec<NativeRedisKey>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct NativeRedisEntry {
    pub field: Option<String>,
    pub value: String,
    pub score: Option<f64>,
    pub index: Option<i64>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct NativeRedisValueDetail {
    pub key: String,
    pub redis_type: String,
    pub ttl: i64,
    pub value_text: String,
    pub entries: Vec<NativeRedisEntry>,
}

enum ActivePool {
    MySql(mysql_driver::MySqlPool),
    PostgreSql {
        default_db: String,
        pools: RwLock<HashMap<String, deadpool_postgres::Pool>>,
    },
    Redis(tokio::sync::Mutex<redis::aio::MultiplexedConnection>),
}

struct ActiveConnectionEntry {
    config: NativeConnectionConfig,
    effective_host: String,
    effective_port: u16,
    pool: ActivePool,
    _tunnel: Option<ssh_tunnel::ActiveSshTunnel>,
}

#[derive(uniffi::Object)]
pub struct DbxNativeEngine {
    pools: RwLock<HashMap<String, Arc<ActiveConnectionEntry>>>,
}

fn encode_uri_component(input: &str) -> String {
    utf8_percent_encode(input, NON_ALPHANUMERIC).to_string()
}

fn build_connection_url(
    config: &NativeConnectionConfig,
    effective_host: &str,
    effective_port: u16,
    database_override: Option<&str>,
) -> String {
    let user = encode_uri_component(&config.username);
    let pass = encode_uri_component(&config.password);
    let raw_db = database_override
        .or(config.database.as_deref())
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let db = raw_db.map(encode_uri_component).unwrap_or_default();

    match config.engine {
        NativeEngineKind::MySql | NativeEngineKind::MariaDb => {
            let tls_query = if config.use_tls { "?ssl-mode=required" } else { "" };
            if db.is_empty() {
                format!("mysql://{user}:{pass}@{effective_host}:{effective_port}{tls_query}")
            } else {
                format!("mysql://{user}:{pass}@{effective_host}:{effective_port}/{db}{tls_query}")
            }
        }
        NativeEngineKind::PostgreSql => {
            let target_db = if db.is_empty() { "postgres".to_string() } else { db };
            let ssl = if config.use_tls { "?sslmode=require" } else { "?sslmode=prefer" };
            format!("postgres://{user}:{pass}@{effective_host}:{effective_port}/{target_db}{ssl}")
        }
        NativeEngineKind::Redis => {
            let scheme = if config.use_tls { "rediss" } else { "redis" };
            let auth = match (config.username.is_empty(), config.password.is_empty()) {
                (true, true) => String::new(),
                (true, false) => format!(":{pass}@"),
                (false, true) => format!("{user}@"),
                (false, false) => format!("{user}:{pass}@"),
            };
            let db_num = raw_db.unwrap_or("0");
            format!("{scheme}://{auth}{effective_host}:{effective_port}/{db_num}")
        }
    }
}

async fn resolve_endpoint(
    config: &NativeConnectionConfig,
) -> Result<(String, u16, Option<ssh_tunnel::ActiveSshTunnel>), DbxError> {
    if let Some(ssh) = &config.ssh_tunnel {
        let tunnel = ssh_tunnel::start_local_tunnel(ssh_tunnel::SshForwardConfig {
            ssh_host: ssh.host.clone(),
            ssh_port: ssh.port,
            ssh_username: ssh.username.clone(),
            ssh_password: ssh.password.clone(),
            private_key_path: ssh.private_key_path.clone(),
            passphrase: ssh.passphrase.clone(),
            target_host: config.host.clone(),
            target_port: config.port,
        })
        .await
        .map_err(|e| DbxError::Connection { message: e })?;
        let local_port = tunnel.local_port;
        Ok(("127.0.0.1".to_string(), local_port, Some(tunnel)))
    } else {
        Ok((config.host.clone(), config.port, None))
    }
}

fn json_cell_to_display(val: &serde_json::Value) -> Option<String> {
    match val {
        serde_json::Value::Null => None,
        serde_json::Value::String(s) => Some(s.clone()),
        serde_json::Value::Bool(b) => Some(b.to_string()),
        serde_json::Value::Number(n) => Some(n.to_string()),
        other => Some(other.to_string()),
    }
}

fn json_cell_to_i64(val: &serde_json::Value) -> Option<i64> {
    match val {
        serde_json::Value::Number(n) => n
            .as_i64()
            .or_else(|| n.as_u64().map(|u| u as i64))
            .or_else(|| n.as_f64().map(|f| f as i64)),
        serde_json::Value::String(s) => s.trim().parse::<i64>().ok(),
        _ => None,
    }
}

fn escape_sql_str(input: &str) -> String {
    input.replace('\'', "''")
}

fn quote_pg_ident(ident: &str) -> String {
    format!("\"{}\"", ident.replace('"', "\"\""))
}

fn decode_redis_blob(blob: &redis_driver::RedisBlob) -> String {
    use base64::Engine;
    if let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(&blob.raw_base64) {
        String::from_utf8(bytes).unwrap_or_else(|_| blob.raw_base64.clone())
    } else {
        blob.raw_base64.clone()
    }
}

fn to_dbx_database_type(engine: NativeEngineKind) -> DatabaseType {
    match engine {
        NativeEngineKind::MySql | NativeEngineKind::MariaDb => DatabaseType::Mysql,
        NativeEngineKind::PostgreSql => DatabaseType::Postgres,
        NativeEngineKind::Redis => DatabaseType::Redis,
    }
}

fn leading_keyword_upper(stmt: &str) -> String {
    let mut rest = stmt.trim_start();
    loop {
        if rest.starts_with("--") {
            if let Some(pos) = rest.find('\n') {
                rest = rest[pos + 1..].trim_start();
            } else {
                return String::new();
            }
        } else if rest.starts_with("/*") {
            if let Some(pos) = rest.find("*/") {
                rest = rest[pos + 2..].trim_start();
            } else {
                return String::new();
            }
        } else {
            break;
        }
    }
    rest.split(|c: char| !c.is_ascii_alphanumeric() && c != '_')
        .next()
        .unwrap_or("")
        .to_ascii_uppercase()
}

#[uniffi::export]
pub fn split_sql_statements(engine: NativeEngineKind, sql: String) -> Vec<String> {
    if !matches!(
        engine,
        NativeEngineKind::MySql | NativeEngineKind::MariaDb | NativeEngineKind::PostgreSql
    ) {
        return vec![];
    }
    sql_core::split_sql_statements_for_database(&sql, to_dbx_database_type(engine))
}

#[uniffi::export]
pub fn check_sql_risk(engine: NativeEngineKind, sql: String) -> Option<String> {
    if matches!(engine, NativeEngineKind::Redis) {
        return None;
    }
    let db_type = to_dbx_database_type(engine);
    let statements = sql_core::split_sql_statements_for_database(&sql, db_type);
    for stmt in statements {
        let trimmed = stmt.trim();
        if trimmed.is_empty() {
            continue;
        }
        let risk = sql_risk::classify_sql_risk_for_database(trimmed, db_type).ok();
        let is_dangerous = sql_risk::is_dangerous_sql_for_database(trimmed, db_type);
        let leading = leading_keyword_upper(trimmed);

        match risk {
            Some(sql_risk::SqlRisk::ReadOnly) => continue,
            Some(sql_risk::SqlRisk::Write) => {
                if is_dangerous {
                    if leading == "DELETE" {
                        return Some("检测到不带有效 WHERE 条件的 DELETE 语句，将删除整张表或大量数据。".to_string());
                    }
                    if leading == "UPDATE" {
                        return Some("检测到不带有效 WHERE 条件的 UPDATE 语句，将修改整张表或大量数据。".to_string());
                    }
                    return Some("检测到高风险批量写操作，可能会影响大量数据。".to_string());
                }
            }
            Some(sql_risk::SqlRisk::Ddl) | None => {
                if leading == "DROP" {
                    return Some("检测到 DROP 删除数据库/表/对象语句，执行后数据将无法恢复。".to_string());
                }
                if leading == "TRUNCATE" {
                    return Some("检测到 TRUNCATE 清空表语句，将删除整张表的全部数据。".to_string());
                }
            }
            Some(sql_risk::SqlRisk::Transaction) => {}
        }
    }
    None
}

fn format_mysql_tx_error(err: mysql_driver::MySqlTransactionError) -> String {
    match err {
        mysql_driver::MySqlTransactionError::Server { code, message, state } => {
            format!("ERROR {code} ({state}): {message}")
        }
        mysql_driver::MySqlTransactionError::Transport(message) => message,
    }
}

impl DbxNativeEngine {
    async fn get_entry(&self, connection_id: &str) -> Result<Arc<ActiveConnectionEntry>, DbxError> {
        let guard = self.pools.read().await;
        guard
            .get(connection_id)
            .cloned()
            .ok_or_else(|| DbxError::NotConnected {
                connection_id: connection_id.to_string(),
            })
    }

    async fn get_pg_pool(
        entry: &ActiveConnectionEntry,
        database: Option<&str>,
    ) -> Result<deadpool_postgres::Pool, DbxError> {
        let ActivePool::PostgreSql { default_db, pools } = &entry.pool else {
            return Err(DbxError::Unsupported {
                message: "Expected PostgreSQL connection".into(),
            });
        };

        let target_db = database
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(default_db.as_str());

        {
            let guard = pools.read().await;
            if let Some(pool) = guard.get(target_db) {
                return Ok(pool.clone());
            }
        }

        let url = build_connection_url(
            &entry.config,
            &entry.effective_host,
            entry.effective_port,
            Some(target_db),
        );
        let new_pool = pg_driver::connect(&url, Duration::from_secs(10))
            .await
            .map_err(|e| DbxError::Connection { message: e })?;

        let mut guard = pools.write().await;
        let pool = guard.entry(target_db.to_string()).or_insert(new_pool).clone();
        Ok(pool)
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl DbxNativeEngine {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            pools: RwLock::new(HashMap::new()),
        })
    }

    pub async fn connect(&self, config: NativeConnectionConfig) -> Result<String, DbxError> {
        let (eff_host, eff_port, tunnel) = resolve_endpoint(&config).await?;
        let url = build_connection_url(&config, &eff_host, eff_port, None);
        let timeout = Duration::from_secs(10);

        let pool = match config.engine {
            NativeEngineKind::MySql | NativeEngineKind::MariaDb => {
                let p = mysql_driver::connect(&url, timeout)
                    .await
                    .map_err(|e| DbxError::Connection { message: e })?;
                ActivePool::MySql(p)
            }
            NativeEngineKind::PostgreSql => {
                let default_db = config
                    .database
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("postgres")
                    .to_string();
                let p = pg_driver::connect(&url, timeout)
                    .await
                    .map_err(|e| DbxError::Connection { message: e })?;
                let mut map = HashMap::new();
                map.insert(default_db.clone(), p);
                ActivePool::PostgreSql {
                    default_db,
                    pools: RwLock::new(map),
                }
            }
            NativeEngineKind::Redis => {
                let conn = redis_driver::connect(&url, timeout)
                    .await
                    .map_err(|e| DbxError::Connection { message: e })?;
                ActivePool::Redis(tokio::sync::Mutex::new(conn))
            }
        };

        let entry = Arc::new(ActiveConnectionEntry {
            config: config.clone(),
            effective_host: eff_host,
            effective_port: eff_port,
            pool,
            _tunnel: tunnel,
        });

        self.pools.write().await.insert(config.id.clone(), entry);
        Ok(format!("Connected to {}", config.name))
    }

    pub async fn disconnect(&self, connection_id: String) {
        self.pools.write().await.remove(&connection_id);
    }

    pub async fn test_connection(&self, config: NativeConnectionConfig) -> Result<String, DbxError> {
        let (eff_host, eff_port, _tunnel) = resolve_endpoint(&config).await?;
        let url = build_connection_url(&config, &eff_host, eff_port, None);
        let timeout = Duration::from_secs(8);
        match config.engine {
            NativeEngineKind::MySql | NativeEngineKind::MariaDb => {
                let pool = mysql_driver::connect(&url, timeout)
                    .await
                    .map_err(|e| DbxError::Connection { message: e })?;
                let dbs = mysql_driver::list_databases(&pool)
                    .await
                    .map_err(|e| DbxError::Connection { message: e })?;
                Ok(format!("OK ({} databases)", dbs.len()))
            }
            NativeEngineKind::PostgreSql => {
                let pool = pg_driver::connect(&url, timeout)
                    .await
                    .map_err(|e| DbxError::Connection { message: e })?;
                let dbs = pg_driver::list_databases(&pool)
                    .await
                    .map_err(|e| DbxError::Connection { message: e })?;
                Ok(format!("OK ({} databases)", dbs.len()))
            }
            NativeEngineKind::Redis => {
                let mut conn = redis_driver::connect(&url, timeout)
                    .await
                    .map_err(|e| DbxError::Connection { message: e })?;
                let dbs = redis_driver::list_databases(&mut conn)
                    .await
                    .map_err(|e| DbxError::Connection { message: e })?;
                Ok(format!("OK ({} Redis DBs)", dbs.len()))
            }
        }
    }

    pub async fn list_databases(&self, connection_id: String) -> Result<Vec<NativeDatabaseInfo>, DbxError> {
        let entry = self.get_entry(&connection_id).await?;

        match &entry.pool {
            ActivePool::MySql(p) => {
                let dbs = mysql_driver::list_databases(p)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                Ok(dbs
                    .into_iter()
                    .map(|d| NativeDatabaseInfo {
                        name: d.name,
                        size_bytes: d.size_bytes,
                        comment: d.comment,
                    })
                    .collect())
            }
            ActivePool::PostgreSql { default_db, .. } => {
                let p = Self::get_pg_pool(&entry, Some(default_db.as_str())).await?;
                let dbs = pg_driver::list_databases(&p)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                Ok(dbs
                    .into_iter()
                    .map(|d| NativeDatabaseInfo {
                        name: d.name,
                        size_bytes: d.size_bytes,
                        comment: d.comment,
                    })
                    .collect())
            }
            ActivePool::Redis(conn) => {
                let mut c = conn.lock().await;
                let dbs = redis_driver::list_databases(&mut *c)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                Ok(dbs
                    .into_iter()
                    .map(|d| NativeDatabaseInfo {
                        name: format!("db{}", d.db),
                        size_bytes: d.keys.map(|k| k as i64),
                        comment: None,
                    })
                    .collect())
            }
        }
    }

    pub async fn list_schemas(&self, connection_id: String, database: String) -> Result<Vec<String>, DbxError> {
        let entry = self.get_entry(&connection_id).await?;

        match &entry.pool {
            ActivePool::PostgreSql { .. } => {
                let p = Self::get_pg_pool(&entry, Some(&database)).await?;
                pg_driver::list_schemas(&p)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            _ => Ok(Vec::new()),
        }
    }

    pub async fn list_tables(
        &self,
        connection_id: String,
        database: String,
        schema: Option<String>,
    ) -> Result<Vec<NativeTableInfo>, DbxError> {
        let entry = self.get_entry(&connection_id).await?;

        let tables = match &entry.pool {
            ActivePool::MySql(p) => mysql_driver::list_tables(p, &database)
                .await
                .map_err(|e| DbxError::Query { message: e })?,
            ActivePool::PostgreSql { .. } => {
                let p = Self::get_pg_pool(&entry, Some(&database)).await?;
                let target_schema = schema
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("public");
                pg_driver::list_tables(&p, target_schema)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?
            }
            ActivePool::Redis(_) => {
                return Err(DbxError::Unsupported {
                    message: "Redis does not have tables; use redis_scan_keys".into(),
                })
            }
        };

        Ok(tables
            .into_iter()
            .map(|t| NativeTableInfo {
                name: t.name,
                table_type: t.table_type,
                comment: t.comment,
            })
            .collect())
    }

    pub async fn list_database_objects(
        &self,
        connection_id: String,
        database: String,
        schema: Option<String>,
    ) -> Result<Vec<NativeDatabaseObject>, DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        let mut objects: Vec<NativeDatabaseObject> = Vec::new();

        match &entry.pool {
            ActivePool::MySql(p) => {
                let db_esc = escape_sql_str(&database);
                // 1. Tables & Views
                let tables_sql = format!(
                    "SELECT TABLE_NAME, TABLE_TYPE, ENGINE, TABLE_ROWS, TABLE_COMMENT, \
                     COALESCE(DATA_LENGTH, 0) + COALESCE(INDEX_LENGTH, 0) AS SIZE_BYTES, \
                     DATE_FORMAT(CREATE_TIME, '%Y-%m-%d %H:%i:%s') AS CREATED_AT, \
                     DATE_FORMAT(UPDATE_TIME, '%Y-%m-%d %H:%i:%s') AS UPDATED_AT, \
                     TABLE_COLLATION \
                     FROM information_schema.TABLES \
                     WHERE TABLE_SCHEMA = '{db_esc}' \
                     ORDER BY TABLE_NAME"
                );
                if let Ok(res) = mysql_driver::execute_query(p, &tables_sql, false).await {
                    for row in &res.rows {
                        let name = row.first().and_then(json_cell_to_display).unwrap_or_default();
                        if name.is_empty() {
                            continue;
                        }
                        let raw_type = row
                            .get(1)
                            .and_then(json_cell_to_display)
                            .unwrap_or_default()
                            .to_uppercase();
                        let obj_type = if raw_type.contains("VIEW") { "VIEW" } else { "TABLE" }.to_string();
                        objects.push(NativeDatabaseObject {
                            name,
                            object_type: obj_type,
                            engine: row.get(2).and_then(json_cell_to_display).filter(|s| !s.is_empty()),
                            row_count: row.get(3).and_then(json_cell_to_i64),
                            comment: row.get(4).and_then(json_cell_to_display).filter(|s| !s.is_empty()),
                            size_bytes: row.get(5).and_then(json_cell_to_i64),
                            created_at: row.get(6).and_then(json_cell_to_display).filter(|s| !s.is_empty()),
                            updated_at: row.get(7).and_then(json_cell_to_display).filter(|s| !s.is_empty()),
                            collation: row.get(8).and_then(json_cell_to_display).filter(|s| !s.is_empty()),
                        });
                    }
                }

                // 2. Procedures & Functions
                let routines_sql = format!(
                    "SELECT ROUTINE_NAME, ROUTINE_TYPE, ROUTINE_COMMENT, \
                     DATE_FORMAT(CREATED, '%Y-%m-%d %H:%i:%s') AS CREATED_AT, \
                     DATE_FORMAT(LAST_ALTERED, '%Y-%m-%d %H:%i:%s') AS UPDATED_AT \
                     FROM information_schema.ROUTINES \
                     WHERE ROUTINE_SCHEMA = '{db_esc}' \
                     ORDER BY ROUTINE_NAME"
                );
                if let Ok(res) = mysql_driver::execute_query(p, &routines_sql, false).await {
                    for row in &res.rows {
                        let name = row.first().and_then(json_cell_to_display).unwrap_or_default();
                        if name.is_empty() {
                            continue;
                        }
                        let raw_type = row
                            .get(1)
                            .and_then(json_cell_to_display)
                            .unwrap_or_default()
                            .to_uppercase();
                        let obj_type = if raw_type == "FUNCTION" { "FUNCTION" } else { "PROCEDURE" }.to_string();
                        objects.push(NativeDatabaseObject {
                            name,
                            object_type: obj_type,
                            engine: None,
                            row_count: None,
                            comment: row.get(2).and_then(json_cell_to_display).filter(|s| !s.is_empty()),
                            size_bytes: None,
                            created_at: row.get(3).and_then(json_cell_to_display).filter(|s| !s.is_empty()),
                            updated_at: row.get(4).and_then(json_cell_to_display).filter(|s| !s.is_empty()),
                            collation: None,
                        });
                    }
                }

                // 3. Triggers
                let triggers_sql = format!(
                    "SELECT TRIGGER_NAME, \
                     CONCAT(ACTION_TIMING, ' ', EVENT_MANIPULATION, ' ON ', EVENT_OBJECT_TABLE) AS INFO, \
                     DATE_FORMAT(CREATED, '%Y-%m-%d %H:%i:%s') AS CREATED_AT \
                     FROM information_schema.TRIGGERS \
                     WHERE TRIGGER_SCHEMA = '{db_esc}' \
                     ORDER BY TRIGGER_NAME"
                );
                if let Ok(res) = mysql_driver::execute_query(p, &triggers_sql, false).await {
                    for row in &res.rows {
                        let name = row.first().and_then(json_cell_to_display).unwrap_or_default();
                        if name.is_empty() {
                            continue;
                        }
                        objects.push(NativeDatabaseObject {
                            name,
                            object_type: "TRIGGER".to_string(),
                            engine: None,
                            row_count: None,
                            comment: row.get(1).and_then(json_cell_to_display).filter(|s| !s.is_empty()),
                            size_bytes: None,
                            created_at: row.get(2).and_then(json_cell_to_display).filter(|s| !s.is_empty()),
                            updated_at: None,
                            collation: None,
                        });
                    }
                }

                // 4. Events
                let events_sql = format!(
                    "SELECT EVENT_NAME, STATUS, EVENT_COMMENT, \
                     DATE_FORMAT(CREATED, '%Y-%m-%d %H:%i:%s') AS CREATED_AT, \
                     DATE_FORMAT(LAST_ALTERED, '%Y-%m-%d %H:%i:%s') AS UPDATED_AT \
                     FROM information_schema.EVENTS \
                     WHERE EVENT_SCHEMA = '{db_esc}' \
                     ORDER BY EVENT_NAME"
                );
                if let Ok(res) = mysql_driver::execute_query(p, &events_sql, false).await {
                    for row in &res.rows {
                        let name = row.first().and_then(json_cell_to_display).unwrap_or_default();
                        if name.is_empty() {
                            continue;
                        }
                        objects.push(NativeDatabaseObject {
                            name,
                            object_type: "EVENT".to_string(),
                            engine: row.get(1).and_then(json_cell_to_display).filter(|s| !s.is_empty()),
                            row_count: None,
                            comment: row.get(2).and_then(json_cell_to_display).filter(|s| !s.is_empty()),
                            size_bytes: None,
                            created_at: row.get(3).and_then(json_cell_to_display).filter(|s| !s.is_empty()),
                            updated_at: row.get(4).and_then(json_cell_to_display).filter(|s| !s.is_empty()),
                            collation: None,
                        });
                    }
                }
            }
            ActivePool::PostgreSql { .. } => {
                let p = Self::get_pg_pool(&entry, Some(&database)).await?;
                let target_schema = schema
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("public");
                let schema_esc = escape_sql_str(target_schema);

                // 1. Tables & Views
                let tables_sql = format!(
                    "SELECT c.relname, c.relkind::text, \
                     CASE WHEN c.reltuples >= 0 THEN c.reltuples::bigint ELSE NULL END AS row_count, \
                     obj_description(c.oid, 'pg_class') AS comment, \
                     pg_total_relation_size(c.oid) AS size_bytes \
                     FROM pg_class c \
                     JOIN pg_namespace n ON n.oid = c.relnamespace \
                     WHERE n.nspname = '{schema_esc}' AND c.relkind IN ('r', 'p', 'v', 'm') \
                     ORDER BY c.relname"
                );
                if let Ok(res) = pg_driver::execute_query(&p, &tables_sql).await {
                    for row in &res.rows {
                        let name = row.first().and_then(json_cell_to_display).unwrap_or_default();
                        if name.is_empty() {
                            continue;
                        }
                        let relkind = row.get(1).and_then(json_cell_to_display).unwrap_or_default();
                        let obj_type = if relkind == "v" || relkind == "m" { "VIEW" } else { "TABLE" }.to_string();
                        objects.push(NativeDatabaseObject {
                            name,
                            object_type: obj_type,
                            engine: Some("PostgreSQL".to_string()),
                            row_count: row.get(2).and_then(json_cell_to_i64),
                            comment: row.get(3).and_then(json_cell_to_display).filter(|s| !s.is_empty()),
                            size_bytes: row.get(4).and_then(json_cell_to_i64),
                            created_at: None,
                            updated_at: None,
                            collation: None,
                        });
                    }
                }

                // 2. Functions & Procedures
                let procs_sql = format!(
                    "SELECT p.proname, p.prokind::text, obj_description(p.oid, 'pg_proc') \
                     FROM pg_proc p \
                     JOIN pg_namespace n ON n.oid = p.pronamespace \
                     WHERE n.nspname = '{schema_esc}' \
                     ORDER BY p.proname"
                );
                if let Ok(res) = pg_driver::execute_query(&p, &procs_sql).await {
                    for row in &res.rows {
                        let name = row.first().and_then(json_cell_to_display).unwrap_or_default();
                        if name.is_empty() {
                            continue;
                        }
                        let kind = row.get(1).and_then(json_cell_to_display).unwrap_or_default();
                        let obj_type = if kind == "p" { "PROCEDURE" } else { "FUNCTION" }.to_string();
                        objects.push(NativeDatabaseObject {
                            name,
                            object_type: obj_type,
                            engine: None,
                            row_count: None,
                            comment: row.get(2).and_then(json_cell_to_display).filter(|s| !s.is_empty()),
                            size_bytes: None,
                            created_at: None,
                            updated_at: None,
                            collation: None,
                        });
                    }
                }

                // 3. Triggers
                let triggers_sql = format!(
                    "SELECT trigger_name, action_timing || ' ' || event_manipulation || ' ON ' || event_object_table \
                     FROM information_schema.triggers \
                     WHERE trigger_schema = '{schema_esc}' \
                     ORDER BY trigger_name"
                );
                if let Ok(res) = pg_driver::execute_query(&p, &triggers_sql).await {
                    for row in &res.rows {
                        let name = row.first().and_then(json_cell_to_display).unwrap_or_default();
                        if name.is_empty() {
                            continue;
                        }
                        objects.push(NativeDatabaseObject {
                            name,
                            object_type: "TRIGGER".to_string(),
                            engine: None,
                            row_count: None,
                            comment: row.get(1).and_then(json_cell_to_display).filter(|s| !s.is_empty()),
                            size_bytes: None,
                            created_at: None,
                            updated_at: None,
                            collation: None,
                        });
                    }
                }
            }
            ActivePool::Redis(_) => {}
        }

        Ok(objects)
    }

    pub async fn get_columns(
        &self,
        connection_id: String,
        database: String,
        schema: Option<String>,
        table: String,
    ) -> Result<Vec<NativeColumnInfo>, DbxError> {
        let entry = self.get_entry(&connection_id).await?;

        let cols = match &entry.pool {
            ActivePool::MySql(p) => mysql_driver::get_columns(p, &database, &table)
                .await
                .map_err(|e| DbxError::Query { message: e })?,
            ActivePool::PostgreSql { .. } => {
                let p = Self::get_pg_pool(&entry, Some(&database)).await?;
                let target_schema = schema
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("public");
                pg_driver::get_columns(&p, target_schema, &table)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?
            }
            ActivePool::Redis(_) => return Ok(Vec::new()),
        };

        Ok(cols
            .into_iter()
            .map(|c| NativeColumnInfo {
                name: c.name,
                data_type: c.data_type,
                is_nullable: c.is_nullable,
                is_primary_key: c.is_primary_key,
                column_default: c.column_default,
                comment: c.comment,
                extra: c.extra,
            })
            .collect())
    }

    pub async fn list_table_indexes(
        &self,
        connection_id: String,
        database: String,
        schema: Option<String>,
        table: String,
    ) -> Result<Vec<NativeIndexInfo>, DbxError> {
        let entry = self.get_entry(&connection_id).await?;

        match &entry.pool {
            ActivePool::MySql(p) => {
                let db_esc = escape_sql_str(&database);
                let tbl_esc = escape_sql_str(&table);
                let sql = format!(
                    "SELECT INDEX_NAME, NON_UNIQUE, INDEX_TYPE, GROUP_CONCAT(COLUMN_NAME ORDER BY SEQ_IN_INDEX SEPARATOR ',') AS COLS \
                     FROM information_schema.STATISTICS \
                     WHERE TABLE_SCHEMA = '{db_esc}' AND TABLE_NAME = '{tbl_esc}' \
                     GROUP BY INDEX_NAME, NON_UNIQUE, INDEX_TYPE \
                     ORDER BY INDEX_NAME"
                );
                let res = mysql_driver::execute_query(p, &sql, false)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                Ok(res
                    .rows
                    .iter()
                    .filter_map(|row| {
                        let name = row.first().and_then(json_cell_to_display)?;
                        let non_unique = row.get(1).and_then(json_cell_to_i64).unwrap_or(1);
                        let index_type = row.get(2).and_then(json_cell_to_display);
                        let cols = row
                            .get(3)
                            .and_then(json_cell_to_display)
                            .map(|s| s.split(',').map(|c| c.to_string()).collect())
                            .unwrap_or_default();
                        Some(NativeIndexInfo {
                            is_primary: name.eq_ignore_ascii_case("PRIMARY"),
                            is_unique: non_unique == 0,
                            name,
                            columns: cols,
                            index_type,
                        })
                    })
                    .collect())
            }
            ActivePool::PostgreSql { .. } => {
                let p = Self::get_pg_pool(&entry, Some(&database)).await?;
                let target_schema = schema
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("public");
                let schema_esc = escape_sql_str(target_schema);
                let tbl_esc = escape_sql_str(&table);
                let sql = format!(
                    "SELECT i.relname AS index_name, ix.indisunique, ix.indisprimary, am.amname AS index_type, \
                     array_to_string(array_agg(a.attname ORDER BY x.n), ',') AS cols \
                     FROM pg_class t \
                     JOIN pg_namespace n ON n.oid = t.relnamespace \
                     JOIN pg_index ix ON t.oid = ix.indrelid \
                     JOIN pg_class i ON i.oid = ix.indexrelid \
                     JOIN pg_am am ON i.relam = am.oid \
                     JOIN LATERAL unnest(ix.indkey) WITH ORDINALITY AS x(attnum, n) ON true \
                     JOIN pg_attribute a ON a.attrelid = t.oid AND a.attnum = x.attnum \
                     WHERE n.nspname = '{schema_esc}' AND t.relname = '{tbl_esc}' \
                     GROUP BY i.relname, ix.indisunique, ix.indisprimary, am.amname \
                     ORDER BY i.relname"
                );
                let res = pg_driver::execute_query(&p, &sql)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                Ok(res
                    .rows
                    .iter()
                    .filter_map(|row| {
                        let name = row.first().and_then(json_cell_to_display)?;
                        let is_unique = row.get(1).and_then(json_cell_to_display).as_deref() == Some("true");
                        let is_primary = row.get(2).and_then(json_cell_to_display).as_deref() == Some("true");
                        let index_type = row.get(3).and_then(json_cell_to_display);
                        let cols = row
                            .get(4)
                            .and_then(json_cell_to_display)
                            .map(|s| s.split(',').map(|c| c.to_string()).collect())
                            .unwrap_or_default();
                        Some(NativeIndexInfo {
                            name,
                            columns: cols,
                            is_unique,
                            is_primary,
                            index_type,
                        })
                    })
                    .collect())
            }
            ActivePool::Redis(_) => Ok(Vec::new()),
        }
    }

    pub async fn get_table_ddl(
        &self,
        connection_id: String,
        database: String,
        schema: Option<String>,
        table: String,
    ) -> Result<String, DbxError> {
        let entry = self.get_entry(&connection_id).await?;

        match &entry.pool {
            ActivePool::MySql(p) => {
                let db_q = database.replace('`', "``");
                let tbl_q = table.replace('`', "``");
                let sql = format!("SHOW CREATE TABLE `{db_q}`.`{tbl_q}`");
                let res = mysql_driver::execute_query(p, &sql, false)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                let ddl = res
                    .rows
                    .first()
                    .and_then(|r| r.get(1))
                    .and_then(json_cell_to_display)
                    .unwrap_or_default();
                Ok(ddl)
            }
            ActivePool::PostgreSql { .. } => {
                let p = Self::get_pg_pool(&entry, Some(&database)).await?;
                let target_schema = schema
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("public");
                let cols = pg_driver::get_columns(&p, target_schema, &table)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                let mut lines = Vec::new();
                for c in &cols {
                    let mut line = format!("    {} {}", quote_pg_ident(&c.name), c.data_type);
                    if !c.is_nullable {
                        line.push_str(" NOT NULL");
                    }
                    if let Some(def) = &c.column_default {
                        line.push_str(&format!(" DEFAULT {def}"));
                    }
                    lines.push(line);
                }
                let pks: Vec<String> = cols
                    .iter()
                    .filter(|c| c.is_primary_key)
                    .map(|c| quote_pg_ident(&c.name))
                    .collect();
                if !pks.is_empty() {
                    lines.push(format!("    PRIMARY KEY ({})", pks.join(", ")));
                }

                let qualified_table = format!("{}.{}", quote_pg_ident(target_schema), quote_pg_ident(&table));
                let mut ddl = format!("CREATE TABLE {qualified_table} (\n{}\n);", lines.join(",\n"));

                let schema_esc = escape_sql_str(target_schema);
                let tbl_esc = escape_sql_str(&table);

                // Include non-primary index definitions
                let idx_sql = format!(
                    "SELECT pg_get_indexdef(i.oid) \
                     FROM pg_class t \
                     JOIN pg_namespace n ON n.oid = t.relnamespace \
                     JOIN pg_index ix ON t.oid = ix.indrelid \
                     JOIN pg_class i ON i.oid = ix.indexrelid \
                     WHERE n.nspname = '{schema_esc}' AND t.relname = '{tbl_esc}' AND NOT ix.indisprimary \
                     ORDER BY i.relname"
                );
                if let Ok(idx_res) = pg_driver::execute_query(&p, &idx_sql).await {
                    for row in &idx_res.rows {
                        if let Some(def) = row.first().and_then(json_cell_to_display) {
                            ddl.push_str(&format!("\n\n{def};"));
                        }
                    }
                }

                // Include table comment
                if let Ok(Some(tbl_comment)) = pg_driver::get_table_comment(&p, target_schema, &table).await {
                    if !tbl_comment.is_empty() {
                        ddl.push_str(&format!(
                            "\n\nCOMMENT ON TABLE {qualified_table} IS '{}';",
                            escape_sql_str(&tbl_comment)
                        ));
                    }
                }

                // Include column comments
                for c in &cols {
                    if let Some(com) = c.comment.as_deref().filter(|s| !s.is_empty()) {
                        ddl.push_str(&format!(
                            "\nCOMMENT ON COLUMN {qualified_table}.{} IS '{}';",
                            quote_pg_ident(&c.name),
                            escape_sql_str(com)
                        ));
                    }
                }

                Ok(ddl)
            }
            ActivePool::Redis(_) => Ok(String::new()),
        }
    }

    pub async fn get_object_ddl(
        &self,
        connection_id: String,
        database: String,
        schema: Option<String>,
        object_name: String,
        object_type: String,
    ) -> Result<String, DbxError> {
        let kind = object_type.trim().to_ascii_uppercase();
        if kind == "TABLE" {
            return self.get_table_ddl(connection_id, database, schema, object_name).await;
        }

        let entry = self.get_entry(&connection_id).await?;
        match &entry.pool {
            ActivePool::MySql(p) => {
                let db_q = database.replace('`', "``");
                let obj_q = object_name.replace('`', "``");
                let (sql, col_idx) = match kind.as_str() {
                    "VIEW" => (format!("SHOW CREATE VIEW `{db_q}`.`{obj_q}`"), 1usize),
                    "PROCEDURE" => (format!("SHOW CREATE PROCEDURE `{db_q}`.`{obj_q}`"), 2usize),
                    "FUNCTION" => (format!("SHOW CREATE FUNCTION `{db_q}`.`{obj_q}`"), 2usize),
                    "TRIGGER" => (format!("SHOW CREATE TRIGGER `{db_q}`.`{obj_q}`"), 2usize),
                    "EVENT" => (format!("SHOW CREATE EVENT `{db_q}`.`{obj_q}`"), 3usize),
                    _ => {
                        return Err(DbxError::Unsupported {
                            message: format!("Unsupported object type: {object_type}"),
                        })
                    }
                };
                let res = mysql_driver::execute_query(p, &sql, false)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                let ddl = res
                    .rows
                    .first()
                    .and_then(|r| r.get(col_idx))
                    .and_then(json_cell_to_display)
                    .unwrap_or_default();
                Ok(ddl)
            }
            ActivePool::PostgreSql { .. } => {
                let p = Self::get_pg_pool(&entry, Some(&database)).await?;
                let target_schema = schema
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("public");
                let schema_esc = escape_sql_str(target_schema);
                let obj_esc = escape_sql_str(&object_name);

                let sql = match kind.as_str() {
                    "VIEW" => format!(
                        "SELECT CASE WHEN c.relkind = 'm' THEN 'CREATE MATERIALIZED VIEW ' ELSE 'CREATE OR REPLACE VIEW ' END \
                         || quote_ident(n.nspname) || '.' || quote_ident(c.relname) || E' AS\\n' || pg_get_viewdef(c.oid, true) \
                         FROM pg_class c \
                         JOIN pg_namespace n ON n.oid = c.relnamespace \
                         WHERE n.nspname = '{schema_esc}' AND c.relname = '{obj_esc}' \
                         LIMIT 1"
                    ),
                    "FUNCTION" | "PROCEDURE" => format!(
                        "SELECT pg_get_functiondef(p.oid) \
                         FROM pg_proc p \
                         JOIN pg_namespace n ON n.oid = p.pronamespace \
                         WHERE n.nspname = '{schema_esc}' AND p.proname = '{obj_esc}' \
                         LIMIT 1"
                    ),
                    "TRIGGER" => format!(
                        "SELECT pg_get_triggerdef(t.oid, true) \
                         FROM pg_trigger t \
                         JOIN pg_class c ON c.oid = t.tgrelid \
                         JOIN pg_namespace n ON n.oid = c.relnamespace \
                         WHERE n.nspname = '{schema_esc}' AND t.tgname = '{obj_esc}' AND NOT t.tgisinternal \
                         LIMIT 1"
                    ),
                    _ => {
                        return Err(DbxError::Unsupported {
                            message: format!("Unsupported PostgreSQL object type: {object_type}"),
                        })
                    }
                };
                let res = pg_driver::execute_query(&p, &sql)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                Ok(res
                    .rows
                    .first()
                    .and_then(|r| r.first())
                    .and_then(json_cell_to_display)
                    .unwrap_or_default())
            }
            ActivePool::Redis(_) => Ok(String::new()),
        }
    }

    pub async fn execute_sql(
        &self,
        connection_id: String,
        sql: String,
        database: Option<String>,
        schema: Option<String>,
    ) -> Result<NativeQueryResult, DbxError> {
        let entry = self.get_entry(&connection_id).await?;

        let result = match &entry.pool {
            ActivePool::MySql(p) => {
                if let Some(db) = database.as_deref().filter(|s| !s.is_empty()) {
                    let mut conn = p
                        .get_conn()
                        .await
                        .map_err(|e| DbxError::Connection { message: e.to_string() })?;
                    mysql_driver::select_session_database(&mut conn, db)
                        .await
                        .map_err(|e| DbxError::Query { message: e })?;
                    mysql_driver::execute_query_on_conn_with_max_rows(
                        &mut conn,
                        &sql,
                        false,
                        Some(10_000),
                        mysql_driver::MySqlQueryDialect::default(),
                    )
                    .await
                    .map_err(|e| DbxError::Query { message: e })?
                } else {
                    mysql_driver::execute_query(p, &sql, false)
                        .await
                        .map_err(|e| DbxError::Query { message: e })?
                }
            }
            ActivePool::PostgreSql { .. } => {
                let p = Self::get_pg_pool(&entry, database.as_deref()).await?;
                if let Some(s) = schema.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    pg_driver::execute_query_with_schema(&p, s, &sql)
                        .await
                        .map_err(|e| DbxError::Query { message: e })?
                } else {
                    pg_driver::execute_query(&p, &sql)
                        .await
                        .map_err(|e| DbxError::Query { message: e })?
                }
            }
            ActivePool::Redis(_) => {
                return Err(DbxError::Unsupported {
                    message: "Use redis_execute_command for Redis connections".into(),
                })
            }
        };

        Ok(NativeQueryResult {
            columns: result.columns,
            column_types: result.column_types,
            rows_json: result
                .rows
                .iter()
                .map(|r| r.iter().map(json_cell_to_display).collect())
                .collect(),
            affected_rows: result.affected_rows,
            execution_time_ms: result.execution_time_ms as u64,
        })
    }

    pub async fn execute_sql_transaction(
        &self,
        connection_id: String,
        statements: Vec<String>,
        database: Option<String>,
        schema: Option<String>,
    ) -> Result<u64, DbxError> {
        let non_empty: Vec<String> = statements
            .into_iter()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect();
        if non_empty.is_empty() {
            return Ok(0);
        }

        let entry = self.get_entry(&connection_id).await?;
        match &entry.pool {
            ActivePool::MySql(p) => {
                let mut conn = p
                    .get_conn()
                    .await
                    .map_err(|e| DbxError::Connection { message: e.to_string() })?;
                if let Some(db) = database.as_deref().filter(|s| !s.is_empty()) {
                    mysql_driver::select_session_database(&mut conn, db)
                        .await
                        .map_err(|e| DbxError::Query { message: e })?;
                }
                mysql_driver::execute_transaction_statement_on_conn(&mut conn, "START TRANSACTION", None)
                    .await
                    .map_err(|e| DbxError::Query {
                        message: format_mysql_tx_error(e),
                    })?;

                let mut total_affected = 0u64;
                for stmt in &non_empty {
                    match mysql_driver::execute_transaction_statement_on_conn(&mut conn, stmt, Some(10_000)).await {
                        Ok(exec) => {
                            total_affected = total_affected.saturating_add(exec.result.affected_rows);
                        }
                        Err(err) => {
                            let _ = mysql_driver::rollback_open_transaction(&mut conn).await;
                            return Err(DbxError::Query {
                                message: format_mysql_tx_error(err),
                            });
                        }
                    }
                }

                if let Err(err) = mysql_driver::execute_transaction_statement_on_conn(&mut conn, "COMMIT", None).await {
                    let _ = mysql_driver::rollback_open_transaction(&mut conn).await;
                    return Err(DbxError::Query {
                        message: format_mysql_tx_error(err),
                    });
                }
                Ok(total_affected)
            }
            ActivePool::PostgreSql { .. } => {
                let p = Self::get_pg_pool(&entry, database.as_deref()).await?;
                let client = pg_driver::checkout_postgres_client(&p, None, Duration::from_secs(10))
                    .await
                    .map_err(|e| DbxError::Connection { message: e })?;

                client
                    .batch_execute("BEGIN")
                    .await
                    .map_err(|e| DbxError::Query {
                        message: pg_driver::pg_error_to_string_plain(e),
                    })?;

                if let Some(s) = schema.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    let set_path = pg_driver::postgres_set_search_path_sql(
                        s,
                        pg_driver::PostgresSearchPathContext::LocalTransaction,
                    );
                    if let Err(err) = client.batch_execute(&set_path).await {
                        let _ = client.batch_execute("ROLLBACK").await;
                        return Err(DbxError::Query {
                            message: pg_driver::pg_error_to_string_plain(err),
                        });
                    }
                }

                let mut total_affected = 0u64;
                for stmt in &non_empty {
                    match client.execute(stmt.as_str(), &[]).await {
                        Ok(affected) => {
                            total_affected = total_affected.saturating_add(affected);
                        }
                        Err(err) => {
                            let _ = client.batch_execute("ROLLBACK").await;
                            return Err(DbxError::Query {
                                message: pg_driver::pg_error_to_string_plain(err),
                            });
                        }
                    }
                }

                if let Err(err) = client.batch_execute("COMMIT").await {
                    let _ = client.batch_execute("ROLLBACK").await;
                    return Err(DbxError::Query {
                        message: pg_driver::pg_error_to_string_plain(err),
                    });
                }
                Ok(total_affected)
            }
            ActivePool::Redis(_) => Err(DbxError::Unsupported {
                message: "Transactions via SQL are not supported for Redis".into(),
            }),
        }
    }

    pub async fn redis_scan_keys(
        &self,
        connection_id: String,
        db_index: u32,
        cursor: u64,
        pattern: String,
        count: u32,
    ) -> Result<NativeRedisScanPage, DbxError> {
        let entry = self.get_entry(&connection_id).await?;

        match &entry.pool {
            ActivePool::Redis(conn) => {
                let mut c = conn.lock().await;
                redis_driver::select_db(&mut *c, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                let page = redis_driver::scan_keys_page(&mut *c, cursor, &pattern, count as usize)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                Ok(NativeRedisScanPage {
                    next_cursor: page.cursor,
                    keys: page
                        .keys
                        .into_iter()
                        .map(|k| NativeRedisKey {
                            key: k.key_display,
                            key_type: k.key_type,
                            ttl: k.ttl,
                        })
                        .collect(),
                })
            }
            _ => Err(DbxError::Unsupported {
                message: "redis_scan_keys is only valid for Redis connections".into(),
            }),
        }
    }

    pub async fn redis_delete_key(
        &self,
        connection_id: String,
        db_index: u32,
        key: String,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;

        match &entry.pool {
            ActivePool::Redis(conn) => {
                let mut c = conn.lock().await;
                redis_driver::select_db(&mut *c, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::delete_key(&mut *c, key.as_bytes())
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            _ => Err(DbxError::Unsupported {
                message: "redis_delete_key is only valid for Redis connections".into(),
            }),
        }
    }

    pub async fn redis_rename_key(
        &self,
        connection_id: String,
        db_index: u32,
        old_key: String,
        new_key: String,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;

        match &entry.pool {
            ActivePool::Redis(conn) => {
                let mut c = conn.lock().await;
                redis_driver::select_db(&mut *c, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::rename_key(&mut *c, old_key.as_bytes(), new_key.as_bytes())
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            _ => Err(DbxError::Unsupported {
                message: "redis_rename_key is only valid for Redis connections".into(),
            }),
        }
    }

    pub async fn redis_flush_db(&self, connection_id: String, db_index: u32) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;

        match &entry.pool {
            ActivePool::Redis(conn) => {
                let mut c = conn.lock().await;
                redis_driver::select_db(&mut *c, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::flush_db(&mut *c)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            _ => Err(DbxError::Unsupported {
                message: "redis_flush_db is only valid for Redis connections".into(),
            }),
        }
    }

    pub async fn redis_get_value(
        &self,
        connection_id: String,
        db_index: u32,
        key: String,
    ) -> Result<NativeRedisValueDetail, DbxError> {
        let entry = self.get_entry(&connection_id).await?;

        match &entry.pool {
            ActivePool::Redis(conn) => {
                let mut c = conn.lock().await;
                redis_driver::select_db(&mut *c, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                let val = redis_driver::get_value(&mut *c, key.as_bytes())
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;

                let mut entries = Vec::new();
                let value_text = match &val.data {
                    redis_driver::RedisValueData::String { content, .. } => decode_redis_blob(content),
                    redis_driver::RedisValueData::Json { value } => value.clone(),
                    redis_driver::RedisValueData::Hash { items, .. } => {
                        let mut obj = serde_json::Map::new();
                        for item in items {
                            let f = decode_redis_blob(&item.field);
                            let v = decode_redis_blob(&item.value);
                            obj.insert(f.clone(), serde_json::Value::String(v.clone()));
                            entries.push(NativeRedisEntry {
                                field: Some(f),
                                value: v,
                                score: None,
                                index: None,
                            });
                        }
                        serde_json::to_string_pretty(&serde_json::Value::Object(obj)).unwrap_or_default()
                    }
                    redis_driver::RedisValueData::List { items, .. } => {
                        let mut arr = Vec::new();
                        for item in items {
                            let v = decode_redis_blob(&item.value);
                            arr.push(serde_json::Value::String(v.clone()));
                            entries.push(NativeRedisEntry {
                                field: None,
                                value: v,
                                score: None,
                                index: Some(item.index as i64),
                            });
                        }
                        serde_json::to_string_pretty(&serde_json::Value::Array(arr)).unwrap_or_default()
                    }
                    redis_driver::RedisValueData::Set { items, .. } => {
                        let mut arr = Vec::new();
                        for item in items {
                            let v = decode_redis_blob(&item.member);
                            arr.push(serde_json::Value::String(v.clone()));
                            entries.push(NativeRedisEntry {
                                field: None,
                                value: v,
                                score: None,
                                index: None,
                            });
                        }
                        serde_json::to_string_pretty(&serde_json::Value::Array(arr)).unwrap_or_default()
                    }
                    redis_driver::RedisValueData::Zset { items, .. } => {
                        let mut arr = Vec::new();
                        for item in items {
                            let v = decode_redis_blob(&item.member);
                            let s = item.score.parse::<f64>().ok();
                            arr.push(serde_json::json!({
                                "member": v,
                                "score": item.score,
                            }));
                            entries.push(NativeRedisEntry {
                                field: None,
                                value: v,
                                score: s,
                                index: None,
                            });
                        }
                        serde_json::to_string_pretty(&serde_json::Value::Array(arr)).unwrap_or_default()
                    }
                    other => serde_json::to_string_pretty(other).unwrap_or_else(|_| format!("{other:?}")),
                };

                Ok(NativeRedisValueDetail {
                    key: val.key_display,
                    redis_type: val.redis_type,
                    ttl: val.ttl,
                    value_text,
                    entries,
                })
            }
            _ => Err(DbxError::Unsupported {
                message: "redis_get_value is only valid for Redis connections".into(),
            }),
        }
    }

    pub async fn redis_set_string(
        &self,
        connection_id: String,
        db_index: u32,
        key: String,
        value: String,
        ttl: Option<i64>,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;

        match &entry.pool {
            ActivePool::Redis(conn) => {
                let mut c = conn.lock().await;
                redis_driver::select_db(&mut *c, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::set_string(&mut *c, key.as_bytes(), &value, ttl)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            _ => Err(DbxError::Unsupported {
                message: "redis_set_string is only valid for Redis connections".into(),
            }),
        }
    }

    pub async fn redis_set_ttl(
        &self,
        connection_id: String,
        db_index: u32,
        key: String,
        ttl: i64,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;

        match &entry.pool {
            ActivePool::Redis(conn) => {
                let mut c = conn.lock().await;
                redis_driver::select_db(&mut *c, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::set_ttl(&mut *c, key.as_bytes(), ttl)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            _ => Err(DbxError::Unsupported {
                message: "redis_set_ttl is only valid for Redis connections".into(),
            }),
        }
    }

    pub async fn redis_hash_set(
        &self,
        connection_id: String,
        db_index: u32,
        key: String,
        field: String,
        value: String,
        ttl: Option<i64>,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        match &entry.pool {
            ActivePool::Redis(conn) => {
                let mut c = conn.lock().await;
                redis_driver::select_db(&mut *c, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::hash_set(&mut *c, key.as_bytes(), &field, &value, ttl)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            _ => Err(DbxError::Unsupported {
                message: "redis_hash_set is only valid for Redis connections".into(),
            }),
        }
    }

    pub async fn redis_hash_del(
        &self,
        connection_id: String,
        db_index: u32,
        key: String,
        field: String,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        match &entry.pool {
            ActivePool::Redis(conn) => {
                let mut c = conn.lock().await;
                redis_driver::select_db(&mut *c, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::hash_del(&mut *c, key.as_bytes(), &field)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            _ => Err(DbxError::Unsupported {
                message: "redis_hash_del is only valid for Redis connections".into(),
            }),
        }
    }

    pub async fn redis_list_push(
        &self,
        connection_id: String,
        db_index: u32,
        key: String,
        value: String,
        ttl: Option<i64>,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        match &entry.pool {
            ActivePool::Redis(conn) => {
                let mut c = conn.lock().await;
                redis_driver::select_db(&mut *c, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::list_push(
                    &mut *c,
                    key.as_bytes(),
                    &value,
                    ttl,
                    redis_driver::ListPushSide::Right,
                )
                .await
                .map_err(|e| DbxError::Query { message: e })
            }
            _ => Err(DbxError::Unsupported {
                message: "redis_list_push is only valid for Redis connections".into(),
            }),
        }
    }

    pub async fn redis_list_set(
        &self,
        connection_id: String,
        db_index: u32,
        key: String,
        index: i64,
        value: String,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        match &entry.pool {
            ActivePool::Redis(conn) => {
                let mut c = conn.lock().await;
                redis_driver::select_db(&mut *c, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::list_set(&mut *c, key.as_bytes(), index, &value)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            _ => Err(DbxError::Unsupported {
                message: "redis_list_set is only valid for Redis connections".into(),
            }),
        }
    }

    pub async fn redis_list_remove(
        &self,
        connection_id: String,
        db_index: u32,
        key: String,
        index: i64,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        match &entry.pool {
            ActivePool::Redis(conn) => {
                let mut c = conn.lock().await;
                redis_driver::select_db(&mut *c, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::list_remove(&mut *c, key.as_bytes(), index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            _ => Err(DbxError::Unsupported {
                message: "redis_list_remove is only valid for Redis connections".into(),
            }),
        }
    }

    pub async fn redis_set_add(
        &self,
        connection_id: String,
        db_index: u32,
        key: String,
        member: String,
        ttl: Option<i64>,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        match &entry.pool {
            ActivePool::Redis(conn) => {
                let mut c = conn.lock().await;
                redis_driver::select_db(&mut *c, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::set_add(&mut *c, key.as_bytes(), &member, ttl)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            _ => Err(DbxError::Unsupported {
                message: "redis_set_add is only valid for Redis connections".into(),
            }),
        }
    }

    pub async fn redis_set_remove(
        &self,
        connection_id: String,
        db_index: u32,
        key: String,
        member: String,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        match &entry.pool {
            ActivePool::Redis(conn) => {
                let mut c = conn.lock().await;
                redis_driver::select_db(&mut *c, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::set_remove(&mut *c, key.as_bytes(), &member)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            _ => Err(DbxError::Unsupported {
                message: "redis_set_remove is only valid for Redis connections".into(),
            }),
        }
    }

    pub async fn redis_zadd(
        &self,
        connection_id: String,
        db_index: u32,
        key: String,
        member: String,
        score: f64,
        ttl: Option<i64>,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        match &entry.pool {
            ActivePool::Redis(conn) => {
                let mut c = conn.lock().await;
                redis_driver::select_db(&mut *c, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::zadd(&mut *c, key.as_bytes(), &member, score, ttl)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            _ => Err(DbxError::Unsupported {
                message: "redis_zadd is only valid for Redis connections".into(),
            }),
        }
    }

    pub async fn redis_zrem(
        &self,
        connection_id: String,
        db_index: u32,
        key: String,
        member: String,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        match &entry.pool {
            ActivePool::Redis(conn) => {
                let mut c = conn.lock().await;
                redis_driver::select_db(&mut *c, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::zrem(&mut *c, key.as_bytes(), &member)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            _ => Err(DbxError::Unsupported {
                message: "redis_zrem is only valid for Redis connections".into(),
            }),
        }
    }

    pub async fn redis_execute_command(
        &self,
        connection_id: String,
        db_index: u32,
        command: String,
    ) -> Result<String, DbxError> {
        let entry = self.get_entry(&connection_id).await?;

        match &entry.pool {
            ActivePool::Redis(conn) => {
                let mut c = conn.lock().await;
                let res = redis_driver::execute_console_command(&mut *c, db_index, &command, false)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                let rendered = match res.value {
                    serde_json::Value::String(s) => s,
                    other => serde_json::to_string_pretty(&other).unwrap_or_else(|_| other.to_string()),
                };
                Ok(rendered)
            }
            _ => Err(DbxError::Unsupported {
                message: "redis_execute_command is only valid for Redis connections".into(),
            }),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_config(engine: NativeEngineKind, use_tls: bool, database: Option<&str>) -> NativeConnectionConfig {
        NativeConnectionConfig {
            id: "test-1".to_string(),
            name: "Test".to_string(),
            engine,
            host: "db.example.com".to_string(),
            port: 3306,
            username: "admin".to_string(),
            password: "p@ss".to_string(),
            database: database.map(|s| s.to_string()),
            use_tls,
            ssh_tunnel: None,
        }
    }

    #[test]
    fn mysql_url_includes_ssl_mode_when_tls_enabled() {
        let cfg = sample_config(NativeEngineKind::MySql, true, Some("app"));
        let url = build_connection_url(&cfg, "127.0.0.1", 13306, None);
        assert_eq!(url, "mysql://admin:p%40ss@127.0.0.1:13306/app?ssl-mode=required");

        let plain_cfg = sample_config(NativeEngineKind::MariaDb, false, None);
        let plain_url = build_connection_url(&plain_cfg, "127.0.0.1", 3306, None);
        assert_eq!(plain_url, "mysql://admin:p%40ss@127.0.0.1:3306");
    }

    #[test]
    fn postgres_url_respects_database_override_and_tls() {
        let cfg = sample_config(NativeEngineKind::PostgreSql, true, Some("postgres"));
        let url = build_connection_url(&cfg, "db.example.com", 5432, Some("analytics"));
        assert_eq!(url, "postgres://admin:p%40ss@db.example.com:5432/analytics?sslmode=require");
    }

    #[test]
    fn split_sql_statements_handles_quotes_and_comments() {
        let sql = "SELECT 'a;b' FROM t; -- comment ;\nUPDATE t SET x = 1 WHERE id = 2;";
        let stmts = split_sql_statements(NativeEngineKind::MySql, sql.to_string());
        assert_eq!(stmts.len(), 2);
        assert_eq!(stmts[0], "SELECT 'a;b' FROM t");
    }

    #[test]
    fn check_sql_risk_flags_dangerous_statements_and_allows_safe_ones() {
        assert!(check_sql_risk(NativeEngineKind::MySql, "SELECT * FROM users".to_string()).is_none());
        assert!(check_sql_risk(NativeEngineKind::MySql, "DELETE FROM users WHERE id = 1".to_string()).is_none());
        assert!(check_sql_risk(NativeEngineKind::MySql, "SELECT 'DROP TABLE users'".to_string()).is_none());
        assert!(check_sql_risk(NativeEngineKind::MySql, "DELETE FROM users".to_string()).is_some());
        assert!(check_sql_risk(NativeEngineKind::PostgreSql, "UPDATE users SET active = false".to_string()).is_some());
        assert!(check_sql_risk(NativeEngineKind::MySql, "DROP TABLE users;".to_string()).is_some());
        assert!(check_sql_risk(NativeEngineKind::PostgreSql, "TRUNCATE TABLE logs;".to_string()).is_some());
    }
}
