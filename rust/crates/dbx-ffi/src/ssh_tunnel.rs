use dbx_driver_support::ssh_host_key::{HostKeyState, HostKeyVerifier};
use russh::client::{self, Config, Handle};
use russh::keys::ssh_key::{HashAlg, PublicKey};
use russh::keys::{decode_secret_key, key::PrivateKeyWithHashAlg};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::net::TcpListener;
use tokio::sync::watch;
use tokio::task::JoinSet;

#[derive(Debug, Clone)]
pub struct SshForwardConfig {
    pub ssh_host: String,
    pub ssh_port: u16,
    pub ssh_username: String,
    pub ssh_password: Option<String>,
    pub private_key_path: Option<String>,
    pub passphrase: Option<String>,
    pub proxy_jump: Option<String>,
    pub target_host: String,
    pub target_port: u16,
}

#[derive(Debug, Clone)]
pub struct KnownHostEntry {
    pub line_number: u32,
    pub host_pattern: String,
    pub key_type: String,
    pub fingerprint: String,
}

#[derive(Debug, Clone)]
pub enum SshTunnelError {
    HostKeyUntrusted {
        host: String,
        port: u16,
        algorithm: String,
        fingerprint: String,
        public_key_openssh: String,
        previous_fingerprint: Option<String>,
    },
    Connection(String),
}

pub struct ActiveSshTunnel {
    pub local_port: u16,
    shutdown_tx: watch::Sender<bool>,
}

impl Drop for ActiveSshTunnel {
    fn drop(&mut self) {
        let _ = self.shutdown_tx.send(true);
    }
}

pub fn default_known_hosts_path() -> PathBuf {
    #[cfg(target_os = "macos")]
    {
        if let Ok(home) = std::env::var("HOME") {
            return PathBuf::from(home)
                .join("Library")
                .join("Application Support")
                .join("DBX Native")
                .join("known_hosts");
        }
        return PathBuf::from(".dbx-native").join("known_hosts");
    }

    #[cfg(not(target_os = "macos"))]
    {
        if let Ok(xdg) = std::env::var("XDG_DATA_HOME") {
            if !xdg.trim().is_empty() {
                return PathBuf::from(xdg).join("dbx-native").join("known_hosts");
            }
        }
        if let Ok(home) = std::env::var("HOME") {
            return PathBuf::from(home)
                .join(".local")
                .join("share")
                .join("dbx-native")
                .join("known_hosts");
        }
        PathBuf::from(".dbx-native").join("known_hosts")
    }
}

pub fn trust_host_key(
    host: &str,
    port: u16,
    public_key_openssh: &str,
    replace_existing: bool,
) -> Result<(), String> {
    let path = default_known_hosts_path();
    trust_host_key_at(&path, host, port, public_key_openssh, replace_existing)
}

fn strip_key_comment(key: &PublicKey) -> PublicKey {
    PublicKey::from(key.key_data().clone())
}

pub(crate) fn trust_host_key_at(
    known_hosts_path: &Path,
    host: &str,
    port: u16,
    public_key_openssh: &str,
    replace_existing: bool,
) -> Result<(), String> {
    if let Some(parent) = known_hosts_path.parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent)
                .map_err(|e| format!("无法创建 SSH known_hosts 目录 {}：{e}", parent.display()))?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700));
            }
        }
    }

    let raw_key = PublicKey::from_openssh(public_key_openssh.trim())
        .map_err(|e| format!("无效的 SSH 服务器公钥：{e}"))?;
    let key = strip_key_comment(&raw_key);
    let verifier = HostKeyVerifier::new(known_hosts_path.to_path_buf());
    let res = if replace_existing {
        verifier.replace(host, port, &key)
    } else {
        verifier.learn(host, port, &key)
    };
    res.map_err(|e| format!("保存 SSH 主机指纹失败：{e}"))?;

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(known_hosts_path, std::fs::Permissions::from_mode(0o600));
    }

    Ok(())
}

