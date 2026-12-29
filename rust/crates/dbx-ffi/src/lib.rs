mod sqlite_driver;
mod ssh_tunnel;

use dbx_driver_mysql::mysql as mysql_driver;
use dbx_driver_postgres as pg_driver;
use dbx_driver_redis as redis_driver;
use dbx_driver_support::execution;
use dbx_sql_core::{query_execution_sql, sql as sql_core, sql_risk};
use dbx_types::models::connection::DatabaseType;
use percent_encoding::{utf8_percent_encode, NON_ALPHANUMERIC};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::RwLock;
use tokio_util::sync::CancellationToken;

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
    #[error("SSH host key verification required for {host}:{port} ({fingerprint})")]
    SshHostKeyUntrusted {
        host: String,
        port: u16,
        algorithm: String,
        fingerprint: String,
        public_key_openssh: String,
        previous_fingerprint: Option<String>,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum NativeEngineKind {
    MySql,
    MariaDb,
    PostgreSql,
    Sqlite,
    Redis,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum NativeRedisMode {
    Standalone,
    Cluster,
    Sentinel,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct NativeRedisPubSubMessage {
    pub channel: String,
    pub pattern: Option<String>,
    pub payload: String,
    pub timestamp_ms: u64,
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
    pub redis_mode: Option<NativeRedisMode>,
    pub redis_nodes: Option<String>,
    pub redis_sentinel_master: Option<String>,
    pub redis_sentinel_password: Option<String>,
    pub tls_mode: Option<String>,
    pub tls_insecure: Option<bool>,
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
pub struct NativeForeignKeyInfo {
    pub name: String,
    pub columns: Vec<String>,
    pub referenced_schema: Option<String>,
    pub referenced_table: String,
    pub referenced_columns: Vec<String>,
    pub on_delete: String,
    pub on_update: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct NativeQueryResult {
    pub columns: Vec<String>,
    pub column_types: Vec<String>,
    /// Rows encoded as optional strings for zero-loss Swift interop (None -> NULL)
    pub rows_json: Vec<Vec<Option<String>>>,
    pub affected_rows: u64,
    pub execution_time_ms: u64,
    pub truncated: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct NativeRedisKey {
    pub key: String,
    pub key_raw_base64: String,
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
    pub key_raw_base64: String,
    pub redis_type: String,
    pub ttl: i64,
    pub value_text: String,
    pub entries: Vec<NativeRedisEntry>,
    pub is_binary: bool,
    pub raw_base64: Option<String>,
    pub truncated: bool,
    pub total_bytes: Option<u64>,
    pub total_count: Option<u64>,
}

const MAX_PG_POOLS_PER_CONNECTION: usize = 8;
const MAX_REDIS_DB_CONNS_PER_CONNECTION: usize = 16;
const DEFAULT_MAX_RESULT_BYTES: usize = 64 * 1024 * 1024;
const MAX_PUBSUB_BUFFER_MESSAGES: usize = 500;
const MAX_PUBSUB_BUFFER_BYTES: usize = 16 * 1024 * 1024;

struct PgPoolEntry {
    pool: deadpool_postgres::Pool,
    last_used: AtomicU64,
}

struct RedisDirectPool {
    conns: RwLock<HashMap<u32, redis::aio::MultiplexedConnection>>,
    init_lock: tokio::sync::Mutex<()>,
}

impl RedisDirectPool {
    fn new(initial_db: u32, conn: redis::aio::MultiplexedConnection) -> Self {
        let mut map = HashMap::new();
        map.insert(initial_db, conn);
        Self {
            conns: RwLock::new(map),
            init_lock: tokio::sync::Mutex::new(()),
        }
    }
}

enum RedisActivePool {
    Direct(RedisDirectPool),
    Cluster(redis_driver::RedisClusterPool),
}

struct PubSubSessionEntry {
    connection_id: String,
    cancel_token: CancellationToken,
    messages: Arc<std::sync::Mutex<PubSubMessageBuffer>>,
}

struct PubSubMessageBuffer {
    queue: std::collections::VecDeque<NativeRedisPubSubMessage>,
    total_bytes: usize,
}

impl PubSubMessageBuffer {
    fn new() -> Self {
        Self {
            queue: std::collections::VecDeque::with_capacity(128),
            total_bytes: 0,
        }
    }

    fn push(&mut self, msg: NativeRedisPubSubMessage) {
        let msg_bytes = msg.channel.len()
            + msg.pattern.as_ref().map_or(0, String::len)
            + msg.payload.len();
        while self.queue.len() >= MAX_PUBSUB_BUFFER_MESSAGES
            || (self.total_bytes + msg_bytes > MAX_PUBSUB_BUFFER_BYTES && !self.queue.is_empty())
        {
            if let Some(evicted) = self.queue.pop_front() {
                let evicted_bytes = evicted.channel.len()
                    + evicted.pattern.as_ref().map_or(0, String::len)
                    + evicted.payload.len();
                self.total_bytes = self.total_bytes.saturating_sub(evicted_bytes);
            }
        }
        self.total_bytes = self.total_bytes.saturating_add(msg_bytes);
        self.queue.push_back(msg);
    }

    fn drain_all(&mut self) -> Vec<NativeRedisPubSubMessage> {
        self.total_bytes = 0;
        self.queue.drain(..).collect()
    }
}

enum ActivePool {
    MySql(mysql_driver::MySqlPool),
    PostgreSql {
        default_db: String,
        pools: RwLock<HashMap<String, PgPoolEntry>>,
        access_seq: AtomicU64,
        init_lock: tokio::sync::Mutex<()>,
    },
    Sqlite(sqlite_driver::SqlitePool),
    Redis(RedisActivePool),
}

struct ActiveConnectionEntry {
    config: NativeConnectionConfig,
    effective_host: String,
    effective_port: u16,
    pool: ActivePool,
    _tunnel: Option<ssh_tunnel::ActiveSshTunnel>,
}

enum PinnedTxConn {
    MySql(dbx_driver_mysql::MySqlConn),
    PostgreSql {
        client: deadpool_postgres::Object,
        cancel_context: Option<pg_driver::PostgresCancelContext>,
    },
    Sqlite {
        conn: Arc<std::sync::Mutex<rusqlite::Connection>>,
        interrupt_handle: Arc<rusqlite::InterruptHandle>,
    },
}

struct TxSessionEntry {
    connection_id: String,
    conn: tokio::sync::Mutex<Option<PinnedTxConn>>,
    active_cancel: std::sync::Mutex<Option<CancellationToken>>,
}

impl TxSessionEntry {
    fn cancel_in_flight(&self) {
        if let Ok(guard) = self.active_cancel.lock() {
            if let Some(token) = guard.as_ref() {
                token.cancel();
            }
        }
    }
}

async fn close_pinned_tx_entry(entry: Arc<TxSessionEntry>) {
    entry.cancel_in_flight();
    let taken = match tokio::time::timeout(Duration::from_secs(5), entry.conn.lock()).await {
        Ok(mut guard) => guard.take(),
        Err(_) => return,
    };
    let Some(conn) = taken else { return };
    match conn {
        PinnedTxConn::MySql(mut c) => {
            if mysql_driver::rollback_open_transaction(&mut c).await.is_err() {
                let _ = tokio::time::timeout(Duration::from_secs(3), c.disconnect()).await;
            }
        }
        PinnedTxConn::PostgreSql { client, .. } => {
            let rollback_ok = matches!(
                tokio::time::timeout(Duration::from_secs(5), client.batch_execute("ROLLBACK"))
                    .await,
                Ok(Ok(()))
            );
            if !rollback_ok {
                let _ = deadpool_postgres::Object::take(client);
            }
        }
        PinnedTxConn::Sqlite { conn, .. } => {
            let _ = sqlite_driver::exec_simple(conn, "ROLLBACK").await;
        }
    }
}

#[derive(uniffi::Object)]
pub struct DbxNativeEngine {
    pools: RwLock<HashMap<String, Arc<ActiveConnectionEntry>>>,
    active_queries: std::sync::Mutex<HashMap<String, (String, CancellationToken)>>,
    tx_sessions: RwLock<HashMap<String, Arc<TxSessionEntry>>>,
    pubsub_sessions: Arc<RwLock<HashMap<String, Arc<PubSubSessionEntry>>>>,
}

struct CleanupGuard<T, F: FnOnce(T)> {
    value: Option<T>,
    on_drop: Option<F>,
}

impl<T, F: FnOnce(T)> CleanupGuard<T, F> {
    fn new(value: T, on_drop: F) -> Self {
        Self {
            value: Some(value),
            on_drop: Some(on_drop),
        }
    }

    fn as_mut(&mut self) -> Option<&mut T> {
        self.value.as_mut()
    }

    fn as_ref(&self) -> Option<&T> {
        self.value.as_ref()
    }

    fn disarm(mut self) -> Option<T> {
        self.on_drop = None;
        self.value.take()
    }
}

impl<T, F: FnOnce(T)> Drop for CleanupGuard<T, F> {
    fn drop(&mut self) {
        if let (Some(value), Some(on_drop)) = (self.value.take(), self.on_drop.take()) {
            on_drop(value);
        }
    }
}

struct ActiveQueryGuard<'a> {
    map: &'a std::sync::Mutex<HashMap<String, (String, CancellationToken)>>,
    query_id: String,
    token: CancellationToken,
    completed: bool,
}

impl<'a> Drop for ActiveQueryGuard<'a> {
    fn drop(&mut self) {
        if !self.completed {
            self.token.cancel();
        }
        if let Ok(mut guard) = self.map.lock() {
            guard.remove(&self.query_id);
        }
    }
}

async fn close_connection_entry(entry: Arc<ActiveConnectionEntry>) {
    match &entry.pool {
        ActivePool::PostgreSql { pools, .. } => {
            let guard = pools.read().await;
            for pg_entry in guard.values() {
                pg_entry.pool.close();
            }
        }
        ActivePool::MySql(pool) => {
            let _ = tokio::time::timeout(Duration::from_secs(3), pool.clone().disconnect()).await;
        }
        ActivePool::Sqlite(_) | ActivePool::Redis(_) => {}
    }
}

fn encode_uri_component(input: &str) -> String {
    utf8_percent_encode(input, NON_ALPHANUMERIC).to_string()
}

fn format_url_host(host: &str) -> String {
    let trimmed = host.trim();
    if trimmed.contains(':') && !(trimmed.starts_with('[') && trimmed.ends_with(']')) {
        format!("[{trimmed}]")
    } else {
        trimmed.to_string()
    }
}

fn parse_redis_db_index(raw: Option<&str>) -> u32 {
    let Some(s) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return 0;
    };
    let lower = s.to_ascii_lowercase();
    let numeric = lower.strip_prefix("db").unwrap_or(lower.as_str());
    numeric.parse::<u32>().unwrap_or(0)
}

fn build_connection_url(
    config: &NativeConnectionConfig,
    effective_host: &str,
    effective_port: u16,
    database_override: Option<&str>,
) -> String {
    let user = encode_uri_component(&config.username);
    let pass = encode_uri_component(&config.password);
    let host = format_url_host(effective_host);
    let raw_db = database_override
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .or_else(|| {
            config
                .database
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
        });
    let db = raw_db.map(encode_uri_component).unwrap_or_default();

    let normalized_tls_mode = config
        .tls_mode
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| s.to_ascii_lowercase());
    let tls_insecure = config.tls_insecure.unwrap_or(false);

    let raw_target_host = config.host.trim();
    let effective_ip = effective_host.parse::<std::net::IpAddr>().ok();
    let preserve_tls_sni = config.ssh_tunnel.is_some()
        && config.use_tls
        && !raw_target_host.is_empty()
        && !raw_target_host.eq_ignore_ascii_case(effective_host)
        && effective_ip.is_some();
    let sql_host = if preserve_tls_sni {
        format_url_host(raw_target_host)
    } else {
        host.clone()
    };
    let hostaddr_param = if let (true, Some(ip)) = (preserve_tls_sni, effective_ip) {
        format!("&hostaddr={ip}")
    } else {
        String::new()
    };

    match config.engine {
        NativeEngineKind::MySql | NativeEngineKind::MariaDb => {
            let tls_query = if config.use_tls {
                let base = if tls_insecure {
                    "?ssl-mode=required&verify_ca=false&verify_identity=false"
                } else {
                    match normalized_tls_mode.as_deref() {
                        Some("verify-full") | Some("verify_identity") => {
                            "?ssl-mode=verify_identity&verify_ca=true&verify_identity=true"
                        }
                        Some("verify-ca") | Some("verify_ca") => {
                            "?ssl-mode=verify_ca&verify_ca=true&verify_identity=false"
                        }
                        _ => "?ssl-mode=required",
                    }
                };
                format!("{base}{hostaddr_param}")
            } else {
                String::new()
            };
            if db.is_empty() {
                format!("mysql://{user}:{pass}@{sql_host}:{effective_port}{tls_query}")
            } else {
                format!("mysql://{user}:{pass}@{sql_host}:{effective_port}/{db}{tls_query}")
            }
        }
        NativeEngineKind::PostgreSql => {
            let target_db = if db.is_empty() { "postgres".to_string() } else { db };
            let ssl_base = if config.use_tls {
                if tls_insecure {
                    "?sslmode=require"
                } else {
                    match normalized_tls_mode.as_deref() {
                        Some("verify-full") => "?sslmode=verify-full",
                        Some("verify-ca") => "?sslmode=verify-ca",
                        _ => "?sslmode=require",
                    }
                }
            } else {
                "?sslmode=prefer"
            };
            let ssl = if config.use_tls {
                format!("{ssl_base}{hostaddr_param}")
            } else {
                ssl_base.to_string()
            };
            format!("postgres://{user}:{pass}@{sql_host}:{effective_port}/{target_db}{ssl}")
        }
        NativeEngineKind::Sqlite => {
            let path = sqlite_driver::resolve_sqlite_path(config).unwrap_or_default();
            format!("sqlite://{path}")
        }
        NativeEngineKind::Redis => {
            let scheme = if config.use_tls { "rediss" } else { "redis" };
            let auth = match (config.username.is_empty(), config.password.is_empty()) {
                (true, true) => String::new(),
                (true, false) => format!(":{pass}@"),
                (false, true) => format!("{user}@"),
                (false, false) => format!("{user}:{pass}@"),
            };
            let db_num = parse_redis_db_index(raw_db);
            let fragment = if config.use_tls && tls_insecure {
                "#insecure"
            } else {
                ""
            };
            format!("{scheme}://{auth}{host}:{effective_port}/{db_num}{fragment}")
        }
    }
}

async fn resolve_endpoint(
    config: &NativeConnectionConfig,
) -> Result<(String, u16, Option<ssh_tunnel::ActiveSshTunnel>), DbxError> {
    if matches!(config.engine, NativeEngineKind::Sqlite) {
        return Ok((String::new(), 0, None));
    }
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
        .map_err(|e| match e {
            ssh_tunnel::SshTunnelError::HostKeyUntrusted {
                host,
                port,
                algorithm,
                fingerprint,
                public_key_openssh,
                previous_fingerprint,
            } => DbxError::SshHostKeyUntrusted {
                host,
                port,
                algorithm,
                fingerprint,
                public_key_openssh,
                previous_fingerprint,
            },
            ssh_tunnel::SshTunnelError::Connection(message) => DbxError::Connection { message },
        })?;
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

fn json_cell_into_display(val: serde_json::Value) -> Option<String> {
    match val {
        serde_json::Value::Null => None,
        serde_json::Value::String(s) => Some(s),
        serde_json::Value::Bool(b) => Some(b.to_string()),
        serde_json::Value::Number(n) => Some(n.to_string()),
        other => Some(other.to_string()),
    }
}

fn convert_rows_with_byte_cap(
    rows: Vec<Vec<serde_json::Value>>,
    max_bytes: usize,
) -> (Vec<Vec<Option<String>>>, bool) {
    let mut out = Vec::with_capacity(rows.len());
    let mut total_bytes: usize = 0;
    for row in rows {
        let mut converted = Vec::with_capacity(row.len());
        let mut row_bytes: usize = 0;
        for cell in row {
            let s = json_cell_into_display(cell);
            if let Some(ref text) = s {
                row_bytes = row_bytes.saturating_add(text.len());
            }
            converted.push(s);
        }
        if !out.is_empty() && total_bytes.saturating_add(row_bytes) > max_bytes {
            return (out, true);
        }
        total_bytes = total_bytes.saturating_add(row_bytes);
        out.push(converted);
    }
    (out, false)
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

fn escape_mysql_str(input: &str) -> String {
    input
        .replace('\\', "\\\\")
        .replace('\0', "\\0")
        .replace('\'', "''")
}

fn escape_pg_str(input: &str) -> String {
    input.replace('\0', "").replace('\'', "''")
}

fn quote_pg_ident(ident: &str) -> String {
    format!("\"{}\"", ident.replace('"', "\"\""))
}

fn decode_redis_blob_with_flag(blob: &redis_driver::RedisBlob) -> (String, bool) {
    use base64::Engine;
    if let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(&blob.raw_base64) {
        match String::from_utf8(bytes) {
            Ok(s) => (s, false),
            Err(_) => (blob.raw_base64.clone(), true),
        }
    } else {
        (blob.raw_base64.clone(), true)
    }
}

fn decode_redis_blob(blob: &redis_driver::RedisBlob) -> String {
    decode_redis_blob_with_flag(blob).0
}

fn is_allowed_redis_ops_command(raw: &str) -> bool {
    let mut parts = raw.split_whitespace();
    let Some(cmd) = parts.next() else {
        return false;
    };
    let cmd_upper = cmd.to_ascii_uppercase();
    let sub_upper = parts.next().map(|s| s.to_ascii_uppercase()).unwrap_or_default();

    match cmd_upper.as_str() {
        "CLIENT" => matches!(
            sub_upper.as_str(),
            "LIST" | "INFO" | "ID" | "GETNAME" | "TRACKINGINFO" | "KILL"
        ),
        "SLOWLOG" => matches!(sub_upper.as_str(), "GET" | "LEN"),
        "MEMORY" => matches!(
            sub_upper.as_str(),
            "USAGE" | "STATS" | "DOCTOR" | "MALLOC-STATS"
        ),
        "CONFIG" => sub_upper == "GET",
        "PUBSUB" | "PUBLISH" => true,
        "EVAL" | "EVALSHA" => {
            let upper = raw.to_ascii_uppercase();
            !["FLUSHALL", "FLUSHDB", "SHUTDOWN", "DEBUG", "REPLICAOF", "SLAVEOF"]
                .iter()
                .any(|blocked| upper.contains(blocked))
        }
        "EVAL_RO" | "EVALSHA_RO" => true,
        "SCRIPT" => matches!(sub_upper.as_str(), "EXISTS" | "LOAD"),
        "CLUSTER" => matches!(
            sub_upper.as_str(),
            "INFO"
                | "NODES"
                | "SLOTS"
                | "SHARDS"
                | "KEYSLOT"
                | "COUNTKEYSINSLOT"
                | "GETKEYSINSLOT"
                | "MYID"
                | "MYSHARDID"
        ),
        "LATENCY" => matches!(
            sub_upper.as_str(),
            "LATEST" | "HISTORY" | "DOCTOR" | "GRAPH" | "HISTOGRAM"
        ),
        "ACL" => matches!(
            sub_upper.as_str(),
            "LIST" | "WHOAMI" | "USERS" | "GETUSER" | "CAT"
        ),
        "MODULE" => sub_upper == "LIST",
        "FUNCTION" => matches!(sub_upper.as_str(), "LIST" | "STATS"),
        "TIME" | "ROLE" | "XINFO" | "XADD" | "XRANGE" | "XREVRANGE" | "XLEN" | "XDEL"
        | "XTRIM" | "PFADD" | "PFMERGE" | "GEOADD" | "SETBIT" | "BITOP" => true,
        _ => false,
    }
}

fn resolve_redis_key_bytes(key: &str, key_raw_base64: Option<&str>) -> Result<Vec<u8>, DbxError> {
    if let Some(raw_b64) = key_raw_base64.map(str::trim).filter(|s| !s.is_empty()) {
        redis_driver::redis_key_raw_to_bytes(raw_b64).map_err(|e| DbxError::Query { message: e })
    } else {
        Ok(key.as_bytes().to_vec())
    }
}

fn to_redis_driver_config(
    config: &NativeConnectionConfig,
    eff_host: &str,
    eff_port: u16,
) -> dbx_types::models::connection::ConnectionConfig {
    let mut c: dbx_types::models::connection::ConnectionConfig = serde_json::from_value(serde_json::json!({
        "id": config.id,
        "name": config.name,
        "db_type": "redis",
        "host": eff_host,
        "port": eff_port,
        "username": config.username,
        "password": config.password,
        "database": config.database.as_deref().unwrap_or("0"),
        "ssl": config.use_tls,
    }))
    .expect("valid Redis ConnectionConfig JSON");
    let mode = config.redis_mode.unwrap_or(NativeRedisMode::Standalone);
    let fallback_node = format!("{eff_host}:{eff_port}");
    let nodes = config
        .redis_nodes
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(fallback_node.as_str())
        .to_string();
    match mode {
        NativeRedisMode::Standalone => {
            c.redis_connection_mode = Some("standalone".to_string());
        }
        NativeRedisMode::Cluster => {
            c.redis_connection_mode = Some("cluster".to_string());
            c.redis_cluster_nodes = nodes;
        }
        NativeRedisMode::Sentinel => {
            c.redis_connection_mode = Some("sentinel".to_string());
            c.redis_sentinel_nodes = nodes;
            c.redis_sentinel_master = config
                .redis_sentinel_master
                .clone()
                .unwrap_or_default()
                .trim()
                .to_string();
            c.redis_sentinel_password = config
                .redis_sentinel_password
                .clone()
                .unwrap_or_default();
            c.redis_sentinel_tls = config.use_tls;
        }
    }
    if config.use_tls && config.tls_insecure.unwrap_or(false) {
        c.url_params = Some("insecure=true".to_string());
    }
    c
}

async fn get_redis_direct_conn(
    entry: &ActiveConnectionEntry,
    db_index: u32,
    op: &str,
) -> Result<redis::aio::MultiplexedConnection, DbxError> {
    let direct_pool = match &entry.pool {
        ActivePool::Redis(RedisActivePool::Direct(pool)) => pool,
        ActivePool::Redis(RedisActivePool::Cluster(_)) => {
            return Err(DbxError::Unsupported {
                message: format!("{op} expected direct Redis pool"),
            });
        }
        _ => {
            return Err(DbxError::Unsupported {
                message: format!("{op} is only valid for Redis connections"),
            });
        }
    };

    if let Some(conn) = direct_pool.conns.read().await.get(&db_index).cloned() {
        return Ok(conn);
    }

    let _init_guard = direct_pool.init_lock.lock().await;
    if let Some(conn) = direct_pool.conns.read().await.get(&db_index).cloned() {
        return Ok(conn);
    }

    let timeout = Duration::from_secs(10);
    let mode = entry.config.redis_mode.unwrap_or(NativeRedisMode::Standalone);
    let mut conn = match mode {
        NativeRedisMode::Standalone => {
            let db_str = db_index.to_string();
            let url = build_connection_url(
                &entry.config,
                &entry.effective_host,
                entry.effective_port,
                Some(&db_str),
            );
            redis_driver::connect(&url, timeout)
                .await
                .map_err(|e| DbxError::Connection { message: e })?
        }
        NativeRedisMode::Sentinel => {
            let mut db_cfg = entry.config.clone();
            db_cfg.database = Some(db_index.to_string());
            let driver_cfg =
                to_redis_driver_config(&db_cfg, &entry.effective_host, entry.effective_port);
            let direct = redis_driver::connect_sentinel(&driver_cfg)
                .await
                .map_err(|e| DbxError::Connection { message: e })?;
            let mut c = direct.lock().await.clone();
            redis_driver::select_db(&mut c, db_index)
                .await
                .map_err(|e| DbxError::Query { message: e })?;
            c
        }
        NativeRedisMode::Cluster => {
            return Err(DbxError::Unsupported {
                message: format!("{op} expected direct Redis pool"),
            });
        }
    };

    let _ = &mut conn;
    let mut map = direct_pool.conns.write().await;
    if map.len() >= MAX_REDIS_DB_CONNS_PER_CONNECTION {
        if let Some(&evict_key) = map.keys().find(|&&k| k != db_index) {
            map.remove(&evict_key);
        }
    }
    map.insert(db_index, conn.clone());
    Ok(conn)
}

fn group_foreign_keys(rows: Vec<dbx_types::types::ForeignKeyInfo>) -> Vec<NativeForeignKeyInfo> {
    let mut fks: Vec<NativeForeignKeyInfo> = Vec::new();
    let mut idx_by_name: HashMap<String, usize> = HashMap::new();

    for fk in rows {
        if let Some(&idx) = idx_by_name.get(&fk.name) {
            fks[idx].columns.push(fk.column);
            fks[idx].referenced_columns.push(fk.ref_column);
        } else {
            let referenced_schema = fk
                .ref_schema
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty());
            let on_delete = fk
                .on_delete
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| "NO ACTION".to_string());
            let on_update = fk
                .on_update
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| "NO ACTION".to_string());
            idx_by_name.insert(fk.name.clone(), fks.len());
            fks.push(NativeForeignKeyInfo {
                name: fk.name,
                columns: vec![fk.column],
                referenced_schema,
                referenced_table: fk.ref_table,
                referenced_columns: vec![fk.ref_column],
                on_delete,
                on_update,
            });
        }
    }

    fks
}

fn to_dbx_database_type(engine: NativeEngineKind) -> DatabaseType {
    match engine {
        NativeEngineKind::MySql | NativeEngineKind::MariaDb => DatabaseType::Mysql,
        NativeEngineKind::PostgreSql => DatabaseType::Postgres,
        NativeEngineKind::Sqlite => DatabaseType::Sqlite,
        NativeEngineKind::Redis => DatabaseType::Redis,
    }
}

fn strip_leading_sql_comments<'a>(stmt: &'a str, allow_hash_comment: bool) -> &'a str {
    let mut rest = stmt.trim_start();
    loop {
        if rest.starts_with("--") {
            if let Some(pos) = rest.find('\n') {
                rest = rest[pos + 1..].trim_start();
            } else {
                return "";
            }
        } else if allow_hash_comment && rest.starts_with('#') {
            if let Some(pos) = rest.find('\n') {
                rest = rest[pos + 1..].trim_start();
            } else {
                return "";
            }
        } else if rest.starts_with("/*") && !(allow_hash_comment && rest.starts_with("/*!")) {
            if let Some(pos) = rest.find("*/") {
                rest = rest[pos + 2..].trim_start();
            } else {
                return "";
            }
        } else {
            break;
        }
    }
    rest
}

