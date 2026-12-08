use std::{future::Future, time::Duration};

use anyhow::{anyhow, Result};
use russh::keys::agent::{
    client::{AgentClient, AgentStream},
    AgentIdentity,
};

type Client = AgentClient<Box<dyn AgentStream + Send + Unpin>>;
type Identities = (Client, Vec<AgentIdentity>);

const DISCOVERY_TIMEOUT: Duration = Duration::from_secs(4);

pub(crate) async fn load(endpoint: Option<&str>) -> Result<Identities> {
    let endpoint = endpoint.map(str::trim).filter(|path| !path.is_empty());
    load_platform(endpoint).await
}

async fn discover(
    connect: impl Future<Output = Result<Client, russh::keys::Error>>,
) -> Result<Identities> {
    tokio::time::timeout(DISCOVERY_TIMEOUT, async {
        let mut client = connect
            .await
            .map_err(|_| anyhow!("无法连接本机 SSH Agent，请确认已启动并检查端点设置"))?;
        let keys = client
            .request_identities()
            .await
            .map_err(|_| anyhow!("无法读取 SSH Agent 密钥"))?;
        Ok((client, keys))
    })
    .await
    .map_err(|_| anyhow!("读取 SSH Agent 密钥超时"))?
}

#[cfg(unix)]
fn expand_socket_path(path: &str) -> Result<std::path::PathBuf> {
    let path = if let Some(relative) = path.strip_prefix("~/") {
        std::env::var_os("HOME")
            .map(std::path::PathBuf::from)
            .ok_or_else(|| anyhow!("无法定位 SSH Agent 套接字，请提供绝对路径"))?
            .join(relative)
    } else {
        std::path::PathBuf::from(path)
    };
    anyhow::ensure!(path.is_absolute(), "SSH Agent 套接字必须是本机绝对路径");
    Ok(path)
}

#[cfg(unix)]
async fn load_platform(endpoint: Option<&str>) -> Result<Identities> {
    let path = match endpoint {
        Some(path) => expand_socket_path(path)?,
        None => {
            let path = std::env::var_os("SSH_AUTH_SOCK")
                .filter(|value| !value.is_empty())
                .ok_or_else(|| anyhow!("未找到 SSH_AUTH_SOCK，请启动 SSH Agent 或配置套接字"))?;
            let path = std::path::PathBuf::from(path);
            anyhow::ensure!(path.is_absolute(), "SSH Agent 套接字必须是本机绝对路径");
            path
        }
    };
    discover(async move {
        AgentClient::connect_uds(path)
            .await
            .map(AgentClient::dynamic)
    })
    .await
}

#[cfg(windows)]
async fn load_pipe(path: &str) -> Result<Identities> {
    // Only allow a pipe on this machine. Never connect to a remote UNC endpoint.
    anyhow::ensure!(
        path.to_ascii_lowercase().starts_with(r"\\.\pipe\") && path.len() > 9,
        "SSH Agent 端点必须是本机 Windows 命名管道"
    );
    discover(async {
        AgentClient::connect_named_pipe(path)
            .await
            .map(AgentClient::dynamic)
    })
    .await
}

#[cfg(windows)]
async fn load_pageant() -> Result<Identities> {
    discover(async {
        AgentClient::connect_pageant()
            .await
            .map(AgentClient::dynamic)
    })
    .await
}

#[cfg(windows)]
async fn load_platform(endpoint: Option<&str>) -> Result<Identities> {
    let Some(endpoint) = endpoint else {
        let pipe = load_pipe(r"\\.\pipe\openssh-ssh-agent").await;
        if matches!(&pipe, Ok((_, keys)) if !keys.is_empty()) {
            return pipe;
        }
        // Pageant is also usable when OpenSSH is running with no keys loaded.
        return match load_pageant().await {
            Ok(pageant) => Ok(pageant),
            Err(_) if pipe.is_ok() => pipe,
            Err(error) => Err(error),
        };
    };
    if endpoint.eq_ignore_ascii_case("pageant") {
        load_pageant().await
    } else {
        load_pipe(endpoint).await
    }
}

#[cfg(not(any(unix, windows)))]
async fn load_platform(_endpoint: Option<&str>) -> Result<Identities> {
    Err(anyhow!("当前平台不支持 SSH Agent"))
}