pub fn list_known_hosts() -> Result<Vec<KnownHostEntry>, String> {
    let path = default_known_hosts_path();
    let contents = match std::fs::read_to_string(&path) {
        Ok(c) => c,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(format!("读取 SSH known_hosts 失败：{e}")),
    };
    let mut entries = Vec::new();
    for (idx, raw_line) in contents.lines().enumerate() {
        let trimmed = raw_line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let mut parts = trimmed.split_whitespace();
        let Some(host_pattern) = parts.next() else { continue };
        let Some(key_type) = parts.next() else { continue };
        let Some(key_b64) = parts.next() else { continue };
        let openssh_str = format!("{key_type} {key_b64}");
        let fingerprint = PublicKey::from_openssh(&openssh_str)
            .map(|k| k.fingerprint(HashAlg::Sha256).to_string())
            .unwrap_or_else(|_| key_b64.chars().take(24).collect());
        entries.push(KnownHostEntry {
            line_number: (idx + 1) as u32,
            host_pattern: host_pattern.to_string(),
            key_type: key_type.to_string(),
            fingerprint,
        });
    }
    Ok(entries)
}

pub fn remove_known_host(line_number: u32) -> Result<(), String> {
    if line_number == 0 {
        return Err("无效的行号".to_string());
    }
    let path = default_known_hosts_path();
    let contents = match std::fs::read_to_string(&path) {
        Ok(c) => c,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(format!("读取 SSH known_hosts 失败：{e}")),
    };
    let target_idx = (line_number - 1) as usize;
    let remaining: Vec<&str> = contents
        .lines()
        .enumerate()
        .filter(|(idx, _)| *idx != target_idx)
        .map(|(_, line)| line)
        .collect();
    let mut out = remaining.join("\n");
    if !out.is_empty() {
        out.push('\n');
    }
    std::fs::write(&path, out).map_err(|e| format!("更新 SSH known_hosts 失败：{e}"))
}

struct VerifyingSshHandler {
    host: String,
    port: u16,
    verifier: Arc<HostKeyVerifier>,
    rejection: Arc<Mutex<Option<SshTunnelError>>>,
}

impl VerifyingSshHandler {
    fn record_rejection(&self, err: SshTunnelError) {
        if let Ok(mut guard) = self.rejection.lock() {
            *guard = Some(err);
        }
    }
}

impl client::Handler for VerifyingSshHandler {
    type Error = russh::Error;

    async fn check_server_key(
        &mut self,
        server_public_key: &PublicKey,
    ) -> Result<bool, Self::Error> {
        let host = self.host.clone();
        let port = self.port;
        let verifier = Arc::clone(&self.verifier);
        let key = strip_key_comment(server_public_key);
        let key_for_check = key.clone();

        let check_result =
            tokio::task::spawn_blocking(move || verifier.check(&host, port, &key_for_check)).await;
        let state = match check_result {
            Ok(Ok(state)) => state,
            Ok(Err(io_err)) => {
                self.record_rejection(SshTunnelError::Connection(io_err.to_string()));
                return Ok(false);
            }
            Err(join_err) => {
                self.record_rejection(SshTunnelError::Connection(format!(
                    "SSH 主机指纹校验任务异常中止：{join_err}"
                )));
                return Ok(false);
            }
        };

        match state {
            HostKeyState::Trusted => Ok(true),
            HostKeyState::Unknown | HostKeyState::Changed { .. } => {
                let previous_fingerprint = match state {
                    HostKeyState::Changed {
                        previous_fingerprint,
                    } => Some(previous_fingerprint),
                    _ => None,
                };
                let public_key_openssh = match key.to_openssh() {
                    Ok(s) => s,
                    Err(e) => {
                        self.record_rejection(SshTunnelError::Connection(format!(
                            "无法序列化 SSH 服务器公钥：{e}"
                        )));
                        return Ok(false);
                    }
                };
                let algorithm = key.algorithm().to_string();
                let fingerprint = key.fingerprint(HashAlg::Sha256).to_string();
                self.record_rejection(SshTunnelError::HostKeyUntrusted {
                    host: self.host.clone(),
                    port: self.port,
                    algorithm,
                    fingerprint,
                    public_key_openssh,
                    previous_fingerprint,
                });
                Ok(false)
            }
        }
    }
}