fn leading_keyword_upper(stmt: &str, allow_hash_comment: bool) -> String {
    let rest = strip_leading_sql_comments(stmt, allow_hash_comment);
    rest.split(|c: char| !c.is_ascii_alphanumeric() && c != '_')
        .next()
        .unwrap_or("")
        .to_ascii_uppercase()
}

fn alter_statement_drops_object(stmt: &str, allow_hash_comment: bool) -> bool {
    let rest = strip_leading_sql_comments(stmt, allow_hash_comment);
    let bytes = rest.as_bytes();
    let mut tokens: Vec<String> = Vec::new();
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if b == b'\'' {
            i += 1;
            while i < bytes.len() {
                if bytes[i] == b'\\' && allow_hash_comment {
                    i += 2;
                    continue;
                }
                if bytes[i] == b'\'' {
                    if i + 1 < bytes.len() && bytes[i + 1] == b'\'' {
                        i += 2;
                        continue;
                    }
                    i += 1;
                    break;
                }
                i += 1;
            }
            continue;
        }
        if b == b'-' && i + 1 < bytes.len() && bytes[i + 1] == b'-' {
            i += 2;
            while i < bytes.len() && bytes[i] != b'\n' {
                i += 1;
            }
            continue;
        }
        if allow_hash_comment && b == b'#' {
            i += 1;
            while i < bytes.len() && bytes[i] != b'\n' {
                i += 1;
            }
            continue;
        }
        if b == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'*' {
            i += 2;
            while i + 1 < bytes.len() && !(bytes[i] == b'*' && bytes[i + 1] == b'/') {
                i += 1;
            }
            i = (i + 2).min(bytes.len());
            continue;
        }
        if b.is_ascii_alphanumeric() || b == b'_' {
            let start = i;
            while i < bytes.len() && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_') {
                i += 1;
            }
            tokens.push(rest[start..i].to_ascii_uppercase());
            continue;
        }
        i += 1;
    }
    if tokens.first().map(String::as_str) != Some("ALTER") {
        return false;
    }
    tokens.windows(2).any(|w| {
        w[0] == "DROP"
            && !matches!(w[1].as_str(), "DEFAULT" | "NOT" | "EXPRESSION" | "IDENTITY")
    })
}

#[uniffi::export]
pub fn split_sql_statements(engine: NativeEngineKind, sql: String) -> Vec<String> {
    if !matches!(
        engine,
        NativeEngineKind::MySql
            | NativeEngineKind::MariaDb
            | NativeEngineKind::PostgreSql
            | NativeEngineKind::Sqlite
    ) {
        return vec![];
    }
    sql_core::split_sql_statements_for_database(&sql, to_dbx_database_type(engine))
}

#[uniffi::export]
pub fn is_write_sql(engine: NativeEngineKind, sql: String) -> bool {
    if matches!(engine, NativeEngineKind::Redis) {
        return false;
    }
    let allow_hash = matches!(engine, NativeEngineKind::MySql | NativeEngineKind::MariaDb);
    let normalized = strip_leading_sql_comments(&sql, allow_hash).trim();
    if normalized.is_empty() {
        return false;
    }
    let db_type = to_dbx_database_type(engine);
    let classify_write = match sql_risk::classify_sql_risk_for_database(normalized, db_type) {
        Ok(sql_risk::SqlRisk::ReadOnly) => false,
        Ok(_) | Err(_) => true,
    };
    classify_write || query_execution_sql::is_write_sql_for_database(normalized, db_type)
}

