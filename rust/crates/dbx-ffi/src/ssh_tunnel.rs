use russh::client::{self, Config, Handle};
use russh::keys::{decode_secret_key, key::PrivateKeyWithHashAlg};
use std::fs;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;
use tokio::net::TcpListener;
use tokio::sync::watch;
use tokio::task::AbortHandle;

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

pub struct ActiveSshTunnel {
    pub local_port: u16,
    shutdown_tx: watch::Sender<bool>,
    abort_handle: AbortHandle,
}

impl Drop for ActiveSshTunnel {
    fn drop(&mut self) {
        let _ = self.shutdown_tx.send(true);
        self.abort_handle.abort();
    }
}

struct SimpleSshHandler;

impl client::Handler for SimpleSshHandler {
    type Error = russh::Error;

    async fn check_server_key(
        &mut self,
        _server_public_key: &russh::keys::ssh_key::PublicKey,
    ) -> Result<bool, Self::Error> {
        Ok(true)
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

async fn connect_ssh_session(cfg: &SshForwardConfig) -> Result<Handle<SimpleSshHandler>, String> {
    let config = Arc::new(Config {
        inactivity_timeout: Some(Duration::from_secs(300)),
        keepalive_interval: Some(Duration::from_secs(30)),
        ..Default::default()
    });

    let addr = format!("{}:{}", cfg.ssh_host, cfg.ssh_port);
    let mut session = tokio::time::timeout(
        Duration::from_secs(12),
        client::connect(config, addr, SimpleSshHandler),
    )
    .await
    .map_err(|_| format!("SSH 连接超时（{}:{}）", cfg.ssh_host, cfg.ssh_port))?
    .map_err(|e| format!("SSH 握手失败：{e}"))?;

    let mut authenticated = false;

    if let Some(key_path) = cfg.private_key_path.as_deref().filter(|s| !s.trim().is_empty()) {
        let expanded = expand_tilde(key_path.trim());
        let key_pem = fs::read_to_string(&expanded)
            .map_err(|e| format!("无法读取 SSH 私钥文件 {}：{e}", expanded.display()))?;
        let passphrase = cfg.passphrase.as_deref().filter(|s| !s.is_empty());
        let key_pair = decode_secret_key(&key_pem, passphrase)
            .map_err(|e| format!("SSH 私钥解析失败：{e}"))?;
        let best_hash = session
            .best_supported_rsa_hash()
            .await
            .map_err(|e| format!("SSH 算法协商失败：{e}"))?
            .flatten();
        let key_with_alg = PrivateKeyWithHashAlg::new(Arc::new(key_pair), best_hash);
        let auth_res = session
            .authenticate_publickey(&cfg.ssh_username, key_with_alg)
            .await
            .map_err(|e| format!("SSH 公钥认证失败：{e}"))?;
        authenticated = auth_res.success();
    }

    if !authenticated {
        if let Some(password) = cfg.ssh_password.as_deref().filter(|s| !s.is_empty()) {
            let auth_res = session
                .authenticate_password(&cfg.ssh_username, password)
                .await
                .map_err(|e| format!("SSH 密码认证失败：{e}"))?;
            authenticated = auth_res.success();
        }
    }

    if !authenticated {
        return Err("SSH 认证失败：请检查用户名、密码或私钥配置。".to_string());
    }

    Ok(session)
}

pub async fn start_local_tunnel(cfg: SshForwardConfig) -> Result<ActiveSshTunnel, String> {
    let session = Arc::new(connect_ssh_session(&cfg).await?);
    let listener = TcpListener::bind("127.0.0.1:0")
        .await
        .map_err(|e| format!("无法绑定本地隧道端口：{e}"))?;
    let local_port = listener
        .local_addr()
        .map_err(|e| format!("获取本地端口失败：{e}"))?
        .port();

    let target_host = cfg.target_host.clone();
    let target_port = cfg.target_port;
    let (shutdown_tx, mut shutdown_rx) = watch::channel(false);

    let task = tokio::spawn(async move {
        loop {
            tokio::select! {
                _ = shutdown_rx.changed() => {
                    if *shutdown_rx.borrow() {
                        break;
                    }
                }
                accepted = listener.accept() => {
                    let Ok((mut inbound, peer_addr)) = accepted else {
                        break;
                    };
                    let sess = Arc::clone(&session);
                    let t_host = target_host.clone();
                    tokio::spawn(async move {
                        let channel = match sess
                            .channel_open_direct_tcpip(
                                t_host,
                                target_port as u32,
                                peer_addr.ip().to_string(),
                                peer_addr.port() as u32,
                            )
                            .await
                        {
                            Ok(ch) => ch,
                            Err(_) => return,
                        };
                        let mut ssh_stream = channel.into_stream();
                        let _ = tokio::io::copy_bidirectional(&mut inbound, &mut ssh_stream).await;
                    });
                }
            }
        }
    });

    Ok(ActiveSshTunnel {
        local_port,
        shutdown_tx,
        abort_handle: task.abort_handle(),
    })
}