fn expand_tilde(path: &str) -> PathBuf {
    if let Some(stripped) = path.strip_prefix("~/") {
        if let Ok(home) = std::env::var("HOME") {
            return PathBuf::from(home).join(stripped);
        }
    }
    PathBuf::from(path)
}

async fn wait_for_shutdown(rx: &mut watch::Receiver<bool>) {
    loop {
        if *rx.borrow() {
            return;
        }
        if rx.changed().await.is_err() {
            return;
        }
    }
}

struct SshSessionChain {
    leaf: Handle<VerifyingSshHandler>,
    _parents: Vec<Handle<VerifyingSshHandler>>,
}

#[derive(Debug, Clone)]
struct SshHop {
    host: String,
    port: u16,
    username: String,
    password: Option<String>,
    private_key_path: Option<String>,
    passphrase: Option<String>,
}

fn parse_jump_spec(spec: &str, default_user: &str) -> Option<(String, u16, String)> {
    let trimmed = spec.trim();
    if trimmed.is_empty() {
        return None;
    }
    let (user_part, host_port) = match trimmed.rsplit_once('@') {
        Some((u, hp)) if !u.trim().is_empty() => (u.trim().to_string(), hp.trim()),
        _ => (default_user.to_string(), trimmed),
    };
    if host_port.starts_with('[') {
        if let Some(end) = host_port.find(']') {
            let host = host_port[1..end].to_string();
            let rest = &host_port[end + 1..];
            let port = rest
                .strip_prefix(':')
                .and_then(|p| p.parse::<u16>().ok())
                .unwrap_or(22);
            return Some((host, port, user_part));
        }
    }
    if let Some((h, p)) = host_port.rsplit_once(':') {
        if let Ok(port) = p.parse::<u16>() {
            return Some((h.trim().to_string(), port, user_part));
        }
    }
    Some((host_port.to_string(), 22, user_part))
}

fn resolve_ssh_hops(cfg: &SshForwardConfig) -> Vec<SshHop> {
    // 1. If user explicitly provided proxy_jump (e.g. "user@bastion:2222,jump2"), build explicit hop chain
    if let Some(raw_jump) = cfg.proxy_jump.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        let mut hops = Vec::new();
        for piece in raw_jump.split(',') {
            if let Some((host, port, user)) = parse_jump_spec(piece, &cfg.ssh_username) {
                hops.push(SshHop {
                    host,
                    port,
                    username: user,
                    password: cfg.ssh_password.clone(),
                    private_key_path: cfg.private_key_path.clone(),
                    passphrase: cfg.passphrase.clone(),
                });
            }
        }
        hops.push(SshHop {
            host: cfg.ssh_host.clone(),
            port: cfg.ssh_port,
            username: cfg.ssh_username.clone(),
            password: cfg.ssh_password.clone(),
            private_key_path: cfg.private_key_path.clone(),
            passphrase: cfg.passphrase.clone(),
        });
        return hops;
    }

    // 2. Otherwise consult ~/.ssh/config via dbx-driver-support::ssh_config::resolve_ssh_tunnel_chain
    if let Ok(synthetic) = serde_json::from_value::<dbx_types::models::connection::SshTunnelConfig>(serde_json::json!({
        "id": format!("ffi::{}", cfg.ssh_host),
        "name": cfg.ssh_host,
        "enabled": true,
        "host": cfg.ssh_host,
        "port": cfg.ssh_port,
        "user": cfg.ssh_username,
        "password": cfg.ssh_password.clone().unwrap_or_default(),
        "key_path": cfg.private_key_path.clone().unwrap_or_default(),
        "key_passphrase": cfg.passphrase.clone().unwrap_or_default(),
    })) {
        let resolved = dbx_driver_support::ssh_config::resolve_ssh_tunnel_chain(&synthetic);
        if resolved.len() > 1 {
            return resolved
                .into_iter()
                .map(|item| SshHop {
                    host: item.host,
                    port: item.port,
                    username: if item.user.is_empty() {
                        cfg.ssh_username.clone()
                    } else {
                        item.user
                    },
                    password: if item.password.is_empty() {
                        cfg.ssh_password.clone()
                    } else {
                        Some(item.password)
                    },
                    private_key_path: if item.key_path.is_empty() {
                        cfg.private_key_path.clone()
                    } else {
                        Some(item.key_path)
                    },
                    passphrase: if item.key_passphrase.is_empty() {
                        cfg.passphrase.clone()
                    } else {
                        Some(item.key_passphrase)
                    },
                })
                .collect();
        }
    }

    vec![SshHop {
        host: cfg.ssh_host.clone(),
        port: cfg.ssh_port,
        username: cfg.ssh_username.clone(),
        password: cfg.ssh_password.clone(),
        private_key_path: cfg.private_key_path.clone(),
        passphrase: cfg.passphrase.clone(),
    }]
}