#[uniffi::export]
pub fn check_sql_risk(engine: NativeEngineKind, sql: String) -> Option<String> {
    if matches!(engine, NativeEngineKind::Redis) {
        return None;
    }
    let db_type = to_dbx_database_type(engine);
    let allow_hash = matches!(engine, NativeEngineKind::MySql | NativeEngineKind::MariaDb);
    let statements = sql_core::split_sql_statements_for_database(&sql, db_type);
    for stmt in statements {
        let trimmed = stmt.trim();
        if trimmed.is_empty() {
            continue;
        }
        let risk = sql_risk::classify_sql_risk_for_database(trimmed, db_type).ok();
        let is_dangerous = sql_risk::is_dangerous_sql_for_database(trimmed, db_type);
        let leading = leading_keyword_upper(trimmed, allow_hash);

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
                if leading == "REVOKE" {
                    return Some("检测到 REVOKE 权限回收语句，可能影响现有账号访问。".to_string());
                }
                if leading == "ALTER" && alter_statement_drops_object(trimmed, allow_hash) {
                    return Some("检测到包含 DROP 操作的 ALTER 语句，将删除列/分区/约束且可能造成数据丢失。".to_string());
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
        let ActivePool::PostgreSql {
            default_db,
            pools,
            access_seq,
            init_lock,
        } = &entry.pool
        else {
            return Err(DbxError::Unsupported {
                message: "Expected PostgreSQL connection".into(),
            });
        };

        let target_db = database
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(default_db.as_str());

        if let Some(pg_entry) = pools.read().await.get(target_db) {
            let seq = access_seq.fetch_add(1, Ordering::Relaxed) + 1;
            pg_entry.last_used.store(seq, Ordering::Relaxed);
            return Ok(pg_entry.pool.clone());
        }

        let _init_guard = init_lock.lock().await;
        if let Some(pg_entry) = pools.read().await.get(target_db) {
            let seq = access_seq.fetch_add(1, Ordering::Relaxed) + 1;
            pg_entry.last_used.store(seq, Ordering::Relaxed);
            return Ok(pg_entry.pool.clone());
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

        let seq = access_seq.fetch_add(1, Ordering::Relaxed) + 1;
        let mut evicted_pool: Option<deadpool_postgres::Pool> = None;
        {
            let mut guard = pools.write().await;
            if guard.len() >= MAX_PG_POOLS_PER_CONNECTION {
                let evict_key = guard
                    .iter()
                    .filter(|(k, _)| k.as_str() != default_db.as_str())
                    .min_by_key(|(_, v)| v.last_used.load(Ordering::Relaxed))
                    .or_else(|| {
                        guard
                            .iter()
                            .min_by_key(|(_, v)| v.last_used.load(Ordering::Relaxed))
                    })
                    .map(|(k, _)| k.clone());
                if let Some(key) = evict_key {
                    if let Some(removed) = guard.remove(&key) {
                        evicted_pool = Some(removed.pool);
                    }
                }
            }
            guard.insert(
                target_db.to_string(),
                PgPoolEntry {
                    pool: new_pool.clone(),
                    last_used: AtomicU64::new(seq),
                },
            );
        }
        if let Some(old_pool) = evicted_pool {
            old_pool.close();
        }
        Ok(new_pool)
    }

    fn cancel_queries_for_connection(&self, connection_id: &str) {
        if let Ok(guard) = self.active_queries.lock() {
            for (conn_id, token) in guard.values() {
                if conn_id == connection_id {
                    token.cancel();
                }
            }
        }
    }

    async fn execute_sql_inner(
        &self,
        connection_id: &str,
        sql: String,
        database: Option<String>,
        schema: Option<String>,
        max_rows: Option<u32>,
        cancel_token: Option<CancellationToken>,
    ) -> Result<NativeQueryResult, DbxError> {
        let entry = self.get_entry(connection_id).await?;
        let row_limit = max_rows.map(|v| v as usize);

        // Offload driver execution onto a Tokio task (2 MB+ worker stack) instead
        // of polling deep async state machines / sqlparser directly on Swift's
        // cooperative thread pool (~512 KB stack) via async_compat::Compat.
        tokio::spawn(async move {
            if let ActivePool::Sqlite(pool) = &entry.pool {
                return sqlite_driver::execute_sql(
                    pool.conn.clone(),
                    pool.interrupt_handle.clone(),
                    sql,
                    row_limit,
                    DEFAULT_MAX_RESULT_BYTES,
                    cancel_token,
                )
                .await
                .map_err(|e| DbxError::Query { message: e });
            }

            let result = match &entry.pool {
            ActivePool::MySql(p) => {
                let effective_db = database
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .or_else(|| {
                        entry
                            .config
                            .database
                            .as_deref()
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                    });

                let conn = mysql_driver::get_conn_with_health_check_with_cancel(
                    p,
                    p.checkout_timeout(),
                    Duration::from_secs(3),
                    cancel_token.as_ref(),
                )
                .await
                .map_err(|e| DbxError::Connection { message: e })?;

                let conn_id = conn.id();
                let opts = conn.opts().clone();
                let rt_handle = tokio::runtime::Handle::current();
                let mut guard = CleanupGuard::new(conn, move |conn| {
                    rt_handle.spawn(async move {
                        let _ = mysql_driver::kill_query_with_opts(
                            opts,
                            conn_id,
                            Duration::from_secs(5),
                        )
                        .await;
                        let _ = tokio::time::timeout(Duration::from_secs(3), conn.disconnect()).await;
                    });
                });

                if let Some(db) = effective_db {
                    let Some(conn) = guard.as_mut() else {
                        return Err(DbxError::Connection {
                            message: "Internal error: missing MySQL connection".into(),
                        });
                    };
                    if let Err(e) = mysql_driver::select_session_database(conn, db).await {
                        if let Some(conn) = guard.disarm() {
                            let _ =
                                tokio::time::timeout(Duration::from_secs(3), conn.disconnect())
                                    .await;
                        }
                        return Err(DbxError::Query { message: e });
                    }
                }

                let query_res = {
                    let Some(conn) = guard.as_mut() else {
                        return Err(DbxError::Connection {
                            message: "Internal error: missing MySQL connection".into(),
                        });
                    };
                    if let Some(ref token) = cancel_token {
                        tokio::select! {
                            biased;
                            _ = token.cancelled() => None,
                            res = mysql_driver::execute_query_on_conn_with_limits(
                                conn,
                                &sql,
                                false,
                                row_limit,
                                Some(DEFAULT_MAX_RESULT_BYTES),
                                &[],
                                mysql_driver::MySqlQueryDialect::default(),
                                None,
                            ) => Some(res),
                        }
                    } else {
                        Some(
                            mysql_driver::execute_query_on_conn_with_limits(
                                conn,
                                &sql,
                                false,
                                row_limit,
                                Some(DEFAULT_MAX_RESULT_BYTES),
                                &[],
                                mysql_driver::MySqlQueryDialect::default(),
                                None,
                            )
                            .await,
                        )
                    }
                };

                match query_res {
                    Some(Ok(res)) => {
                        let _ = guard.disarm();
                        res.result
                    }
                    Some(Err(e)) => {
                        if let Some(conn) = guard.disarm() {
                            let _ =
                                tokio::time::timeout(Duration::from_secs(3), conn.disconnect())
                                    .await;
                        }
                        return Err(DbxError::Query { message: e });
                    }
                    None => {
                        let kill_opts = guard.as_ref().map(|c| c.opts().clone());
                        let kill_conn_id = guard.as_ref().map(|c| c.id());
                        if let Some(conn) = guard.disarm() {
                            if let (Some(opts), Some(cid)) = (kill_opts, kill_conn_id) {
                                let _ = mysql_driver::kill_query_with_opts(
                                    opts,
                                    cid,
                                    Duration::from_secs(5),
                                )
                                .await;
                            }
                            let _ =
                                tokio::time::timeout(Duration::from_secs(3), conn.disconnect())
                                    .await;
                        }
                        return Err(DbxError::Query {
                            message: execution::QUERY_CANCELED.to_string(),
                        });
                    }
                }
            }
            ActivePool::PostgreSql { default_db, .. } => {
                let target_db = database
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or(default_db.as_str());
                let p = Self::get_pg_pool(&entry, Some(target_db)).await?;
                let url = build_connection_url(
                    &entry.config,
                    &entry.effective_host,
                    entry.effective_port,
                    Some(target_db),
                );
                let cancel_context = pg_driver::build_postgres_cancel_context(&url);
                let budget = execution::DbOperationBudget {
                    checkout_timeout: Duration::from_secs(10),
                    connect_timeout: Duration::from_secs(10),
                    recycle_timeout: Duration::from_secs(10),
                    query_timeout: None,
                    cancel_timeout: Duration::from_secs(5),
                    cleanup_timeout: Duration::from_secs(3),
                };

                if let Some(s) = schema.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    pg_driver::execute_query_with_schema_and_max_rows_and_cancel(
                        &p,
                        Some(DatabaseType::Postgres),
                        s,
                        &sql,
                        row_limit,
                        cancel_token,
                        budget,
                        cancel_context,
                        false,
                    )
                    .await
                    .map_err(|e| DbxError::Query { message: e })?
                } else {
                    pg_driver::execute_query_with_max_rows_and_cancel(
                        &p,
                        &sql,
                        row_limit,
                        cancel_token,
                        budget,
                        cancel_context,
                        false,
                    )
                    .await
                    .map_err(|e| DbxError::Query { message: e })?
                }
            }
            ActivePool::Sqlite(_) => unreachable!("handled above"),
            ActivePool::Redis(_) => {
                return Err(DbxError::Unsupported {
                    message: "Use redis_execute_command for Redis connections".into(),
                })
            }
        };

            let (rows_json, byte_truncated) =
                convert_rows_with_byte_cap(result.rows, DEFAULT_MAX_RESULT_BYTES);
            Ok(NativeQueryResult {
                columns: result.columns,
                column_types: result.column_types,
                rows_json,
                affected_rows: result.affected_rows,
                execution_time_ms: result.execution_time_ms as u64,
                truncated: result.truncated || byte_truncated,
            })
        })
        .await
        .map_err(|e| DbxError::Query {
            message: format!("SQL execution task failed: {e}"),
        })?
    }
    async fn close_tx_sessions_for_connection(&self, connection_id: &str) {
        let removed: Vec<Arc<TxSessionEntry>> = {
            let mut guard = self.tx_sessions.write().await;
            let keys: Vec<String> = guard
                .iter()
                .filter(|(_, entry)| entry.connection_id == connection_id)
                .map(|(k, _)| k.clone())
                .collect();
            keys.into_iter().filter_map(|k| guard.remove(&k)).collect()
        };
        for entry in removed {
            close_pinned_tx_entry(entry).await;
        }
    }
    async fn close_pubsub_sessions_for_connection(&self, connection_id: &str) {
        let removed: Vec<Arc<PubSubSessionEntry>> = {
            let mut guard = self.pubsub_sessions.write().await;
            let keys: Vec<String> = guard
                .iter()
                .filter(|(_, entry)| entry.connection_id == connection_id)
                .map(|(k, _)| k.clone())
                .collect();
            keys.into_iter().filter_map(|k| guard.remove(&k)).collect()
        };
        for entry in removed {
            entry.cancel_token.cancel();
        }
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl DbxNativeEngine {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            pools: RwLock::new(HashMap::new()),
            active_queries: std::sync::Mutex::new(HashMap::new()),
            tx_sessions: RwLock::new(HashMap::new()),
            pubsub_sessions: Arc::new(RwLock::new(HashMap::new())),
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
                map.insert(
                    default_db.clone(),
                    PgPoolEntry {
                        pool: p,
                        last_used: AtomicU64::new(1),
                    },
                );
                ActivePool::PostgreSql {
                    default_db,
                    pools: RwLock::new(map),
                    access_seq: AtomicU64::new(1),
                    init_lock: tokio::sync::Mutex::new(()),
                }
            }
            NativeEngineKind::Sqlite => {
                let path = sqlite_driver::resolve_sqlite_path(&config)
                    .map_err(|e| DbxError::Connection { message: e })?;
                let p = sqlite_driver::connect(path)
                    .await
                    .map_err(|e| DbxError::Connection { message: e })?;
                ActivePool::Sqlite(p)
            }
            NativeEngineKind::Redis => {
                let mode = config.redis_mode.unwrap_or(NativeRedisMode::Standalone);
                match mode {
                    NativeRedisMode::Standalone => {
                        let conn = redis_driver::connect(&url, timeout)
                            .await
                            .map_err(|e| DbxError::Connection { message: e })?;
                        let initial_db = parse_redis_db_index(config.database.as_deref());
                        ActivePool::Redis(RedisActivePool::Direct(RedisDirectPool::new(
                            initial_db,
                            conn,
                        )))
                    }
                    NativeRedisMode::Sentinel => {
                        let driver_cfg = to_redis_driver_config(&config, &eff_host, eff_port);
                        let direct = redis_driver::connect_sentinel(&driver_cfg)
                            .await
                            .map_err(|e| DbxError::Connection { message: e })?;
                        let mut conn = direct.lock().await.clone();
                        let initial_db = parse_redis_db_index(config.database.as_deref());
                        if initial_db != 0 {
                            redis_driver::select_db(&mut conn, initial_db)
                                .await
                                .map_err(|e| DbxError::Connection { message: e })?;
                        }
                        ActivePool::Redis(RedisActivePool::Direct(RedisDirectPool::new(
                            initial_db,
                            conn,
                        )))
                    }
                    NativeRedisMode::Cluster => {
                        let driver_cfg = to_redis_driver_config(&config, &eff_host, eff_port);
                        let cluster_pool = redis_driver::connect_cluster(&driver_cfg)
                            .await
                            .map_err(|e| DbxError::Connection { message: e })?;
                        ActivePool::Redis(RedisActivePool::Cluster(cluster_pool))
                    }
                }
            }
        };

        let entry = Arc::new(ActiveConnectionEntry {
            config: config.clone(),
            effective_host: eff_host,
            effective_port: eff_port,
            pool,
            _tunnel: tunnel,
        });

        let previous = self.pools.write().await.remove(&config.id);
        if let Some(prev) = previous {
            self.cancel_queries_for_connection(&config.id);
            self.close_tx_sessions_for_connection(&config.id).await;
            self.close_pubsub_sessions_for_connection(&config.id).await;
            close_connection_entry(prev).await;
        }
        self.pools.write().await.insert(config.id.clone(), entry);
        Ok(format!("Connected to {}", config.name))
    }

    pub async fn disconnect(&self, connection_id: String) {
        self.cancel_queries_for_connection(&connection_id);
        self.close_tx_sessions_for_connection(&connection_id).await;
        self.close_pubsub_sessions_for_connection(&connection_id).await;
        let removed = self.pools.write().await.remove(&connection_id);
        if let Some(entry) = removed {
            close_connection_entry(entry).await;
        }
    }

    pub async fn test_connection(&self, config: NativeConnectionConfig) -> Result<String, DbxError> {
        let (eff_host, eff_port, _tunnel) = resolve_endpoint(&config).await?;
        let url = build_connection_url(&config, &eff_host, eff_port, None);
        let timeout = Duration::from_secs(8);
        match config.engine {
            NativeEngineKind::MySql | NativeEngineKind::MariaDb => {
                let pool = mysql_driver::connect_with_ca_cert_and_pool_limit(&url, None, timeout, 1)
                    .await
                    .map_err(|e| DbxError::Connection { message: e })?;
                let res = mysql_driver::list_databases(&pool).await;
                let _ = tokio::time::timeout(Duration::from_secs(3), pool.disconnect()).await;
                let dbs = res.map_err(|e| DbxError::Connection { message: e })?;
                Ok(format!("OK ({} databases)", dbs.len()))
            }
            NativeEngineKind::PostgreSql => {
                let pool = pg_driver::connect_with_max_connections(&url, timeout, 1)
                    .await
                    .map_err(|e| DbxError::Connection { message: e })?;
                let res = pg_driver::list_databases(&pool).await;
                pool.close();
                let dbs = res.map_err(|e| DbxError::Connection { message: e })?;
                Ok(format!("OK ({} databases)", dbs.len()))
            }
            NativeEngineKind::Sqlite => {
                let path = sqlite_driver::resolve_sqlite_path(&config)
                    .map_err(|e| DbxError::Connection { message: e })?;
                sqlite_driver::test_connection(path)
                    .await
                    .map_err(|e| DbxError::Connection { message: e })
            }
            NativeEngineKind::Redis => {
                let mode = config.redis_mode.unwrap_or(NativeRedisMode::Standalone);
                match mode {
                    NativeRedisMode::Standalone => {
                        let mut conn = redis_driver::connect(&url, timeout)
                            .await
                            .map_err(|e| DbxError::Connection { message: e })?;
                        let dbs = redis_driver::list_databases(&mut conn)
                            .await
                            .map_err(|e| DbxError::Connection { message: e })?;
                        Ok(format!("OK ({} Redis DBs)", dbs.len()))
                    }
                    NativeRedisMode::Sentinel => {
                        let driver_cfg = to_redis_driver_config(&config, &eff_host, eff_port);
                        let direct = redis_driver::connect_sentinel(&driver_cfg)
                            .await
                            .map_err(|e| DbxError::Connection { message: e })?;
                        let mut conn = direct.lock().await;
                        let dbs = redis_driver::list_databases(&mut *conn)
                            .await
                            .map_err(|e| DbxError::Connection { message: e })?;
                        Ok(format!("OK — Sentinel Master ({} DBs)", dbs.len()))
                    }
                    NativeRedisMode::Cluster => {
                        let driver_cfg = to_redis_driver_config(&config, &eff_host, eff_port);
                        let cluster = redis_driver::connect_cluster(&driver_cfg)
                            .await
                            .map_err(|e| DbxError::Connection { message: e })?;
                        let masters = redis_driver::cluster_master_nodes(&cluster)
                            .await
                            .unwrap_or_default();
                        Ok(format!("OK — Redis Cluster ({} master nodes)", masters.len().max(1)))
                    }
                }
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
            ActivePool::Sqlite(pool) => sqlite_driver::list_databases(pool)
                .await
                .map_err(|e| DbxError::Query { message: e }),
            ActivePool::Redis(redis_pool) => {
                let dbs = match redis_pool {
                    RedisActivePool::Direct(_) => {
                        let initial_db = parse_redis_db_index(entry.config.database.as_deref());
                        let mut conn = get_redis_direct_conn(&entry, initial_db, "list_databases").await?;
                        redis_driver::list_databases(&mut conn)
                            .await
                            .map_err(|e| DbxError::Query { message: e })?
                    }
                    RedisActivePool::Cluster(cluster_pool) => {
                        redis_driver::list_cluster_databases(cluster_pool)
                            .await
                            .map_err(|e| DbxError::Query { message: e })?
                    }
                };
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
            ActivePool::Sqlite(pool) => {
                return sqlite_driver::list_tables(pool, &database)
                    .await
                    .map_err(|e| DbxError::Query { message: e });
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
                let db_esc = escape_mysql_str(&database);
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
                let routines_sql = format!(
                    "SELECT ROUTINE_NAME, ROUTINE_TYPE, ROUTINE_COMMENT, \
                     DATE_FORMAT(CREATED, '%Y-%m-%d %H:%i:%s') AS CREATED_AT, \
                     DATE_FORMAT(LAST_ALTERED, '%Y-%m-%d %H:%i:%s') AS UPDATED_AT \
                     FROM information_schema.ROUTINES \
                     WHERE ROUTINE_SCHEMA = '{db_esc}' \
                     ORDER BY ROUTINE_NAME"
                );
                let triggers_sql = format!(
                    "SELECT TRIGGER_NAME, \
                     CONCAT(ACTION_TIMING, ' ', EVENT_MANIPULATION, ' ON ', EVENT_OBJECT_TABLE) AS INFO, \
                     DATE_FORMAT(CREATED, '%Y-%m-%d %H:%i:%s') AS CREATED_AT \
                     FROM information_schema.TRIGGERS \
                     WHERE TRIGGER_SCHEMA = '{db_esc}' \
                     ORDER BY TRIGGER_NAME"
                );
                let events_sql = format!(
                    "SELECT EVENT_NAME, STATUS, EVENT_COMMENT, \
                     DATE_FORMAT(CREATED, '%Y-%m-%d %H:%i:%s') AS CREATED_AT, \
                     DATE_FORMAT(LAST_ALTERED, '%Y-%m-%d %H:%i:%s') AS UPDATED_AT \
                     FROM information_schema.EVENTS \
                     WHERE EVENT_SCHEMA = '{db_esc}' \
                     ORDER BY EVENT_NAME"
                );

                let (tables_res, routines_res, triggers_res, events_res) = tokio::join!(
                    mysql_driver::execute_query(p, &tables_sql, false),
                    mysql_driver::execute_query(p, &routines_sql, false),
                    mysql_driver::execute_query(p, &triggers_sql, false),
                    mysql_driver::execute_query(p, &events_sql, false),
                );

                // 1. Tables & Views
                let res = tables_res.map_err(|e| DbxError::Query { message: e })?;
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

                // 2. Procedures & Functions
                if let Ok(res) = routines_res {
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
                if let Ok(res) = triggers_res {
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
                if let Ok(res) = events_res {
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
                let client = pg_driver::checkout_postgres_client(&p, None, Duration::from_secs(10))
                    .await
                    .map_err(|e| DbxError::Connection { message: e })?;

                let tables_sql = "SELECT c.relname::text, c.relkind::text, \
                     CASE WHEN c.relkind IN ('r', 'p', 'm') AND c.reltuples >= 0 THEN c.reltuples::bigint ELSE NULL END AS row_count, \
                     obj_description(c.oid, 'pg_class')::text AS comment, \
                     CASE WHEN c.relkind IN ('r', 'p', 'm') THEN pg_total_relation_size(c.oid)::bigint ELSE NULL END AS size_bytes \
                     FROM pg_class c \
                     JOIN pg_namespace n ON n.oid = c.relnamespace \
                     WHERE n.nspname = $1 AND c.relkind IN ('r', 'p', 'v', 'm', 'S') \
                     ORDER BY c.relname";
                let procs_sql = "SELECT p.proname::text, p.prokind::text, obj_description(p.oid, 'pg_proc')::text \
                     FROM pg_proc p \
                     JOIN pg_namespace n ON n.oid = p.pronamespace \
                     WHERE n.nspname = $1 \
                     ORDER BY p.proname";
                let triggers_sql = "SELECT t.tgname::text, \
                     ('ON ' || c.relname::text)::text \
                     FROM pg_trigger t \
                     JOIN pg_class c ON c.oid = t.tgrelid \
                     JOIN pg_namespace n ON n.oid = c.relnamespace \
                     WHERE n.nspname = $1 AND NOT t.tgisinternal \
                     ORDER BY t.tgname, c.relname";

                let (tables_res, procs_res, triggers_res) = tokio::join!(
                    async { client.query(tables_sql, &[&target_schema]).await },
                    async { client.query(procs_sql, &[&target_schema]).await },
                    async { client.query(triggers_sql, &[&target_schema]).await },
                );

                // 1. Tables & Views
                let rows = tables_res.map_err(|e| DbxError::Query {
                    message: pg_driver::pg_error_to_string_plain(e),
                })?;
                for row in rows {
                    let name = row
                        .try_get::<_, Option<String>>(0)
                        .ok()
                        .flatten()
                        .unwrap_or_default();
                    if name.is_empty() {
                        continue;
                    }
                    let relkind = row
                        .try_get::<_, Option<String>>(1)
                        .ok()
                        .flatten()
                        .unwrap_or_default();
                    let obj_type = match relkind.as_str() {
                        "v" | "m" => "VIEW",
                        "S" => "SEQUENCE",
                        _ => "TABLE",
                    }
                    .to_string();
                    objects.push(NativeDatabaseObject {
                        name,
                        object_type: obj_type,
                        engine: Some("PostgreSQL".to_string()),
                        row_count: row.try_get::<_, Option<i64>>(2).ok().flatten(),
                        comment: row
                            .try_get::<_, Option<String>>(3)
                            .ok()
                            .flatten()
                            .filter(|s| !s.is_empty()),
                        size_bytes: row.try_get::<_, Option<i64>>(4).ok().flatten(),
                        created_at: None,
                        updated_at: None,
                        collation: None,
                    });
                }

                // 2. Functions & Procedures
                if let Ok(rows) = procs_res {
                    for row in rows {
                        let name = row
                            .try_get::<_, Option<String>>(0)
                            .ok()
                            .flatten()
                            .unwrap_or_default();
                        if name.is_empty() {
                            continue;
                        }
                        let kind = row
                            .try_get::<_, Option<String>>(1)
                            .ok()
                            .flatten()
                            .unwrap_or_default();
                        let obj_type = if kind == "p" { "PROCEDURE" } else { "FUNCTION" }.to_string();
                        objects.push(NativeDatabaseObject {
                            name,
                            object_type: obj_type,
                            engine: None,
                            row_count: None,
                            comment: row
                                .try_get::<_, Option<String>>(2)
                                .ok()
                                .flatten()
                                .filter(|s| !s.is_empty()),
                            size_bytes: None,
                            created_at: None,
                            updated_at: None,
                            collation: None,
                        });
                    }
                }

                // 3. Triggers
                if let Ok(rows) = triggers_res {
                    for row in rows {
                        let name = row
                            .try_get::<_, Option<String>>(0)
                            .ok()
                            .flatten()
                            .unwrap_or_default();
                        if name.is_empty() {
                            continue;
                        }
                        objects.push(NativeDatabaseObject {
                            name,
                            object_type: "TRIGGER".to_string(),
                            engine: None,
                            row_count: None,
                            comment: row
                                .try_get::<_, Option<String>>(1)
                                .ok()
                                .flatten()
                                .filter(|s| !s.is_empty()),
                            size_bytes: None,
                            created_at: None,
                            updated_at: None,
                            collation: None,
                        });
                    }
                }
            }
            ActivePool::Sqlite(pool) => {
                objects = sqlite_driver::list_database_objects(pool, &database)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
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
            ActivePool::Sqlite(pool) => {
                return sqlite_driver::get_columns(pool, &database, &table)
                    .await
                    .map_err(|e| DbxError::Query { message: e });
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

        let indexes = match &entry.pool {
            ActivePool::MySql(p) => mysql_driver::list_indexes(p, &database, &table)
                .await
                .map_err(|e| DbxError::Query { message: e })?,
            ActivePool::PostgreSql { .. } => {
                let p = Self::get_pg_pool(&entry, Some(&database)).await?;
                let target_schema = schema
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("public");
                pg_driver::list_indexes(&p, target_schema, &table)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?
            }
            ActivePool::Sqlite(pool) => {
                return sqlite_driver::list_table_indexes(pool, &database, &table)
                    .await
                    .map_err(|e| DbxError::Query { message: e });
            }
            ActivePool::Redis(_) => return Ok(Vec::new()),
        };

        Ok(indexes
            .into_iter()
            .map(|idx| NativeIndexInfo {
                name: idx.name,
                columns: idx.columns,
                is_unique: idx.is_unique,
                is_primary: idx.is_primary,
                index_type: idx.index_type,
            })
            .collect())
    }

    pub async fn list_table_foreign_keys(
        &self,
        connection_id: String,
        database: String,
        schema: Option<String>,
        table: String,
    ) -> Result<Vec<NativeForeignKeyInfo>, DbxError> {
        let entry = self.get_entry(&connection_id).await?;

        let rows = match &entry.pool {
            ActivePool::MySql(p) => mysql_driver::list_foreign_keys(p, &database, &table)
                .await
                .map_err(|e| DbxError::Query { message: e })?,
            ActivePool::PostgreSql { .. } => {
                let p = Self::get_pg_pool(&entry, Some(&database)).await?;
                let target_schema = schema
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("public");
                pg_driver::list_foreign_keys(&p, target_schema, &table)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?
            }
            ActivePool::Sqlite(pool) => {
                return sqlite_driver::list_table_foreign_keys(pool, &database, &table)
                    .await
                    .map_err(|e| DbxError::Query { message: e });
            }
            ActivePool::Redis(_) => return Ok(Vec::new()),
        };

        Ok(group_foreign_keys(rows))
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

                let idx_sql = "SELECT pg_get_indexdef(i.oid)::text \
                     FROM pg_class t \
                     JOIN pg_namespace n ON n.oid = t.relnamespace \
                     JOIN pg_index ix ON t.oid = ix.indrelid \
                     JOIN pg_class i ON i.oid = ix.indexrelid \
                     WHERE n.nspname = $1 AND t.relname = $2 AND NOT ix.indisprimary \
                       AND NOT EXISTS ( \
                         SELECT 1 FROM pg_constraint con \
                         WHERE con.conindid = ix.indexrelid AND con.contype = 'u' \
                       ) \
                     ORDER BY i.relname";

                let pk_sql = "SELECT a.attname::text \
                     FROM pg_class t \
                     JOIN pg_namespace n ON n.oid = t.relnamespace \
                     JOIN pg_index ix ON t.oid = ix.indrelid \
                     JOIN unnest(ix.indkey) WITH ORDINALITY AS k(attnum, ord) ON true \
                     JOIN pg_attribute a ON a.attrelid = t.oid AND a.attnum = k.attnum \
                     WHERE n.nspname = $1 AND t.relname = $2 AND ix.indisprimary \
                     ORDER BY k.ord";

                let constraints_sql = "SELECT con.conname::text, pg_get_constraintdef(con.oid, true)::text \
                     FROM pg_constraint con \
                     JOIN pg_class t ON t.oid = con.conrelid \
                     JOIN pg_namespace n ON n.oid = t.relnamespace \
                     WHERE n.nspname = $1 AND t.relname = $2 AND con.contype IN ('u', 'c', 'f') \
                     ORDER BY CASE con.contype WHEN 'u' THEN 1 WHEN 'c' THEN 2 ELSE 3 END, con.conname";

                let idx_and_pk_fut = async {
                    let client = pg_driver::checkout_postgres_client(&p, None, Duration::from_secs(10))
                        .await
                        .ok()?;
                    let idx_rows = client.query(idx_sql, &[&target_schema, &table.as_str()]).await.ok()?;
                    let defs: Vec<String> = idx_rows
                        .into_iter()
                        .filter_map(|row| row.try_get::<_, Option<String>>(0).ok().flatten())
                        .collect();
                    let pk_cols: Vec<String> = client
                        .query(pk_sql, &[&target_schema, &table.as_str()])
                        .await
                        .ok()
                        .map(|rows| {
                            rows.into_iter()
                                .filter_map(|row| row.try_get::<_, Option<String>>(0).ok().flatten())
                                .collect()
                        })
                        .unwrap_or_default();
                    let constraints: Vec<(String, String)> = client
                        .query(constraints_sql, &[&target_schema, &table.as_str()])
                        .await
                        .ok()
                        .map(|rows| {
                            rows.into_iter()
                                .filter_map(|row| {
                                    let name = row.try_get::<_, Option<String>>(0).ok().flatten()?;
                                    let def = row.try_get::<_, Option<String>>(1).ok().flatten()?;
                                    Some((name, def))
                                })
                                .collect()
                        })
                        .unwrap_or_default();
                    Some((defs, pk_cols, constraints))
                };

                let (cols_res, idx_and_pk, comment_res) = tokio::join!(
                    pg_driver::get_columns(&p, target_schema, &table),
                    idx_and_pk_fut,
                    pg_driver::get_table_comment(&p, target_schema, &table),
                );
                let (idx_defs, ordered_pk_cols, table_constraints) = match idx_and_pk {
                    Some((defs, pk_cols, constraints)) => (Some(defs), pk_cols, constraints),
                    None => (None, Vec::new(), Vec::new()),
                };

                let cols = cols_res.map_err(|e| DbxError::Query { message: e })?;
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
                let pks: Vec<String> = if !ordered_pk_cols.is_empty() {
                    ordered_pk_cols.iter().map(|c| quote_pg_ident(c)).collect()
                } else {
                    cols.iter()
                        .filter(|c| c.is_primary_key)
                        .map(|c| quote_pg_ident(&c.name))
                        .collect()
                };
                if !pks.is_empty() {
                    lines.push(format!("    PRIMARY KEY ({})", pks.join(", ")));
                }
                for (con_name, con_def) in &table_constraints {
                    lines.push(format!("    CONSTRAINT {} {}", quote_pg_ident(con_name), con_def));
                }

                let qualified_table = format!("{}.{}", quote_pg_ident(target_schema), quote_pg_ident(&table));
                let mut ddl = format!("CREATE TABLE {qualified_table} (\n{}\n);", lines.join(",\n"));

                // Include non-primary index definitions
                if let Some(defs) = idx_defs {
                    for def in defs {
                        ddl.push_str(&format!("\n\n{def};"));
                    }
                }

                // Include table comment
                if let Ok(Some(tbl_comment)) = comment_res {
                    if !tbl_comment.is_empty() {
                        ddl.push_str(&format!(
                            "\n\nCOMMENT ON TABLE {qualified_table} IS '{}';",
                            escape_pg_str(&tbl_comment)
                        ));
                    }
                }

                // Include column comments
                for c in &cols {
                    if let Some(com) = c.comment.as_deref().filter(|s| !s.is_empty()) {
                        ddl.push_str(&format!(
                            "\nCOMMENT ON COLUMN {qualified_table}.{} IS '{}';",
                            quote_pg_ident(&c.name),
                            escape_pg_str(com)
                        ));
                    }
                }

                Ok(ddl)
            }
            ActivePool::Sqlite(pool) => sqlite_driver::get_table_ddl(pool, &database, &table)
                .await
                .map_err(|e| DbxError::Query { message: e }),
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
                let client = pg_driver::checkout_postgres_client(&p, None, Duration::from_secs(10))
                    .await
                    .map_err(|e| DbxError::Connection { message: e })?;

                let sql = match kind.as_str() {
                    "VIEW" => {
                        "SELECT (CASE WHEN c.relkind = 'm' THEN 'CREATE MATERIALIZED VIEW ' ELSE 'CREATE OR REPLACE VIEW ' END \
                         || quote_ident(n.nspname) || '.' || quote_ident(c.relname) || E' AS\\n' || pg_get_viewdef(c.oid, true))::text \
                         FROM pg_class c \
                         JOIN pg_namespace n ON n.oid = c.relnamespace \
                         WHERE n.nspname = $1 AND c.relname = $2 \
                         LIMIT 1"
                    }
                    "FUNCTION" | "PROCEDURE" => {
                        "SELECT pg_get_functiondef(p.oid)::text \
                         FROM pg_proc p \
                         JOIN pg_namespace n ON n.oid = p.pronamespace \
                         WHERE n.nspname = $1 AND p.proname = $2 AND p.prokind IN ('f', 'p') \
                         ORDER BY pg_get_function_identity_arguments(p.oid)"
                    }
                    "TRIGGER" => {
                        "SELECT ('-- Table: ' || quote_ident(n.nspname) || '.' || quote_ident(c.relname) || E'\\n' || pg_get_triggerdef(t.oid, true) || ';')::text \
                         FROM pg_trigger t \
                         JOIN pg_class c ON c.oid = t.tgrelid \
                         JOIN pg_namespace n ON n.oid = c.relnamespace \
                         WHERE n.nspname = $1 AND t.tgname = $2 AND NOT t.tgisinternal \
                         ORDER BY c.relname"
                    }
                    "SEQUENCE" => {
                        "SELECT (CASE WHEN last_value IS NOT NULL THEN '-- Current last_value: ' || last_value::text || E'\\n' ELSE '' END \
                         || 'CREATE SEQUENCE ' || quote_ident(schemaname) || '.' || quote_ident(sequencename) \
                         || E'\\n  AS ' || data_type::text \
                         || E'\\n  INCREMENT BY ' || increment_by::text \
                         || E'\\n  MINVALUE ' || min_value::text \
                         || E'\\n  MAXVALUE ' || max_value::text \
                         || E'\\n  START WITH ' || start_value::text \
                         || E'\\n  CACHE ' || cache_size::text \
                         || E'\\n  ' || CASE WHEN cycle THEN 'CYCLE;' ELSE 'NO CYCLE;' END)::text \
                         FROM pg_sequences \
                         WHERE schemaname = $1 AND sequencename = $2 \
                         LIMIT 1"
                    }
                    _ => {
                        return Err(DbxError::Unsupported {
                            message: format!("Unsupported PostgreSQL object type: {object_type}"),
                        })
                    }
                };
                let rows = client
                    .query(sql, &[&target_schema, &object_name.as_str()])
                    .await
                    .map_err(|e| DbxError::Query {
                        message: pg_driver::pg_error_to_string_plain(e),
                    })?;
                let defs: Vec<String> = rows
                    .iter()
                    .filter_map(|r| r.try_get::<_, Option<String>>(0).ok().flatten())
                    .filter(|s| !s.trim().is_empty())
                    .collect();
                Ok(defs.join("\n\n"))
            }
            ActivePool::Sqlite(pool) => {
                sqlite_driver::get_object_ddl(pool, &database, &object_name, &object_type)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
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
        max_rows: Option<u32>,
    ) -> Result<NativeQueryResult, DbxError> {
        self.execute_sql_inner(&connection_id, sql, database, schema, max_rows, None)
            .await
    }

    pub async fn execute_sql_cancellable(
        &self,
        connection_id: String,
        query_id: String,
        sql: String,
        database: Option<String>,
        schema: Option<String>,
        max_rows: Option<u32>,
    ) -> Result<NativeQueryResult, DbxError> {
        let token = CancellationToken::new();
        {
            if let Ok(mut guard) = self.active_queries.lock() {
                guard.insert(query_id.clone(), (connection_id.clone(), token.clone()));
            }
        }
        let mut active_guard = ActiveQueryGuard {
            map: &self.active_queries,
            query_id,
            token: token.clone(),
            completed: false,
        };
        let res = self
            .execute_sql_inner(&connection_id, sql, database, schema, max_rows, Some(token))
            .await;
        active_guard.completed = true;
        res
    }

    pub async fn cancel_query(&self, query_id: String) -> bool {
        let token = self
            .active_queries
            .lock()
            .ok()
            .and_then(|guard| guard.get(&query_id).map(|(_, token)| token.clone()));
        if let Some(token) = token {
            token.cancel();
            true
        } else {
            false
        }
    }

    pub fn trust_ssh_host_key(
        &self,
        host: String,
        port: u16,
        public_key_openssh: String,
        replace_existing: bool,
    ) -> Result<(), DbxError> {
        ssh_tunnel::trust_host_key(&host, port, &public_key_openssh, replace_existing)
            .map_err(|message| DbxError::Connection { message })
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
                let effective_db = database
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .or_else(|| {
                        entry
                            .config
                            .database
                            .as_deref()
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                    });
                let mut conn = mysql_driver::get_conn_with_health_check(p)
                    .await
                    .map_err(|e| DbxError::Connection { message: e })?;
                if let Some(db) = effective_db {
                    if let Err(e) = mysql_driver::select_session_database(&mut conn, db).await {
                        let _ = tokio::time::timeout(Duration::from_secs(3), conn.disconnect()).await;
                        return Err(DbxError::Query { message: e });
                    }
                }
                let rt_handle = tokio::runtime::Handle::current();
                let mut guard = CleanupGuard::new(conn, move |conn| {
                    rt_handle.spawn(async move {
                        let _ = tokio::time::timeout(Duration::from_secs(3), conn.disconnect()).await;
                    });
                });
                {
                    let Some(conn) = guard.as_mut() else {
                        return Err(DbxError::Connection {
                            message: "Internal error: missing MySQL connection".into(),
                        });
                    };
                    if let Err(e) = mysql_driver::execute_transaction_statement_on_conn(
                        conn,
                        "START TRANSACTION",
                        None,
                    )
                    .await
                    {
                        if let Some(conn) = guard.disarm() {
                            let _ =
                                tokio::time::timeout(Duration::from_secs(3), conn.disconnect())
                                    .await;
                        }
                        return Err(DbxError::Query {
                            message: format_mysql_tx_error(e),
                        });
                    }
                }

                let mut total_affected = 0u64;
                for stmt in &non_empty {
                    let exec_res = {
                        let Some(conn) = guard.as_mut() else {
                            return Err(DbxError::Connection {
                                message: "Internal error: missing MySQL connection".into(),
                            });
                        };
                        mysql_driver::execute_transaction_statement_on_conn(conn, stmt, Some(10_000))
                            .await
                    };
                    match exec_res {
                        Ok(exec) => {
                            total_affected = total_affected.saturating_add(exec.result.affected_rows);
                        }
                        Err(err) => {
                            let rb_res = match guard.as_mut() {
                                Some(conn) => mysql_driver::rollback_open_transaction(conn).await,
                                None => Err("missing connection".into()),
                            };
                            if rb_res.is_ok() {
                                let _ = guard.disarm();
                            } else if let Some(conn) = guard.disarm() {
                                let _ =
                                    tokio::time::timeout(Duration::from_secs(3), conn.disconnect())
                                        .await;
                            }
                            return Err(DbxError::Query {
                                message: format_mysql_tx_error(err),
                            });
                        }
                    }
                }

                let commit_res = {
                    let Some(conn) = guard.as_mut() else {
                        return Err(DbxError::Connection {
                            message: "Internal error: missing MySQL connection".into(),
                        });
                    };
                    mysql_driver::execute_transaction_statement_on_conn(conn, "COMMIT", None).await
                };
                if let Err(err) = commit_res {
                    let rb_res = match guard.as_mut() {
                        Some(conn) => mysql_driver::rollback_open_transaction(conn).await,
                        None => Err("missing connection".into()),
                    };
                    if rb_res.is_ok() {
                        let _ = guard.disarm();
                    } else if let Some(conn) = guard.disarm() {
                        let _ =
                            tokio::time::timeout(Duration::from_secs(3), conn.disconnect()).await;
                    }
                    return Err(DbxError::Query {
                        message: format_mysql_tx_error(err),
                    });
                }
                let _ = guard.disarm();
                Ok(total_affected)
            }
            ActivePool::PostgreSql { .. } => {
                let p = Self::get_pg_pool(&entry, database.as_deref()).await?;
                let client = pg_driver::checkout_postgres_client(&p, None, Duration::from_secs(10))
                    .await
                    .map_err(|e| DbxError::Connection { message: e })?;

                let guard = CleanupGuard::new(client, |client| {
                    let _ = deadpool_postgres::Object::take(client);
                });

                {
                    let Some(client) = guard.as_ref() else {
                        return Err(DbxError::Connection {
                            message: "Internal error: missing PostgreSQL client".into(),
                        });
                    };
                    if let Err(e) = client.batch_execute("BEGIN").await {
                        // Guard drops and takes client out of the pool because BEGIN state may be uncertain.
                        return Err(DbxError::Query {
                            message: pg_driver::pg_error_to_string_plain(e),
                        });
                    }
                }

                if let Some(s) = schema.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    let set_path = pg_driver::postgres_set_search_path_sql(
                        s,
                        pg_driver::PostgresSearchPathContext::LocalTransaction,
                    );
                    let set_res = {
                        let Some(client) = guard.as_ref() else {
                            return Err(DbxError::Connection {
                                message: "Internal error: missing PostgreSQL client".into(),
                            });
                        };
                        client.batch_execute(&set_path).await
                    };
                    if let Err(err) = set_res {
                        let rb_ok = match guard.as_ref() {
                            Some(client) => client.batch_execute("ROLLBACK").await.is_ok(),
                            None => false,
                        };
                        if rb_ok {
                            let _ = guard.disarm();
                        }
                        return Err(DbxError::Query {
                            message: pg_driver::pg_error_to_string_plain(err),
                        });
                    }
                }

                let mut total_affected = 0u64;
                for stmt in &non_empty {
                    let exec_res = {
                        let Some(client) = guard.as_ref() else {
                            return Err(DbxError::Connection {
                                message: "Internal error: missing PostgreSQL client".into(),
                            });
                        };
                        client.simple_query(stmt.as_str()).await
                    };
                    match exec_res {
                        Ok(messages) => {
                            for msg in messages {
                                if let deadpool_postgres::tokio_postgres::SimpleQueryMessage::CommandComplete(affected) = msg {
                                    total_affected = total_affected.saturating_add(affected);
                                }
                            }
                        }
                        Err(err) => {
                            let rb_ok = match guard.as_ref() {
                                Some(client) => client.batch_execute("ROLLBACK").await.is_ok(),
                                None => false,
                            };
                            if rb_ok {
                                let _ = guard.disarm();
                            }
                            return Err(DbxError::Query {
                                message: pg_driver::pg_error_to_string_plain(err),
                            });
                        }
                    }
                }

                let commit_res = {
                    let Some(client) = guard.as_ref() else {
                        return Err(DbxError::Connection {
                            message: "Internal error: missing PostgreSQL client".into(),
                        });
                    };
                    client.batch_execute("COMMIT").await
                };
                if let Err(err) = commit_res {
                    let rb_ok = match guard.as_ref() {
                        Some(client) => client.batch_execute("ROLLBACK").await.is_ok(),
                        None => false,
                    };
                    if rb_ok {
                        let _ = guard.disarm();
                    }
                    return Err(DbxError::Query {
                        message: pg_driver::pg_error_to_string_plain(err),
                    });
                }
                let _ = guard.disarm();
                Ok(total_affected)
            }
            ActivePool::Sqlite(pool) => sqlite_driver::execute_sql_transaction(pool, non_empty)
                .await
                .map_err(|e| DbxError::Query { message: e }),
            ActivePool::Redis(_) => Err(DbxError::Unsupported {
                message: "Transactions via SQL are not supported for Redis".into(),
            }),
        }
    }

    /// Starts a dedicated pinned-connection manual transaction session keyed by `session_id` (typically a SQL tab ID).
    pub async fn begin_transaction_session(
        &self,
        connection_id: String,
        session_id: String,
        database: Option<String>,
        schema: Option<String>,
    ) -> Result<(), DbxError> {
        let old = self.tx_sessions.write().await.remove(&session_id);
        if let Some(prev) = old {
            close_pinned_tx_entry(prev).await;
        }

        let entry = self.get_entry(&connection_id).await?;
        let pinned = match &entry.pool {
            ActivePool::MySql(p) => {
                let effective_db = database
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .or_else(|| {
                        entry
                            .config
                            .database
                            .as_deref()
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                    });
                let mut conn = mysql_driver::get_conn_with_health_check(p)
                    .await
                    .map_err(|e| DbxError::Connection { message: e })?;
                if let Some(db) = effective_db {
                    if let Err(e) = mysql_driver::select_session_database(&mut conn, db).await {
                        let _ = tokio::time::timeout(Duration::from_secs(3), conn.disconnect()).await;
                        return Err(DbxError::Query { message: e });
                    }
                }
                if let Err(e) = mysql_driver::execute_transaction_statement_on_conn(
                    &mut conn,
                    "START TRANSACTION",
                    None,
                )
                .await
                {
                    let _ = tokio::time::timeout(Duration::from_secs(3), conn.disconnect()).await;
                    return Err(DbxError::Query {
                        message: format_mysql_tx_error(e),
                    });
                }
                PinnedTxConn::MySql(conn)
            }
            ActivePool::PostgreSql { default_db, .. } => {
                let target_db = database
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or(default_db.as_str());
                let p = Self::get_pg_pool(&entry, Some(target_db)).await?;
                let client = pg_driver::checkout_postgres_client(&p, None, Duration::from_secs(10))
                    .await
                    .map_err(|e| DbxError::Connection { message: e })?;
                if let Err(e) = client.batch_execute("BEGIN").await {
                    let _ = deadpool_postgres::Object::take(client);
                    return Err(DbxError::Query {
                        message: pg_driver::pg_error_to_string_plain(e),
                    });
                }
                if let Some(s) = schema.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    let set_path = pg_driver::postgres_set_search_path_sql(
                        s,
                        pg_driver::PostgresSearchPathContext::LocalTransaction,
                    );
                    if let Err(e) = client.batch_execute(&set_path).await {
                        if client.batch_execute("ROLLBACK").await.is_err() {
                            let _ = deadpool_postgres::Object::take(client);
                        }
                        return Err(DbxError::Query {
                            message: pg_driver::pg_error_to_string_plain(e),
                        });
                    }
                }
                let url = build_connection_url(
                    &entry.config,
                    &entry.effective_host,
                    entry.effective_port,
                    Some(target_db),
                );
                let cancel_context = pg_driver::build_postgres_cancel_context(&url);
                PinnedTxConn::PostgreSql {
                    client,
                    cancel_context,
                }
            }
            ActivePool::Sqlite(pool) => {
                let (conn, interrupt_handle) = sqlite_driver::open_tx_connection(pool)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                PinnedTxConn::Sqlite {
                    conn,
                    interrupt_handle,
                }
            }
            ActivePool::Redis(_) => {
                return Err(DbxError::Unsupported {
                    message: "Transactions via SQL are not supported for Redis".into(),
                });
            }
        };

        let tx_entry = Arc::new(TxSessionEntry {
            connection_id,
            conn: tokio::sync::Mutex::new(Some(pinned)),
            active_cancel: std::sync::Mutex::new(None),
        });
        let replaced = self.tx_sessions.write().await.insert(session_id, tx_entry);
        if let Some(prev) = replaced {
            close_pinned_tx_entry(prev).await;
        }
        Ok(())
    }

    /// Executes a SQL statement on the pinned connection belonging to `session_id`.
    pub async fn execute_sql_in_session(
        &self,
        session_id: String,
        query_id: Option<String>,
        sql: String,
        max_rows: Option<u32>,
    ) -> Result<NativeQueryResult, DbxError> {
        let tx_entry = {
            let guard = self.tx_sessions.read().await;
            guard.get(&session_id).cloned()
        }
        .ok_or_else(|| DbxError::Query {
            message: "当前标签页的手动事务会话已失效，请重新开启手动事务。".into(),
        })?;

        let token = CancellationToken::new();
        let mut active_guard = query_id
            .as_deref()
            .filter(|id| !id.is_empty())
            .map(|id| {
                if let Ok(mut guard) = self.active_queries.lock() {
                    guard.insert(id.to_string(), (tx_entry.connection_id.clone(), token.clone()));
                }
                ActiveQueryGuard {
                    map: &self.active_queries,
                    query_id: id.to_string(),
                    token: token.clone(),
                    completed: false,
                }
            });

        let row_limit = max_rows.map(|v| v as usize);
        let spawned_tx_entry = Arc::clone(&tx_entry);
        let spawned_token = token.clone();
        let (exec_result, should_remove_session) = tokio::spawn(async move {
            let mut conn_guard = spawned_tx_entry.conn.lock().await;
            if let Ok(mut cancel_slot) = spawned_tx_entry.active_cancel.lock() {
                *cancel_slot = Some(spawned_token.clone());
            }
            let tx_cancel_cleanup = CleanupGuard::new(Arc::clone(&spawned_tx_entry), |entry| {
                if let Ok(mut cancel_slot) = entry.active_cancel.lock() {
                    *cancel_slot = None;
                }
            });

            let Some(pinned) = conn_guard.as_mut() else {
                drop(tx_cancel_cleanup);
                return (
                    Err(DbxError::Query {
                        message: "当前标签页的手动事务会话已关闭，请重新开启手动事务。".into(),
                    }),
                    false,
                );
            };

            if let PinnedTxConn::Sqlite {
                conn,
                interrupt_handle,
            } = pinned
            {
                let res = sqlite_driver::execute_sql(
                    conn.clone(),
                    interrupt_handle.clone(),
                    sql,
                    row_limit,
                    DEFAULT_MAX_RESULT_BYTES,
                    Some(spawned_token.clone()),
                )
                .await
                .map_err(|e| DbxError::Query { message: e });
                drop(tx_cancel_cleanup);
                return (Ok(Err(res)), false);
            }

            let outcome = match pinned {
                PinnedTxConn::MySql(conn) => {
                    let query_res = tokio::select! {
                        biased;
                        _ = spawned_token.cancelled() => None,
                        res = mysql_driver::execute_query_on_conn_with_limits(
                            conn,
                            &sql,
                            false,
                            row_limit,
                            Some(DEFAULT_MAX_RESULT_BYTES),
                            &[],
                            mysql_driver::MySqlQueryDialect::default(),
                            None,
                        ) => Some(res),
                    };

                    match query_res {
                        Some(Ok(res)) => (Ok(res.result), false),
                        Some(Err(e)) => (Err(DbxError::Query { message: e }), false),
                        None => {
                            let kill_opts = conn.opts().clone();
                            let kill_conn_id = conn.id();
                            let taken = conn_guard.take();
                            drop(conn_guard);
                            let _ = mysql_driver::kill_query_with_opts(
                                kill_opts,
                                kill_conn_id,
                                Duration::from_secs(5),
                            )
                            .await;
                            if let Some(PinnedTxConn::MySql(c)) = taken {
                                let _ =
                                    tokio::time::timeout(Duration::from_secs(3), c.disconnect())
                                        .await;
                            }
                            (
                                Err(DbxError::Query {
                                    message: execution::QUERY_CANCELED.to_string(),
                                }),
                                true,
                            )
                        }
                    }
                }
                PinnedTxConn::PostgreSql {
                    client,
                    cancel_context,
                } => {
                    let limit = row_limit.unwrap_or(10_000);
                    let pg_cancel = client.cancel_token();
                    let cancel_ctx = cancel_context.clone();
                    let query_res = tokio::select! {
                        biased;
                        _ = spawned_token.cancelled() => {
                            pg_driver::cancel_postgres_query(pg_cancel, cancel_ctx.as_ref(), Duration::from_secs(5)).await;
                            None
                        }
                        res = pg_driver::execute_query_on_client_unnamed(client, &sql, limit) => Some(res),
                    };

                    match query_res {
                        Some(Ok(res)) => (Ok(res), false),
                        Some(Err(e)) => (Err(DbxError::Query { message: e }), false),
                        None => {
                            let taken = conn_guard.take();
                            drop(conn_guard);
                            if let Some(PinnedTxConn::PostgreSql { client, .. }) = taken {
                                let _ = deadpool_postgres::Object::take(client);
                            }
                            (
                                Err(DbxError::Query {
                                    message: execution::QUERY_CANCELED.to_string(),
                                }),
                                true,
                            )
                        }
                    }
                }
                PinnedTxConn::Sqlite { .. } => unreachable!("handled above"),
            };

            drop(tx_cancel_cleanup);
            (outcome.0.map(Ok), outcome.1)
        })
        .await
        .map_err(|e| DbxError::Query {
            message: format!("Session SQL execution task failed: {e}"),
        })?;

        if should_remove_session {
            self.tx_sessions.write().await.remove(&session_id);
        }
        if let Some(ref mut g) = active_guard {
            g.completed = true;
        }

        match exec_result? {
            Ok(result) => {
                let (rows_json, byte_truncated) =
                    convert_rows_with_byte_cap(result.rows, DEFAULT_MAX_RESULT_BYTES);
                Ok(NativeQueryResult {
                    columns: result.columns,
                    column_types: result.column_types,
                    rows_json,
                    affected_rows: result.affected_rows,
                    execution_time_ms: result.execution_time_ms as u64,
                    truncated: result.truncated || byte_truncated,
                })
            }
            Err(native_res) => native_res,
        }
    }

    /// Commits the pinned transaction session. If `reopen` is true, immediately starts a new transaction on the same pinned connection.
    pub async fn commit_transaction_session(
        &self,
        session_id: String,
        reopen: bool,
        schema: Option<String>,
    ) -> Result<(), DbxError> {
        let tx_entry = {
            let guard = self.tx_sessions.read().await;
            guard.get(&session_id).cloned()
        }
        .ok_or_else(|| DbxError::Query {
            message: "当前标签页没有活动中的手动事务会话。".into(),
        })?;

        let mut conn_guard = tx_entry.conn.lock().await;
        let Some(pinned) = conn_guard.as_mut() else {
            drop(conn_guard);
            self.tx_sessions.write().await.remove(&session_id);
            return Err(DbxError::Query {
                message: "当前标签页的手动事务会话已关闭。".into(),
            });
        };

        let mut must_discard = false;
        let res: Result<(), DbxError> = match pinned {
            PinnedTxConn::MySql(conn) => {
                if let Err(e) =
                    mysql_driver::execute_transaction_statement_on_conn(conn, "COMMIT", None).await
                {
                    must_discard = true;
                    Err(DbxError::Query {
                        message: format_mysql_tx_error(e),
                    })
                } else if reopen {
                    mysql_driver::execute_transaction_statement_on_conn(
                        conn,
                        "START TRANSACTION",
                        None,
                    )
                    .await
                    .map(|_| ())
                    .map_err(|e| {
                        must_discard = true;
                        DbxError::Query {
                            message: format_mysql_tx_error(e),
                        }
                    })
                } else {
                    Ok(())
                }
            }
            PinnedTxConn::PostgreSql { client, .. } => {
                if let Err(e) = client.batch_execute("COMMIT").await {
                    must_discard = true;
                    Err(DbxError::Query {
                        message: pg_driver::pg_error_to_string_plain(e),
                    })
                } else if reopen {
                    if let Err(e) = client.batch_execute("BEGIN").await {
                        must_discard = true;
                        Err(DbxError::Query {
                            message: pg_driver::pg_error_to_string_plain(e),
                        })
                    } else if let Some(s) = schema.as_deref().map(str::trim).filter(|s| !s.is_empty())
                    {
                        let set_path = pg_driver::postgres_set_search_path_sql(
                            s,
                            pg_driver::PostgresSearchPathContext::LocalTransaction,
                        );
                        client.batch_execute(&set_path).await.map_err(|e| {
                            must_discard = true;
                            DbxError::Query {
                                message: pg_driver::pg_error_to_string_plain(e),
                            }
                        })
                    } else {
                        Ok(())
                    }
                } else {
                    Ok(())
                }
            }
            PinnedTxConn::Sqlite { conn, .. } => {
                if let Err(e) = sqlite_driver::exec_simple(conn.clone(), "COMMIT").await {
                    must_discard = true;
                    Err(DbxError::Query { message: e })
                } else if reopen {
                    sqlite_driver::exec_simple(conn.clone(), "BEGIN")
                        .await
                        .map_err(|e| {
                            must_discard = true;
                            DbxError::Query { message: e }
                        })
                } else {
                    Ok(())
                }
            }
        };

        if must_discard {
            let taken = conn_guard.take();
            drop(conn_guard);
            self.tx_sessions.write().await.remove(&session_id);
            match taken {
                Some(PinnedTxConn::MySql(c)) => {
                    let _ = tokio::time::timeout(Duration::from_secs(3), c.disconnect()).await;
                }
                Some(PinnedTxConn::PostgreSql { client, .. }) => {
                    let _ = deadpool_postgres::Object::take(client);
                }
                Some(PinnedTxConn::Sqlite { conn, .. }) => {
                    let _ = sqlite_driver::exec_simple(conn, "ROLLBACK").await;
                }
                None => {}
            }
        } else if res.is_ok() && !reopen {
            let _ = conn_guard.take();
            drop(conn_guard);
            self.tx_sessions.write().await.remove(&session_id);
        }
        res
    }

    /// Rolls back the pinned transaction session. If `reopen` is true, starts a fresh transaction on the same pinned connection.
    pub async fn rollback_transaction_session(
        &self,
        session_id: String,
        reopen: bool,
        schema: Option<String>,
    ) -> Result<(), DbxError> {
        let tx_entry = {
            let guard = self.tx_sessions.read().await;
            guard.get(&session_id).cloned()
        }
        .ok_or_else(|| DbxError::Query {
            message: "当前标签页没有活动中的手动事务会话。".into(),
        })?;

        let mut conn_guard = tx_entry.conn.lock().await;
        let Some(pinned) = conn_guard.as_mut() else {
            drop(conn_guard);
            self.tx_sessions.write().await.remove(&session_id);
            return Err(DbxError::Query {
                message: "当前标签页的手动事务会话已关闭。".into(),
            });
        };

        let mut must_discard = false;
        let res: Result<(), DbxError> = match pinned {
            PinnedTxConn::MySql(conn) => {
                if let Err(e) = mysql_driver::rollback_open_transaction(conn).await {
                    must_discard = true;
                    Err(DbxError::Query { message: e })
                } else if reopen {
                    mysql_driver::execute_transaction_statement_on_conn(
                        conn,
                        "START TRANSACTION",
                        None,
                    )
                    .await
                    .map(|_| ())
                    .map_err(|e| {
                        must_discard = true;
                        DbxError::Query {
                            message: format_mysql_tx_error(e),
                        }
                    })
                } else {
                    Ok(())
                }
            }
            PinnedTxConn::PostgreSql { client, .. } => {
                if let Err(e) = client.batch_execute("ROLLBACK").await {
                    must_discard = true;
                    Err(DbxError::Query {
                        message: pg_driver::pg_error_to_string_plain(e),
                    })
                } else if reopen {
                    if let Err(e) = client.batch_execute("BEGIN").await {
                        must_discard = true;
                        Err(DbxError::Query {
                            message: pg_driver::pg_error_to_string_plain(e),
                        })
                    } else if let Some(s) = schema.as_deref().map(str::trim).filter(|s| !s.is_empty())
                    {
                        let set_path = pg_driver::postgres_set_search_path_sql(
                            s,
                            pg_driver::PostgresSearchPathContext::LocalTransaction,
                        );
                        client.batch_execute(&set_path).await.map_err(|e| {
                            must_discard = true;
                            DbxError::Query {
                                message: pg_driver::pg_error_to_string_plain(e),
                            }
                        })
                    } else {
                        Ok(())
                    }
                } else {
                    Ok(())
                }
            }
            PinnedTxConn::Sqlite { conn, .. } => {
                if let Err(e) = sqlite_driver::exec_simple(conn.clone(), "ROLLBACK").await {
                    must_discard = true;
                    Err(DbxError::Query { message: e })
                } else if reopen {
                    sqlite_driver::exec_simple(conn.clone(), "BEGIN")
                        .await
                        .map_err(|e| {
                            must_discard = true;
                            DbxError::Query { message: e }
                        })
                } else {
                    Ok(())
                }
            }
        };

        if must_discard {
            let taken = conn_guard.take();
            drop(conn_guard);
            self.tx_sessions.write().await.remove(&session_id);
            match taken {
                Some(PinnedTxConn::MySql(c)) => {
                    let _ = tokio::time::timeout(Duration::from_secs(3), c.disconnect()).await;
                }
                Some(PinnedTxConn::PostgreSql { client, .. }) => {
                    let _ = deadpool_postgres::Object::take(client);
                }
                Some(PinnedTxConn::Sqlite { conn, .. }) => {
                    let _ = sqlite_driver::exec_simple(conn, "ROLLBACK").await;
                }
                None => {}
            }
        } else if res.is_ok() && !reopen {
            let _ = conn_guard.take();
            drop(conn_guard);
            self.tx_sessions.write().await.remove(&session_id);
        }
        res
    }

    /// Closes and rolls back any open pinned transaction session for `session_id`.
    pub async fn close_transaction_session(&self, session_id: String) {
        let removed = self.tx_sessions.write().await.remove(&session_id);
        if let Some(entry) = removed {
            close_pinned_tx_entry(entry).await;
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
        let page = match &entry.pool {
            ActivePool::Redis(RedisActivePool::Direct(_)) => {
                let mut conn = get_redis_direct_conn(&entry, db_index, "redis_scan_keys").await?;
                redis_driver::scan_keys_batch(&mut conn, cursor, &pattern, count as usize, 8, true)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?
            }
            ActivePool::Redis(RedisActivePool::Cluster(cluster_pool)) => {
                redis_driver::scan_cluster_keys_batch_in_db(
                    cluster_pool,
                    db_index,
                    cursor,
                    &pattern,
                    count as usize,
                    8,
                    true,
                )
                .await
                .map_err(|e| DbxError::Query { message: e })?
            }
            _ => {
                return Err(DbxError::Unsupported {
                    message: "redis_scan_keys is only valid for Redis connections".into(),
                })
            }
        };
        Ok(NativeRedisScanPage {
            next_cursor: page.cursor,
            keys: page
                .keys
                .into_iter()
                .map(|k| NativeRedisKey {
                    key: k.key_display,
                    key_raw_base64: k.key_raw,
                    key_type: k.key_type,
                    ttl: k.ttl,
                })
                .collect(),
        })
    }

    pub async fn redis_delete_key(
        &self,
        connection_id: String,
        db_index: u32,
        key: String,
        key_raw_base64: Option<String>,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        let key_bytes = resolve_redis_key_bytes(&key, key_raw_base64.as_deref())?;
        match &entry.pool {
            ActivePool::Redis(RedisActivePool::Direct(_)) => {
                let mut conn = get_redis_direct_conn(&entry, db_index, "redis_delete_key").await?;
                redis_driver::delete_key(&mut conn, &key_bytes)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            ActivePool::Redis(RedisActivePool::Cluster(cluster_pool)) => {
                let mut conn = redis_driver::cluster_key_connection_in_db(cluster_pool, &key_bytes, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::delete_key(&mut conn, &key_bytes)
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
        old_key_raw_base64: Option<String>,
        new_key: String,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        let old_key_bytes = resolve_redis_key_bytes(&old_key, old_key_raw_base64.as_deref())?;
        match &entry.pool {
            ActivePool::Redis(RedisActivePool::Direct(_)) => {
                let mut conn = get_redis_direct_conn(&entry, db_index, "redis_rename_key").await?;
                redis_driver::rename_key(&mut conn, &old_key_bytes, new_key.as_bytes())
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            ActivePool::Redis(RedisActivePool::Cluster(cluster_pool)) => {
                let mut conn = redis_driver::cluster_key_connection_in_db(cluster_pool, &old_key_bytes, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::rename_key(&mut conn, &old_key_bytes, new_key.as_bytes())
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
            ActivePool::Redis(RedisActivePool::Direct(_)) => {
                let mut conn = get_redis_direct_conn(&entry, db_index, "redis_flush_db").await?;
                redis_driver::flush_db(&mut conn)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            ActivePool::Redis(RedisActivePool::Cluster(cluster_pool)) => {
                redis_driver::flush_cluster_in_db(cluster_pool, db_index)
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
        key_raw_base64: Option<String>,
    ) -> Result<NativeRedisValueDetail, DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        let key_bytes = resolve_redis_key_bytes(&key, key_raw_base64.as_deref())?;

        let val = match &entry.pool {
            ActivePool::Redis(RedisActivePool::Direct(_)) => {
                let mut conn = get_redis_direct_conn(&entry, db_index, "redis_get_value").await?;
                redis_driver::get_value(&mut conn, &key_bytes)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?
            }
            ActivePool::Redis(RedisActivePool::Cluster(cluster_pool)) => {
                let mut conn = redis_driver::cluster_key_connection_in_db(cluster_pool, &key_bytes, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::get_value(&mut conn, &key_bytes)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?
            }
            _ => {
                return Err(DbxError::Unsupported {
                    message: "redis_get_value is only valid for Redis connections".into(),
                })
            }
        };

        let mut entries = Vec::new();
        let mut is_binary = false;
        let mut raw_base64: Option<String> = None;
        let mut truncated = false;
        let mut total_bytes: Option<u64> = None;
        let mut total_count: Option<u64> = None;
        let value_text = match &val.data {
            redis_driver::RedisValueData::String {
                content,
                total_bytes: tb,
                truncated: is_trunc,
            } => {
                let (decoded, binary) = decode_redis_blob_with_flag(content);
                is_binary = binary;
                raw_base64 = Some(content.raw_base64.clone());
                truncated = *is_trunc;
                total_bytes = *tb;
                decoded
            }
            redis_driver::RedisValueData::Json { value } => value.clone(),
            redis_driver::RedisValueData::Hash { items, total, .. } => {
                total_count = Some(*total);
                truncated = (items.len() as u64) < *total;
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
            redis_driver::RedisValueData::List { items, total, .. } => {
                total_count = Some(*total);
                truncated = (items.len() as u64) < *total;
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
            redis_driver::RedisValueData::Set { items, total, .. } => {
                total_count = Some(*total);
                truncated = (items.len() as u64) < *total;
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
            redis_driver::RedisValueData::Zset { items, total, .. } => {
                total_count = Some(*total);
                truncated = (items.len() as u64) < *total;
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
            redis_driver::RedisValueData::Stream {
                entries: stream_entries,
                total,
                ..
            } => {
                total_count = *total;
                if let Some(t) = *total {
                    truncated = (stream_entries.len() as u64) < t;
                }
                let mut arr = Vec::new();
                for item in stream_entries {
                    let mut field_map = serde_json::Map::new();
                    for f in &item.fields {
                        field_map.insert(f.field.clone(), serde_json::Value::String(f.value.clone()));
                    }
                    let fields_json = serde_json::to_string(&serde_json::Value::Object(field_map.clone()))
                        .unwrap_or_else(|_| "{}".to_string());
                    arr.push(serde_json::json!({
                        "id": item.id,
                        "fields": field_map,
                    }));
                    entries.push(NativeRedisEntry {
                        field: Some(item.id.clone()),
                        value: fields_json,
                        score: None,
                        index: None,
                    });
                }
                serde_json::to_string_pretty(&serde_json::Value::Array(arr)).unwrap_or_default()
            }
            other => serde_json::to_string_pretty(other).unwrap_or_else(|_| format!("{other:?}")),
        };

        Ok(NativeRedisValueDetail {
            key: val.key_display,
            key_raw_base64: val.key_raw,
            redis_type: val.redis_type,
            ttl: val.ttl,
            value_text,
            entries,
            is_binary,
            raw_base64,
            truncated,
            total_bytes,
            total_count,
        })
    }

    pub async fn redis_set_string(
        &self,
        connection_id: String,
        db_index: u32,
        key: String,
        key_raw_base64: Option<String>,
        value: String,
        ttl: Option<i64>,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        let key_bytes = resolve_redis_key_bytes(&key, key_raw_base64.as_deref())?;
        match &entry.pool {
            ActivePool::Redis(RedisActivePool::Direct(_)) => {
                let mut conn = get_redis_direct_conn(&entry, db_index, "redis_set_string").await?;
                redis_driver::set_string(&mut conn, &key_bytes, &value, ttl)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            ActivePool::Redis(RedisActivePool::Cluster(cluster_pool)) => {
                let mut conn = redis_driver::cluster_key_connection_in_db(cluster_pool, &key_bytes, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::set_string(&mut conn, &key_bytes, &value, ttl)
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
        key_raw_base64: Option<String>,
        ttl: i64,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        let key_bytes = resolve_redis_key_bytes(&key, key_raw_base64.as_deref())?;
        match &entry.pool {
            ActivePool::Redis(RedisActivePool::Direct(_)) => {
                let mut conn = get_redis_direct_conn(&entry, db_index, "redis_set_ttl").await?;
                redis_driver::set_ttl(&mut conn, &key_bytes, ttl)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            ActivePool::Redis(RedisActivePool::Cluster(cluster_pool)) => {
                let mut conn = redis_driver::cluster_key_connection_in_db(cluster_pool, &key_bytes, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::set_ttl(&mut conn, &key_bytes, ttl)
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
        key_raw_base64: Option<String>,
        field: String,
        value: String,
        ttl: Option<i64>,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        let key_bytes = resolve_redis_key_bytes(&key, key_raw_base64.as_deref())?;
        match &entry.pool {
            ActivePool::Redis(RedisActivePool::Direct(_)) => {
                let mut conn = get_redis_direct_conn(&entry, db_index, "redis_hash_set").await?;
                redis_driver::hash_set(&mut conn, &key_bytes, &field, &value, ttl)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            ActivePool::Redis(RedisActivePool::Cluster(cluster_pool)) => {
                let mut conn = redis_driver::cluster_key_connection_in_db(cluster_pool, &key_bytes, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::hash_set(&mut conn, &key_bytes, &field, &value, ttl)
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
        key_raw_base64: Option<String>,
        field: String,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        let key_bytes = resolve_redis_key_bytes(&key, key_raw_base64.as_deref())?;
        match &entry.pool {
            ActivePool::Redis(RedisActivePool::Direct(_)) => {
                let mut conn = get_redis_direct_conn(&entry, db_index, "redis_hash_del").await?;
                redis_driver::hash_del(&mut conn, &key_bytes, &field)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            ActivePool::Redis(RedisActivePool::Cluster(cluster_pool)) => {
                let mut conn = redis_driver::cluster_key_connection_in_db(cluster_pool, &key_bytes, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::hash_del(&mut conn, &key_bytes, &field)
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
        key_raw_base64: Option<String>,
        value: String,
        ttl: Option<i64>,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        let key_bytes = resolve_redis_key_bytes(&key, key_raw_base64.as_deref())?;
        match &entry.pool {
            ActivePool::Redis(RedisActivePool::Direct(_)) => {
                let mut conn = get_redis_direct_conn(&entry, db_index, "redis_list_push").await?;
                redis_driver::list_push(
                    &mut conn,
                    &key_bytes,
                    &value,
                    ttl,
                    redis_driver::ListPushSide::Right,
                )
                .await
                .map_err(|e| DbxError::Query { message: e })
            }
            ActivePool::Redis(RedisActivePool::Cluster(cluster_pool)) => {
                let mut conn = redis_driver::cluster_key_connection_in_db(cluster_pool, &key_bytes, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::list_push(
                    &mut conn,
                    &key_bytes,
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
        key_raw_base64: Option<String>,
        index: i64,
        value: String,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        let key_bytes = resolve_redis_key_bytes(&key, key_raw_base64.as_deref())?;
        match &entry.pool {
            ActivePool::Redis(RedisActivePool::Direct(_)) => {
                let mut conn = get_redis_direct_conn(&entry, db_index, "redis_list_set").await?;
                redis_driver::list_set(&mut conn, &key_bytes, index, &value)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            ActivePool::Redis(RedisActivePool::Cluster(cluster_pool)) => {
                let mut conn = redis_driver::cluster_key_connection_in_db(cluster_pool, &key_bytes, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::list_set(&mut conn, &key_bytes, index, &value)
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
        key_raw_base64: Option<String>,
        index: i64,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        let key_bytes = resolve_redis_key_bytes(&key, key_raw_base64.as_deref())?;
        match &entry.pool {
            ActivePool::Redis(RedisActivePool::Direct(_)) => {
                let mut conn = get_redis_direct_conn(&entry, db_index, "redis_list_remove").await?;
                redis_driver::list_remove(&mut conn, &key_bytes, index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            ActivePool::Redis(RedisActivePool::Cluster(cluster_pool)) => {
                let mut conn = redis_driver::cluster_key_connection_in_db(cluster_pool, &key_bytes, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::list_remove(&mut conn, &key_bytes, index)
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
        key_raw_base64: Option<String>,
        member: String,
        ttl: Option<i64>,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        let key_bytes = resolve_redis_key_bytes(&key, key_raw_base64.as_deref())?;
        match &entry.pool {
            ActivePool::Redis(RedisActivePool::Direct(_)) => {
                let mut conn = get_redis_direct_conn(&entry, db_index, "redis_set_add").await?;
                redis_driver::set_add(&mut conn, &key_bytes, &member, ttl)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            ActivePool::Redis(RedisActivePool::Cluster(cluster_pool)) => {
                let mut conn = redis_driver::cluster_key_connection_in_db(cluster_pool, &key_bytes, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::set_add(&mut conn, &key_bytes, &member, ttl)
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
        key_raw_base64: Option<String>,
        member: String,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        let key_bytes = resolve_redis_key_bytes(&key, key_raw_base64.as_deref())?;
        match &entry.pool {
            ActivePool::Redis(RedisActivePool::Direct(_)) => {
                let mut conn = get_redis_direct_conn(&entry, db_index, "redis_set_remove").await?;
                redis_driver::set_remove(&mut conn, &key_bytes, &member)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            ActivePool::Redis(RedisActivePool::Cluster(cluster_pool)) => {
                let mut conn = redis_driver::cluster_key_connection_in_db(cluster_pool, &key_bytes, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::set_remove(&mut conn, &key_bytes, &member)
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
        key_raw_base64: Option<String>,
        member: String,
        score: f64,
        ttl: Option<i64>,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        let key_bytes = resolve_redis_key_bytes(&key, key_raw_base64.as_deref())?;
        match &entry.pool {
            ActivePool::Redis(RedisActivePool::Direct(_)) => {
                let mut conn = get_redis_direct_conn(&entry, db_index, "redis_zadd").await?;
                redis_driver::zadd(&mut conn, &key_bytes, &member, score, ttl)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            ActivePool::Redis(RedisActivePool::Cluster(cluster_pool)) => {
                let mut conn = redis_driver::cluster_key_connection_in_db(cluster_pool, &key_bytes, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::zadd(&mut conn, &key_bytes, &member, score, ttl)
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
        key_raw_base64: Option<String>,
        member: String,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        let key_bytes = resolve_redis_key_bytes(&key, key_raw_base64.as_deref())?;
        match &entry.pool {
            ActivePool::Redis(RedisActivePool::Direct(_)) => {
                let mut conn = get_redis_direct_conn(&entry, db_index, "redis_zrem").await?;
                redis_driver::zrem(&mut conn, &key_bytes, &member)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            ActivePool::Redis(RedisActivePool::Cluster(cluster_pool)) => {
                let mut conn = redis_driver::cluster_key_connection_in_db(cluster_pool, &key_bytes, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::zrem(&mut conn, &key_bytes, &member)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            _ => Err(DbxError::Unsupported {
                message: "redis_zrem is only valid for Redis connections".into(),
            }),
        }
    }

    pub async fn redis_stream_add(
        &self,
        connection_id: String,
        db_index: u32,
        key: String,
        key_raw_base64: Option<String>,
        entry_id: String,
        field: String,
        value: String,
        ttl: Option<i64>,
    ) -> Result<(), DbxError> {
        let entry = self.get_entry(&connection_id).await?;
        let key_bytes = resolve_redis_key_bytes(&key, key_raw_base64.as_deref())?;
        let effective_id = if entry_id.trim().is_empty() { "*" } else { entry_id.trim() };
        let pairs = vec![(field, value)];
        match &entry.pool {
            ActivePool::Redis(RedisActivePool::Direct(_)) => {
                let mut conn = get_redis_direct_conn(&entry, db_index, "redis_stream_add").await?;
                redis_driver::stream_add(&mut conn, &key_bytes, effective_id, &pairs, ttl)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            ActivePool::Redis(RedisActivePool::Cluster(cluster_pool)) => {
                let mut conn = redis_driver::cluster_key_connection_in_db(cluster_pool, &key_bytes, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                redis_driver::stream_add(&mut conn, &key_bytes, effective_id, &pairs, ttl)
                    .await
                    .map_err(|e| DbxError::Query { message: e })
            }
            _ => Err(DbxError::Unsupported {
                message: "redis_stream_add is only valid for Redis connections".into(),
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
        let skip_safety = is_allowed_redis_ops_command(&command);

        match &entry.pool {
            ActivePool::Redis(RedisActivePool::Direct(_)) => {
                let first_token = command
                    .split_whitespace()
                    .next()
                    .map(|s| s.to_ascii_uppercase())
                    .unwrap_or_default();
                if first_token == "SELECT" {
                    return Err(DbxError::Unsupported {
                        message: "Redis 控制台不支持直接执行 SELECT（避免污染并发共享连接），请通过左侧数据库列表切换当前库。".into(),
                    });
                }
                let mut conn = get_redis_direct_conn(&entry, db_index, "redis_execute_command").await?;
                let res = redis_driver::execute_console_command(&mut conn, db_index, &command, skip_safety)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                let rendered = match res.value {
                    serde_json::Value::String(s) => s,
                    other => serde_json::to_string_pretty(&other).unwrap_or_else(|_| other.to_string()),
                };
                Ok(rendered)
            }
            ActivePool::Redis(RedisActivePool::Cluster(cluster_pool)) => {
                let mut conn = redis_driver::cluster_any_connection_in_db(cluster_pool, db_index)
                    .await
                    .map_err(|e| DbxError::Query { message: e })?;
                let res = redis_driver::execute_console_command(&mut conn, db_index, &command, skip_safety)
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

    /// Starts a Redis Pub/Sub listener session in the background; messages are drained via `redis_pubsub_poll`.
    pub async fn redis_pubsub_subscribe(
        &self,
        connection_id: String,
        session_id: String,
        channels: Vec<String>,
        patterns: Vec<String>,
    ) -> Result<(), DbxError> {
        if let Some(prev) = self.pubsub_sessions.write().await.remove(&session_id) {
            prev.cancel_token.cancel();
        }
        let entry = self.get_entry(&connection_id).await?;
        let driver_cfg = to_redis_driver_config(&entry.config, &entry.effective_host, entry.effective_port);
        let mut pubsub = if matches!(entry.config.redis_mode, Some(NativeRedisMode::Sentinel)) {
            redis_driver::connect_sentinel_pubsub(&driver_cfg, Duration::from_secs(10))
                .await
                .map_err(|e| DbxError::Connection { message: e })?
        } else {
            redis_driver::connect_pubsub(
                &driver_cfg,
                &entry.effective_host,
                entry.effective_port,
                Duration::from_secs(10),
            )
            .await
            .map_err(|e| DbxError::Connection { message: e })?
        };

        let clean_channels: Vec<String> = channels
            .into_iter()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect();
        let clean_patterns: Vec<String> = patterns
            .into_iter()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect();

        if clean_channels.is_empty() && clean_patterns.is_empty() {
            return Err(DbxError::Query {
                message: "请至少提供一个订阅频道或模式（如 *）".into(),
            });
        }

        for ch in &clean_channels {
            pubsub
                .subscribe(ch)
                .await
                .map_err(|e| DbxError::Query { message: e.to_string() })?;
        }
        for pat in &clean_patterns {
            pubsub
                .psubscribe(pat)
                .await
                .map_err(|e| DbxError::Query { message: e.to_string() })?;
        }

        let cancel_token = CancellationToken::new();
        let messages = Arc::new(std::sync::Mutex::new(PubSubMessageBuffer::new()));
        let session = Arc::new(PubSubSessionEntry {
            connection_id,
            cancel_token: cancel_token.clone(),
            messages: Arc::clone(&messages),
        });
        self.pubsub_sessions
            .write()
            .await
            .insert(session_id.clone(), Arc::clone(&session));

        let task_token = cancel_token;
        let task_messages = messages;
        let task_sessions = Arc::clone(&self.pubsub_sessions);
        let task_session_ptr = Arc::downgrade(&session);

        tokio::spawn(async move {
            use futures_util::StreamExt;
            let mut stream = pubsub.on_message();
            loop {
                tokio::select! {
                    biased;
                    _ = task_token.cancelled() => break,
                    maybe_msg = stream.next() => {
                        let Some(msg) = maybe_msg else { break };
                        let channel = msg.get_channel_name().to_string();
                        let pattern = msg.get_pattern::<String>().ok();
                        let payload = msg.get_payload::<String>().unwrap_or_else(|_| {
                            msg.get_payload::<Vec<u8>>()
                                .map(|b| String::from_utf8_lossy(&b).to_string())
                                .unwrap_or_default()
                        });
                        let ts = std::time::SystemTime::now()
                            .duration_since(std::time::UNIX_EPOCH)
                            .map(|d| d.as_millis() as u64)
                            .unwrap_or(0);
                        if let Ok(mut guard) = task_messages.lock() {
                            guard.push(NativeRedisPubSubMessage {
                                channel,
                                pattern,
                                payload,
                                timestamp_ms: ts,
                            });
                        }
                    }
                }
            }
            if let Some(live_session) = task_session_ptr.upgrade() {
                let mut guard = task_sessions.write().await;
                if guard
                    .get(&session_id)
                    .is_some_and(|existing| Arc::ptr_eq(existing, &live_session))
                {
                    guard.remove(&session_id);
                }
            }
        });

        Ok(())
    }

    /// Drains all buffered Pub/Sub messages received since the last poll.
    pub async fn redis_pubsub_poll(&self, session_id: String) -> Vec<NativeRedisPubSubMessage> {
        let session = {
            let guard = self.pubsub_sessions.read().await;
            guard.get(&session_id).cloned()
        };
        let Some(session) = session else {
            return Vec::new();
        };
        let drained = if let Ok(mut guard) = session.messages.lock() {
            guard.drain_all()
        } else {
            Vec::new()
        };
        drained
    }

    /// Stops and cleans up a Redis Pub/Sub listener session.
    pub async fn redis_pubsub_unsubscribe(&self, session_id: String) {
        if let Some(session) = self.pubsub_sessions.write().await.remove(&session_id) {
            session.cancel_token.cancel();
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
            redis_mode: None,
            redis_nodes: None,
            redis_sentinel_master: None,
            redis_sentinel_password: None,
            tls_mode: None,
            tls_insecure: None,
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

    #[test]
    fn escape_mysql_str_escapes_backslashes_quotes_and_nul() {
        assert_eq!(escape_mysql_str("plain"), "plain");
        assert_eq!(escape_mysql_str(r"a\b"), r"a\\b");
        assert_eq!(escape_mysql_str("a'b"), "a''b");
        assert_eq!(escape_mysql_str(r"a\'b"), r"a\\''b");
        assert_eq!(escape_mysql_str(r"trail\"), r"trail\\");
        assert_eq!(escape_mysql_str("n\0x"), r"n\0x");
    }

    #[test]
    fn escape_pg_str_escapes_quotes_and_strips_nul() {
        assert_eq!(escape_pg_str("a'b"), "a''b");
        assert_eq!(escape_pg_str(r"a\b"), r"a\b");
        assert_eq!(escape_pg_str("n\0x"), "nx");
    }

    #[test]
    fn cleanup_guard_runs_on_drop_only_when_armed() {
        let called = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        {
            let c = Arc::clone(&called);
            let _g = CleanupGuard::new(42, move |_| {
                c.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            });
        }
        assert_eq!(called.load(std::sync::atomic::Ordering::SeqCst), 1);

        {
            let c = Arc::clone(&called);
            let g = CleanupGuard::new(42, move |_| {
                c.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            });
            assert_eq!(g.disarm(), Some(42));
        }
        assert_eq!(called.load(std::sync::atomic::Ordering::SeqCst), 1);
    }

    #[tokio::test]
    async fn active_queries_cancel_and_cleanup_work() {
        let engine = DbxNativeEngine::new();
        let token_a = CancellationToken::new();
        let token_b = CancellationToken::new();
        {
            let mut map = engine.active_queries.lock().unwrap();
            map.insert("q-1".to_string(), ("conn-a".to_string(), token_a.clone()));
            map.insert("q-2".to_string(), ("conn-b".to_string(), token_b.clone()));
        }

        assert!(!engine.cancel_query("missing".to_string()).await);
        assert!(engine.cancel_query("q-1".to_string()).await);
        assert!(token_a.is_cancelled());
        assert!(!token_b.is_cancelled());

        engine.cancel_queries_for_connection("conn-b");
        assert!(token_b.is_cancelled());

        let token_c = CancellationToken::new();
        {
            let mut map = engine.active_queries.lock().unwrap();
            map.insert("q-3".to_string(), ("conn-c".to_string(), token_c.clone()));
        }
        {
            let _guard = ActiveQueryGuard {
                map: &engine.active_queries,
                query_id: "q-3".to_string(),
                token: token_c.clone(),
                completed: false,
            };
        }
        assert!(token_c.is_cancelled());
        assert!(!engine.active_queries.lock().unwrap().contains_key("q-3"));

        let token_d = CancellationToken::new();
        {
            let mut map = engine.active_queries.lock().unwrap();
            map.insert("q-4".to_string(), ("conn-d".to_string(), token_d.clone()));
        }
        {
            let mut guard = ActiveQueryGuard {
                map: &engine.active_queries,
                query_id: "q-4".to_string(),
                token: token_d.clone(),
                completed: false,
            };
            guard.completed = true;
        }
        assert!(!token_d.is_cancelled());
        assert!(!engine.active_queries.lock().unwrap().contains_key("q-4"));
    }

    fn test_config(engine: NativeEngineKind, database: Option<&str>) -> NativeConnectionConfig {
        NativeConnectionConfig {
            id: "test".to_string(),
            name: "test".to_string(),
            engine,
            host: "::1".to_string(),
            port: 3306,
            username: "root".to_string(),
            password: "pw".to_string(),
            database: database.map(|s| s.to_string()),
            use_tls: false,
            ssh_tunnel: None,
            redis_mode: None,
            redis_nodes: None,
            redis_sentinel_master: None,
            redis_sentinel_password: None,
            tls_mode: None,
            tls_insecure: None,
        }
    }

    #[test]
    fn build_connection_url_handles_ipv6_and_redis_db_prefix() {
        let mysql_cfg = test_config(NativeEngineKind::MySql, Some("app"));
        assert_eq!(
            build_connection_url(&mysql_cfg, "::1", 3306, None),
            "mysql://root:pw@[::1]:3306/app"
        );
        assert_eq!(
            build_connection_url(&mysql_cfg, "[::1]", 3306, None),
            "mysql://root:pw@[::1]:3306/app"
        );

        let pg_cfg = test_config(NativeEngineKind::PostgreSql, None);
        assert_eq!(
            build_connection_url(&pg_cfg, "fe80::1", 5432, None),
            "postgres://root:pw@[fe80::1]:5432/postgres?sslmode=prefer"
        );

        let redis_cfg = test_config(NativeEngineKind::Redis, Some("db3"));
        assert_eq!(
            build_connection_url(&redis_cfg, "::1", 6379, None),
            "redis://root:pw@[::1]:6379/3"
        );
        assert_eq!(
            build_connection_url(&redis_cfg, "::1", 6379, Some("DB12")),
            "redis://root:pw@[::1]:6379/12"
        );
        assert_eq!(
            build_connection_url(&redis_cfg, "::1", 6379, Some("2")),
            "redis://root:pw@[::1]:6379/2"
        );
        assert_eq!(
            build_connection_url(&redis_cfg, "::1", 6379, Some("")),
            "redis://root:pw@[::1]:6379/3"
        );
        assert_eq!(
            build_connection_url(&redis_cfg, "::1", 6379, Some("abc")),
            "redis://root:pw@[::1]:6379/0"
        );
    }

    #[test]
    fn check_sql_risk_skips_mysql_hash_comments() {
        assert!(check_sql_risk(
            NativeEngineKind::MySql,
            "# leading comment\nDROP TABLE users".to_string()
        )
        .is_some());
        assert!(check_sql_risk(
            NativeEngineKind::MySql,
            "# leading comment\nDELETE FROM users".to_string()
        )
        .is_some());
        assert!(check_sql_risk(
            NativeEngineKind::MySql,
            "-- leading comment\nSELECT 1".to_string()
        )
        .is_none());
    }

    #[test]
    fn is_write_sql_classifies_read_write_ddl_and_comments() {
        assert!(!is_write_sql(NativeEngineKind::MySql, "SELECT 1".to_string()));
        assert!(!is_write_sql(NativeEngineKind::MySql, "SHOW TABLES".to_string()));
        assert!(!is_write_sql(NativeEngineKind::MySql, "EXPLAIN SELECT 1".to_string()));
        assert!(!is_write_sql(
            NativeEngineKind::PostgreSql,
            "WITH cte AS (SELECT 1) SELECT * FROM cte".to_string()
        ));
        assert!(is_write_sql(
            NativeEngineKind::PostgreSql,
            "WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d".to_string()
        ));
        assert!(is_write_sql(
            NativeEngineKind::PostgreSql,
            "EXPLAIN ANALYZE DELETE FROM t".to_string()
        ));
        assert!(is_write_sql(
            NativeEngineKind::MySql,
            "# comment\nDELETE FROM t".to_string()
        ));
        assert!(is_write_sql(
            NativeEngineKind::MySql,
            "/*!50000 DROP TABLE users */".to_string()
        ));
        assert!(is_write_sql(
            NativeEngineKind::PostgreSql,
            "DO $$ BEGIN PERFORM 1; END $$;".to_string()
        ));
        assert!(is_write_sql(
            NativeEngineKind::MySql,
            "INSERT INTO t VALUES (1)".to_string()
        ));
        assert!(is_write_sql(
            NativeEngineKind::MySql,
            "TRUNCATE TABLE t".to_string()
        ));
        assert!(is_write_sql(
            NativeEngineKind::MySql,
            "SET @x = 1".to_string()
        ));
        assert!(!is_write_sql(
            NativeEngineKind::MySql,
            "-- comment only".to_string()
        ));
        assert!(!is_write_sql(
            NativeEngineKind::Redis,
            "DELETE FROM t".to_string()
        ));
    }

    #[test]
    fn decode_redis_blob_detects_binary_bytes() {
        use base64::Engine;
        let text_blob = redis_driver::RedisBlob {
            raw_base64: base64::engine::general_purpose::STANDARD.encode("hello"),
            encoding: redis_driver::RedisBlobEncoding::Utf8,
        };
        assert_eq!(decode_redis_blob_with_flag(&text_blob), ("hello".to_string(), false));

        let raw_bin = base64::engine::general_purpose::STANDARD.encode([0xffu8, 0xfe, 0x00, 0x01]);
        let bin_blob = redis_driver::RedisBlob {
            raw_base64: raw_bin.clone(),
            encoding: redis_driver::RedisBlobEncoding::Binary,
        };
        assert_eq!(decode_redis_blob_with_flag(&bin_blob), (raw_bin, true));
    }

    #[test]
    fn resolve_redis_key_bytes_prefers_raw_base64_and_falls_back_to_utf8() {
        let raw_bytes = vec![0xffu8, 0x00, b'k', b'e', b'y', 0xfe];
        let b64 = redis_driver::redis_key_bytes_to_raw(&raw_bytes);
        assert_eq!(
            resolve_redis_key_bytes("fallback", Some(&b64)).unwrap(),
            raw_bytes
        );
        assert_eq!(
            resolve_redis_key_bytes("plain:key", None).unwrap(),
            b"plain:key".to_vec()
        );
        assert_eq!(
            resolve_redis_key_bytes("plain:key", Some("   ")).unwrap(),
            b"plain:key".to_vec()
        );
        assert!(resolve_redis_key_bytes("bad", Some("not valid base64!!!")).is_err());
    }

    #[test]
    fn group_foreign_keys_combines_composite_columns_and_preserves_schema() {
        let grouped = group_foreign_keys(vec![
            dbx_types::types::ForeignKeyInfo {
                name: "fk_order_tenant".to_string(),
                column: "tenant_id".to_string(),
                ref_schema: Some("shared".to_string()),
                ref_table: "tenants".to_string(),
                ref_column: "tenant_id".to_string(),
                on_update: Some("CASCADE".to_string()),
                on_delete: None,
            },
            dbx_types::types::ForeignKeyInfo {
                name: "fk_order_tenant".to_string(),
                column: "user,id".to_string(),
                ref_schema: Some("shared".to_string()),
                ref_table: "tenants".to_string(),
                ref_column: "owner,id".to_string(),
                on_update: Some("CASCADE".to_string()),
                on_delete: Some("RESTRICT".to_string()),
            },
        ]);
        assert_eq!(grouped.len(), 1);
        let fk = &grouped[0];
        assert_eq!(fk.name, "fk_order_tenant");
        assert_eq!(fk.referenced_schema.as_deref(), Some("shared"));
        assert_eq!(fk.referenced_table, "tenants");
        assert_eq!(fk.columns, vec!["tenant_id", "user,id"]);
        assert_eq!(fk.referenced_columns, vec!["tenant_id", "owner,id"]);
        assert_eq!(fk.on_delete, "NO ACTION");
        assert_eq!(fk.on_update, "CASCADE");
    }

    #[tokio::test]
    async fn pinned_tx_session_rejects_unconnected_and_missing_sessions() {
        let engine = DbxNativeEngine::new();
        let begin_err = engine
            .begin_transaction_session(
                "missing-conn".to_string(),
                "tab-1".to_string(),
                Some("app".to_string()),
                None,
            )
            .await
            .expect_err("begin on missing connection should fail");
        assert!(matches!(begin_err, DbxError::NotConnected { .. }));

        let exec_err = engine
            .execute_sql_in_session("tab-1".to_string(), None, "SELECT 1".to_string(), None)
            .await
            .expect_err("execute on missing session should fail");
        assert!(matches!(exec_err, DbxError::Query { .. }));

        let commit_err = engine
            .commit_transaction_session("tab-1".to_string(), false, None)
            .await
            .expect_err("commit on missing session should fail");
        assert!(matches!(commit_err, DbxError::Query { .. }));

        let rb_err = engine
            .rollback_transaction_session("tab-1".to_string(), false, None)
            .await
            .expect_err("rollback on missing session should fail");
        assert!(matches!(rb_err, DbxError::Query { .. }));

        // Closing a non-existent session should be a safe no-op.
        engine.close_transaction_session("tab-1".to_string()).await;
    }

    #[test]
    fn to_redis_driver_config_maps_cluster_and_sentinel_fields() {
        let mut cluster_cfg = sample_config(NativeEngineKind::Redis, true, Some("0"));
        cluster_cfg.redis_mode = Some(NativeRedisMode::Cluster);
        cluster_cfg.redis_nodes = Some("10.0.0.1:7000,10.0.0.2:7001".to_string());
        let mapped_cluster = to_redis_driver_config(&cluster_cfg, "10.0.0.1", 7000);
        assert_eq!(mapped_cluster.redis_connection_mode.as_deref(), Some("cluster"));
        assert_eq!(mapped_cluster.redis_cluster_nodes, "10.0.0.1:7000,10.0.0.2:7001");
        assert!(mapped_cluster.ssl);

        let mut sentinel_cfg = sample_config(NativeEngineKind::Redis, false, Some("2"));
        sentinel_cfg.redis_mode = Some(NativeRedisMode::Sentinel);
        sentinel_cfg.redis_nodes = Some("10.0.0.1:26379,10.0.0.2:26379".to_string());
        sentinel_cfg.redis_sentinel_master = Some("mymaster".to_string());
        sentinel_cfg.redis_sentinel_password = Some("s-secret".to_string());
        let mapped_sentinel = to_redis_driver_config(&sentinel_cfg, "10.0.0.1", 26379);
        assert_eq!(mapped_sentinel.redis_connection_mode.as_deref(), Some("sentinel"));
        assert_eq!(mapped_sentinel.redis_sentinel_master, "mymaster");
        assert_eq!(mapped_sentinel.redis_sentinel_nodes, "10.0.0.1:26379,10.0.0.2:26379");
        assert_eq!(mapped_sentinel.redis_sentinel_password, "s-secret");
    }

    #[tokio::test]
    async fn redis_pubsub_missing_session_is_safe_and_empty() {
        let engine = DbxNativeEngine::new();
        assert!(engine.redis_pubsub_poll("missing".to_string()).await.is_empty());
        engine.redis_pubsub_unsubscribe("missing".to_string()).await;
    }

    #[test]
    fn redis_ops_command_allowlist_permits_monitoring_and_blocks_dangerous_commands() {
        assert!(is_allowed_redis_ops_command("CLIENT LIST"));
        assert!(is_allowed_redis_ops_command("client kill id 12"));
        assert!(is_allowed_redis_ops_command("SLOWLOG GET 30"));
        assert!(is_allowed_redis_ops_command("MEMORY USAGE mykey"));
        assert!(is_allowed_redis_ops_command("CONFIG GET maxmemory"));
        assert!(is_allowed_redis_ops_command("PUBSUB CHANNELS *"));
        assert!(is_allowed_redis_ops_command("EVAL \"return 1\" 0"));

        assert!(!is_allowed_redis_ops_command("SHUTDOWN NOSAVE"));
        assert!(!is_allowed_redis_ops_command("DEBUG SEGFAULT"));
        assert!(!is_allowed_redis_ops_command("CONFIG SET dir /tmp"));
        assert!(!is_allowed_redis_ops_command("FLUSHALL"));
        assert!(!is_allowed_redis_ops_command("SLOWLOG RESET"));
        assert!(!is_allowed_redis_ops_command("EVAL \"return redis.call('FLUSHALL')\" 0"));
    }

    #[test]
    fn check_sql_risk_flags_alter_drop_and_revoke() {
        assert!(check_sql_risk(
            NativeEngineKind::MySql,
            "ALTER TABLE users DROP COLUMN email".to_string()
        )
        .is_some());
        assert!(check_sql_risk(
            NativeEngineKind::PostgreSql,
            "REVOKE ALL ON TABLE users FROM app_user".to_string()
        )
        .is_some());
        assert!(check_sql_risk(
            NativeEngineKind::MySql,
            "ALTER TABLE users ADD COLUMN bio VARCHAR(255)".to_string()
        )
        .is_none());
    }

    #[test]
    fn pubsub_message_buffer_enforces_byte_and_count_caps() {
        let mut buf = PubSubMessageBuffer::new();
        let big_payload = "x".repeat(6 * 1024 * 1024);
        for i in 0..4 {
            buf.push(NativeRedisPubSubMessage {
                channel: format!("ch{i}"),
                pattern: None,
                payload: big_payload.clone(),
                timestamp_ms: i as u64,
            });
        }
        assert!(buf.total_bytes <= MAX_PUBSUB_BUFFER_BYTES);
        let drained = buf.drain_all();
        assert_eq!(drained.len(), 2);
        assert_eq!(drained[0].channel, "ch2");
        assert_eq!(drained[1].channel, "ch3");
        assert_eq!(buf.total_bytes, 0);
    }

    #[test]
    fn tls_mode_and_insecure_flags_flow_into_urls_and_redis_config() {
        let mut pg_cfg = sample_config(NativeEngineKind::PostgreSql, true, Some("app"));
        pg_cfg.tls_mode = Some("verify-full".to_string());
        assert!(build_connection_url(&pg_cfg, "db.example.com", 5432, None).ends_with("?sslmode=verify-full"));

        pg_cfg.tls_mode = Some("verify-ca".to_string());
        assert!(build_connection_url(&pg_cfg, "db.example.com", 5432, None).ends_with("?sslmode=verify-ca"));

        let mut mysql_cfg = sample_config(NativeEngineKind::MySql, true, Some("app"));
        mysql_cfg.tls_mode = Some("verify-full".to_string());
        assert!(build_connection_url(&mysql_cfg, "db.example.com", 3306, None)
            .ends_with("?ssl-mode=verify_identity&verify_ca=true&verify_identity=true"));

        let mut redis_cfg = sample_config(NativeEngineKind::Redis, true, Some("2"));
        redis_cfg.tls_insecure = Some(true);
        assert!(build_connection_url(&redis_cfg, "redis.example.com", 6379, None).ends_with("/2#insecure"));
        let driver_cfg = to_redis_driver_config(&redis_cfg, "redis.example.com", 6379);
        assert!(driver_cfg.redis_tls_insecure());
    }

    #[test]
    fn ssh_tunnel_tls_preserves_remote_hostname_with_hostaddr() {
        let ssh = NativeSshTunnelConfig {
            host: "bastion.example.com".to_string(),
            port: 22,
            username: "ops".to_string(),
            password: None,
            private_key_path: None,
            passphrase: None,
        };
        let mut pg_cfg = sample_config(NativeEngineKind::PostgreSql, true, Some("prod"));
        pg_cfg.ssh_tunnel = Some(ssh.clone());
        pg_cfg.host = "prod-pg.internal.example.com".to_string();
        pg_cfg.tls_mode = Some("verify-full".to_string());
        let pg_url = build_connection_url(&pg_cfg, "127.0.0.1", 54321, None);
        assert_eq!(
            pg_url,
            "postgres://admin:p%40ss@prod-pg.internal.example.com:54321/prod?sslmode=verify-full&hostaddr=127.0.0.1"
        );

        let mut mysql_cfg = sample_config(NativeEngineKind::MySql, true, Some("app"));
        mysql_cfg.ssh_tunnel = Some(ssh);
        mysql_cfg.host = "prod-mysql.internal.example.com".to_string();
        mysql_cfg.tls_mode = Some("verify-full".to_string());
        let mysql_url = build_connection_url(&mysql_cfg, "127.0.0.1", 33061, None);
        assert_eq!(
            mysql_url,
            "mysql://admin:p%40ss@prod-mysql.internal.example.com:33061/app?ssl-mode=verify_identity&verify_ca=true&verify_identity=true&hostaddr=127.0.0.1"
        );
    }
}
