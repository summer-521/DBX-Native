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
    pub target_host: String,
    pub target_port: u16,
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

async fn connect_ssh_session(
    cfg: &SshForwardConfig,
) -> Result<Handle<VerifyingSshHandler>, SshTunnelError> {
    let config = Arc::new(Config {
        inactivity_timeout: Some(Duration::from_secs(300)),
        keepalive_interval: Some(Duration::from_secs(30)),
        ..Default::default()
    });

    let rejection = Arc::new(Mutex::new(None));
    let handler = VerifyingSshHandler {
        host: cfg.ssh_host.clone(),
        port: cfg.ssh_port,
        verifier: Arc::new(HostKeyVerifier::new(default_known_hosts_path())),
        rejection: Arc::clone(&rejection),
    };

    let connect_result = tokio::time::timeout(
        Duration::from_secs(12),
        client::connect(config, (cfg.ssh_host.as_str(), cfg.ssh_port), handler),
    )
    .await;

    let mut session = match connect_result {
        Ok(Ok(session)) => session,
        Ok(Err(e)) => {
            if let Ok(mut guard) = rejection.lock() {
                if let Some(err) = guard.take() {
                    return Err(err);
                }
            }
            return Err(SshTunnelError::Connection(format!("SSH 握手失败：{e}")));
        }
        Err(_) => {
            return Err(SshTunnelError::Connection(format!(
                "SSH 连接超时（{}:{}）",
                cfg.ssh_host, cfg.ssh_port
            )));
        }
    };

    let mut authenticated = false;
    let mut key_file_error: Option<SshTunnelError> = None;

    if let Some(key_path) = cfg.private_key_path.as_deref().filter(|s| !s.trim().is_empty()) {
        let expanded = expand_tilde(key_path.trim());
        match tokio::fs::read_to_string(&expanded).await {
            Ok(key_pem) => {
                let passphrase_owned = cfg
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
                            .authenticate_publickey(&cfg.ssh_username, key_with_alg)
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
        if try_authenticate_ssh_agent(&mut session, &cfg.ssh_username).await {
            authenticated = true;
            key_file_error = None;
        }
    }

    if !authenticated {
        if let Some(password) = cfg.ssh_password.as_deref().filter(|s| !s.is_empty()) {
            let auth_res = session
                .authenticate_password(&cfg.ssh_username, password)
                .await
                .map_err(|e| SshTunnelError::Connection(format!("SSH 密码认证失败：{e}")))?;
            authenticated = auth_res.success();
            if authenticated {
                key_file_error = None;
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
        return Err(SshTunnelError::Connection(
            "SSH 认证失败：请检查用户名、密码、私钥或 SSH Agent 配置。".to_string(),
        ));
    }

    Ok(session)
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

                        let open_channel = |sess: Arc<client::Handle<VerifyingSshHandler>>,
                                            host: String,
                                            port: u16,
                                            peer: std::net::SocketAddr| async move {
                            match tokio::time::timeout(
                                Duration::from_secs(10),
                                sess.channel_open_direct_tcpip(
                                    host,
                                    port as u32,
                                    peer.ip().to_string(),
                                    peer.port() as u32,
                                ),
                            )
                            .await
                            {
                                Ok(Ok(ch)) => ChannelOpenOutcome::Opened(ch),
                                Ok(Err(russh::Error::ChannelOpenFailure(_))) | Err(_) => {
                                    ChannelOpenOutcome::RefusedByTarget
                                }
                                Ok(Err(_)) => ChannelOpenOutcome::TransportError,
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
            last_session.disconnect(russh::Disconnect::ByApplication, "tunnel closed", ""),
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