async fn authenticate_ssh_hop(
    session: &mut Handle<VerifyingSshHandler>,
    hop: &SshHop,
) -> Result<(), SshTunnelError> {
    let mut authenticated = false;
    let mut key_file_error: Option<SshTunnelError> = None;

    if let Some(key_path) = hop.private_key_path.as_deref().filter(|s| !s.trim().is_empty()) {
        let expanded = expand_tilde(key_path.trim());
        match tokio::fs::read_to_string(&expanded).await {
            Ok(key_pem) => {
                let passphrase_owned = hop
                    .passphrase
                    .as_deref()
                    .filter(|s| !s.is_empty())
                    .map(ToOwned::to_owned);
                let decode_res = tokio::task::spawn_blocking(move || {
                    decode_secret_key(&key_pem, passphrase_owned.as_deref())
                        .map_err(|e| format!("SSH 私钥解析失败：{e}"))
                })
                .await;

                match decode_res {
                    Ok(Ok(key_pair)) => {
                        let best_hash = session
                            .best_supported_rsa_hash()
                            .await
                            .map_err(|e| SshTunnelError::Connection(format!("SSH 算法协商失败：{e}")))?
                            .flatten();
                        let key_with_alg = PrivateKeyWithHashAlg::new(Arc::new(key_pair), best_hash);
                        let auth_res = session
                            .authenticate_publickey(&hop.username, key_with_alg)
                            .await
                            .map_err(|e| SshTunnelError::Connection(format!("SSH 公钥认证失败：{e}")))?;
                        authenticated = auth_res.success();
                    }
                    Ok(Err(msg)) => {
                        key_file_error = Some(SshTunnelError::Connection(msg));
                    }
                    Err(e) => {
                        key_file_error = Some(SshTunnelError::Connection(format!(
                            "SSH 私钥解析任务异常：{e}"
                        )));
                    }
                }
            }
            Err(e) => {
                key_file_error = Some(SshTunnelError::Connection(format!(
                    "无法读取 SSH 私钥文件 {}：{e}",
                    expanded.display()
                )));
            }
        }
    }

    if !authenticated {
        if try_authenticate_ssh_agent(session, &hop.username).await {
            authenticated = true;
            key_file_error = None;
        }
    }

    if !authenticated {
        if let Some(password) = hop.password.as_deref().filter(|s| !s.is_empty()) {
            let auth_res = session
                .authenticate_password(&hop.username, password)
                .await
                .map_err(|e| SshTunnelError::Connection(format!("SSH 密码认证失败：{e}")))?;
            authenticated = auth_res.success();
            if authenticated {
                key_file_error = None;
            } else {
                // Fallback to keyboard-interactive (common on PAM / enterprise bastion hosts)
                if let Ok(mut kbi) = session
                    .authenticate_keyboard_interactive_start(&hop.username, None)
                    .await
                {
                    for _ in 0..4 {
                        match kbi {
                            client::KeyboardInteractiveAuthResponse::Success => {
                                authenticated = true;
                                key_file_error = None;
                                break;
                            }
                            client::KeyboardInteractiveAuthResponse::Failure { .. } => break,
                            client::KeyboardInteractiveAuthResponse::InfoRequest { prompts, .. } => {
                                let responses = vec![password.to_string(); prompts.len()];
                                match session.authenticate_keyboard_interactive_respond(responses).await {
                                    Ok(next) => kbi = next,
                                    Err(_) => break,
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    if !authenticated {
        let _ = tokio::time::timeout(
            Duration::from_secs(2),
            session.disconnect(russh::Disconnect::ByApplication, "auth failed", ""),
        )
        .await;
        if let Some(err) = key_file_error {
            return Err(err);
        }
        return Err(SshTunnelError::Connection(format!(
            "SSH 认证失败（{}:{}）：请检查用户名、密码、私钥或 SSH Agent 配置。",
            hop.host, hop.port
        )));
    }

    Ok(())
}

async fn connect_ssh_session(
    cfg: &SshForwardConfig,
) -> Result<SshSessionChain, SshTunnelError> {
    let hops = resolve_ssh_hops(cfg);
    let mut parents: Vec<Handle<VerifyingSshHandler>> = Vec::new();
    let mut current: Option<Handle<VerifyingSshHandler>> = None;

    for hop in hops {
        let config = Arc::new(Config {
            inactivity_timeout: Some(Duration::from_secs(300)),
            keepalive_interval: Some(Duration::from_secs(30)),
            ..Default::default()
        });
        let rejection = Arc::new(Mutex::new(None));
        let handler = VerifyingSshHandler {
            host: hop.host.clone(),
            port: hop.port,
            verifier: Arc::new(HostKeyVerifier::new(default_known_hosts_path())),
            rejection: Arc::clone(&rejection),
        };

        let connect_result = if let Some(prev) = current.take() {
            let channel = tokio::time::timeout(
                Duration::from_secs(12),
                prev.channel_open_direct_tcpip(hop.host.clone(), hop.port as u32, "127.0.0.1", 0),
            )
            .await
            .map_err(|_| {
                SshTunnelError::Connection(format!(
                    "SSH ProxyJump 转发至 {}:{} 超时",
                    hop.host, hop.port
                ))
            })?
            .map_err(|e| {
                SshTunnelError::Connection(format!(
                    "SSH ProxyJump 无法打开至 {}:{} 的通道：{e}",
                    hop.host, hop.port
                ))
            })?;
            parents.push(prev);
            tokio::time::timeout(
                Duration::from_secs(12),
                client::connect_stream(config, channel.into_stream(), handler),
            )
            .await
        } else {
            tokio::time::timeout(
                Duration::from_secs(12),
                client::connect(config, (hop.host.as_str(), hop.port), handler),
            )
            .await
        };

        let mut session = match connect_result {
            Ok(Ok(session)) => session,
            Ok(Err(e)) => {
                if let Ok(mut guard) = rejection.lock() {
                    if let Some(err) = guard.take() {
                        return Err(err);
                    }
                }
                return Err(SshTunnelError::Connection(format!(
                    "SSH 握手失败（{}:{}）：{e}",
                    hop.host, hop.port
                )));
            }
            Err(_) => {
                return Err(SshTunnelError::Connection(format!(
                    "SSH 连接超时（{}:{}）",
                    hop.host, hop.port
                )));
            }
        };

        authenticate_ssh_hop(&mut session, &hop).await?;
        current = Some(session);
    }

    let leaf = current.ok_or_else(|| {
        SshTunnelError::Connection("SSH 跳转链为空，无法建立会话".to_string())
    })?;
    Ok(SshSessionChain {
        leaf,
        _parents: parents,
    })
}

#[cfg(unix)]
async fn try_authenticate_ssh_agent(
    session: &mut Handle<VerifyingSshHandler>,
    username: &str,
) -> bool {
    let mut agent = match russh::keys::agent::client::AgentClient::connect_env().await {
        Ok(client) => client,
        Err(_) => return false,
    };
    let identities = match agent.request_identities().await {
        Ok(ids) => ids,
        Err(_) => return false,
    };
    if identities.is_empty() {
        return false;
    }
    let best_hash = session
        .best_supported_rsa_hash()
        .await
        .ok()
        .flatten()
        .flatten();
    // 限制 Agent 尝试的密钥数量，避免触发 OpenSSH 默认 MaxAuthTries=6 导致后续密码认证被服务端直接断开
    const MAX_SSH_AGENT_IDENTITIES: usize = 4;
    for identity in identities.into_iter().take(MAX_SSH_AGENT_IDENTITIES) {
        let key = identity.public_key().into_owned();
        if let Ok(res) = session
            .authenticate_publickey_with(username, key, best_hash, &mut agent)
            .await
        {
            if res.success() {
                return true;
            }
        }
    }
    false
}

#[cfg(not(unix))]
async fn try_authenticate_ssh_agent(
    _session: &mut Handle<VerifyingSshHandler>,
    _username: &str,
) -> bool {
    false
}

pub async fn start_local_tunnel(cfg: SshForwardConfig) -> Result<ActiveSshTunnel, SshTunnelError> {
    let initial_session = Arc::new(connect_ssh_session(&cfg).await?);
    let listener = TcpListener::bind("127.0.0.1:0").await.map_err(|e| {
        SshTunnelError::Connection(format!("无法绑定本地隧道端口：{e}"))
    })?;
    let local_port = listener
        .local_addr()
        .map_err(|e| SshTunnelError::Connection(format!("获取本地端口失败：{e}")))?
        .port();

    let cfg = Arc::new(cfg);
    let session_slot = Arc::new(tokio::sync::RwLock::new(initial_session));
    let reconnect_lock = Arc::new(tokio::sync::Mutex::new(()));
    let (shutdown_tx, mut shutdown_rx) = watch::channel(false);

    tokio::spawn(async move {
        let mut join_set = JoinSet::new();

        loop {
            while join_set.try_join_next().is_some() {}

            tokio::select! {
                _ = wait_for_shutdown(&mut shutdown_rx) => {
                    break;
                }
                accepted = listener.accept() => {
                    let (mut inbound, peer_addr) = match accepted {
                        Ok(pair) => pair,
                        Err(_) => {
                            tokio::select! {
                                _ = wait_for_shutdown(&mut shutdown_rx) => break,
                                _ = tokio::time::sleep(Duration::from_millis(50)) => continue,
                            }
                        }
                    };
                    let slot = Arc::clone(&session_slot);
                    let reconn_lock = Arc::clone(&reconnect_lock);
                    let fwd_cfg = Arc::clone(&cfg);
                    let mut child_shutdown = shutdown_rx.clone();
                    join_set.spawn(async move {
                        enum ChannelOpenOutcome {
                            Opened(russh::Channel<client::Msg>),
                            /// 目标数据库拒绝建连或不可达，但 SSH 会话本身仍健康，不应重连踢断其他流
                            RefusedByTarget,
                            /// SSH 传输层断开或建连超时，需要触发会话重连
                            TransportError,
                        }

                        let open_channel = |sess: Arc<SshSessionChain>,
                                            host: String,
                                            port: u16,
                                            peer: std::net::SocketAddr| async move {
                            match tokio::time::timeout(
                                Duration::from_secs(10),
                                sess.leaf.channel_open_direct_tcpip(
                                    host,
                                    port as u32,
                                    peer.ip().to_string(),
                                    peer.port() as u32,
                                ),
                            )
                            .await
                            {
                                Ok(Ok(ch)) => ChannelOpenOutcome::Opened(ch),
                                Ok(Err(russh::Error::ChannelOpenFailure(_))) => {
                                    ChannelOpenOutcome::RefusedByTarget
                                }
                                Ok(Err(_)) | Err(_) => ChannelOpenOutcome::TransportError,
                            }
                        };

                        let first_sess = Arc::clone(&*slot.read().await);
                        let first_try = tokio::select! {
                            _ = wait_for_shutdown(&mut child_shutdown) => return,
                            outcome = open_channel(
                                Arc::clone(&first_sess),
                                fwd_cfg.target_host.clone(),
                                fwd_cfg.target_port,
                                peer_addr,
                            ) => outcome,
                        };

                        let channel = match first_try {
                            ChannelOpenOutcome::Opened(ch) => ch,
                            ChannelOpenOutcome::RefusedByTarget => return,
                            ChannelOpenOutcome::TransportError => {
                                // SSH 会话可能因网络切换/系统休眠断开：串行重连并重试一次
                                let refreshed_sess = {
                                    let _guard = tokio::select! {
                                        _ = wait_for_shutdown(&mut child_shutdown) => return,
                                        g = reconn_lock.lock() => g,
                                    };
                                    let current = Arc::clone(&*slot.read().await);
                                    if !Arc::ptr_eq(&current, &first_sess) {
                                        Some(current)
                                    } else {
                                        let reconnected = tokio::select! {
                                            _ = wait_for_shutdown(&mut child_shutdown) => return,
                                            res = connect_ssh_session(&fwd_cfg) => res.ok(),
                                        };
                                        if let Some(new_handle) = reconnected {
                                            let new_arc = Arc::new(new_handle);
                                            let _old_arc = {
                                                let mut w = slot.write().await;
                                                std::mem::replace(&mut *w, Arc::clone(&new_arc))
                                            };
                                            // Do not forcibly disconnect old_arc here: other healthy
                                            // DB connections multiplexed on it can finish gracefully
                                            // and drop old_arc once closed.
                                            Some(new_arc)
                                        } else {
                                            None
                                        }
                                    }
                                };
                                let Some(new_sess) = refreshed_sess else {
                                    return;
                                };
                                let retry = tokio::select! {
                                    _ = wait_for_shutdown(&mut child_shutdown) => return,
                                    outcome = open_channel(
                                        new_sess,
                                        fwd_cfg.target_host.clone(),
                                        fwd_cfg.target_port,
                                        peer_addr,
                                    ) => outcome,
                                };
                                match retry {
                                    ChannelOpenOutcome::Opened(ch) => ch,
                                    ChannelOpenOutcome::RefusedByTarget
                                    | ChannelOpenOutcome::TransportError => return,
                                }
                            }
                        };

                        let mut ssh_stream = channel.into_stream();
                        tokio::select! {
                            _ = wait_for_shutdown(&mut child_shutdown) => {}
                            _ = tokio::io::copy_bidirectional(&mut inbound, &mut ssh_stream) => {}
                        }
                    });
                }
            }
        }

        drop(listener);
        join_set.abort_all();
        let _ = tokio::time::timeout(Duration::from_secs(1), async {
            while join_set.join_next().await.is_some() {}
        })
        .await;
        let last_session = Arc::clone(&*session_slot.read().await);
        let _ = tokio::time::timeout(
            Duration::from_secs(2),
            last_session.leaf.disconnect(russh::Disconnect::ByApplication, "tunnel closed", ""),
        )
        .await;
    });

    Ok(ActiveSshTunnel {
        local_port,
        shutdown_tx,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use russh::client::Handler;
    use std::time::{SystemTime, UNIX_EPOCH};

    const TEST_KEY_1: &str = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl test-key-1";
    const TEST_KEY_2: &str = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA/x0wJ5Q8M7G3xR6fL2hT4kP9nB5vC1mZ8yX2wQ4rT6 test-key-2";

    fn unique_temp_dir(prefix: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        std::env::temp_dir().join(format!("{prefix}-{}-{nanos}", std::process::id()))
    }

    #[test]
    fn host_key_trust_learn_changed_and_replace() {
        let dir = unique_temp_dir("dbx-ffi-known-hosts");
        let known_hosts = dir.join("known_hosts");
        let host = "example.invalid";
        let port = 2222;

        let key1 = strip_key_comment(&PublicKey::from_openssh(TEST_KEY_1).expect("valid test key 1"));
        let key2 = strip_key_comment(&PublicKey::from_openssh(TEST_KEY_2).expect("valid test key 2"));
        let verifier = HostKeyVerifier::new(known_hosts.clone());

        // Initially unknown
        assert_eq!(verifier.check(host, port, &key1).unwrap(), HostKeyState::Unknown);

        // Learn key1
        trust_host_key_at(&known_hosts, host, port, TEST_KEY_1, false).unwrap();
        assert_eq!(verifier.check(host, port, &key1).unwrap(), HostKeyState::Trusted);

        // Presenting key2 should report Changed with previous fingerprint
        match verifier.check(host, port, &key2).unwrap() {
            HostKeyState::Changed {
                previous_fingerprint,
            } => {
                assert_eq!(
                    previous_fingerprint,
                    key1.fingerprint(HashAlg::Sha256).to_string()
                );
            }
            other => panic!("expected Changed, got {other:?}"),
        }

        // Replace with key2
        trust_host_key_at(&known_hosts, host, port, TEST_KEY_2, true).unwrap();
        assert_eq!(verifier.check(host, port, &key2).unwrap(), HostKeyState::Trusted);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn verifying_handler_rejects_unknown_and_records_details() {
        let dir = unique_temp_dir("dbx-ffi-handler");
        let known_hosts = dir.join("known_hosts");
        let key1 = PublicKey::from_openssh(TEST_KEY_1).expect("valid test key 1");
        let rejection = Arc::new(Mutex::new(None));

        let mut handler = VerifyingSshHandler {
            host: "bastion.invalid".to_string(),
            port: 2200,
            verifier: Arc::new(HostKeyVerifier::new(known_hosts.clone())),
            rejection: Arc::clone(&rejection),
        };

        let accepted = handler.check_server_key(&key1).await.unwrap();
        assert!(!accepted);

        let recorded = rejection.lock().unwrap().take();
        match recorded {
            Some(SshTunnelError::HostKeyUntrusted {
                host,
                port,
                algorithm,
                fingerprint,
                previous_fingerprint,
                ..
            }) => {
                assert_eq!(host, "bastion.invalid");
                assert_eq!(port, 2200);
                assert_eq!(algorithm, key1.algorithm().to_string());
                assert_eq!(fingerprint, key1.fingerprint(HashAlg::Sha256).to_string());
                assert!(previous_fingerprint.is_none());
            }
            other => panic!("expected HostKeyUntrusted, got {other:?}"),
        }

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn tunnel_drop_releases_listener_and_signals_children() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let local_port = listener.local_addr().unwrap().port();
        let (shutdown_tx, mut shutdown_rx) = watch::channel(false);
        let mut child_rx = shutdown_rx.clone();
        let (child_done_tx, child_done_rx) = tokio::sync::oneshot::channel();
        let (loop_done_tx, loop_done_rx) = tokio::sync::oneshot::channel();

        tokio::spawn(async move {
            let mut join_set = JoinSet::new();
            join_set.spawn(async move {
                wait_for_shutdown(&mut child_rx).await;
                let _ = child_done_tx.send(());
            });
            wait_for_shutdown(&mut shutdown_rx).await;
            drop(listener);
            let _ = tokio::time::timeout(Duration::from_secs(1), async {
                while join_set.join_next().await.is_some() {}
            })
            .await;
            let _ = loop_done_tx.send(());
        });

        let tunnel = ActiveSshTunnel {
            local_port,
            shutdown_tx,
        };
        drop(tunnel);

        tokio::time::timeout(Duration::from_secs(2), child_done_rx)
            .await
            .expect("child task should observe shutdown")
            .unwrap();
        tokio::time::timeout(Duration::from_secs(2), loop_done_rx)
            .await
            .expect("accept loop should exit cleanly")
            .unwrap();

        // Port should be reusable once listener is dropped
        let rebound = TcpListener::bind(("127.0.0.1", local_port)).await;
        assert!(rebound.is_ok(), "local port should be released on drop");
    }
}
