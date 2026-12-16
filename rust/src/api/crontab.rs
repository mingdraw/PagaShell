//! User crontabs on the selected authenticated SSH session, without a PTY.
use super::ssh::{bounded_exec, server_status_command, ReadOnlyExecPolicy};
use anyhow::{anyhow, bail, ensure, Result};
use std::time::Duration;

const LIMIT: usize = 1024 * 1024;
const READ_ERROR: &str = "无法读取定时任务，请检查连接和 crontab 权限";
const UNKNOWN: &str = "定时任务保存结果未确认，请刷新后核对";
const INVALID: &str = "定时任务数据不完整或不是 UTF-8 文本";
const TOO_LARGE: &str = "crontab 超过 1 MiB，无法安全编辑";

pub struct RemoteCrontab {
    pub login: String,
    pub server_time: String,
    pub zone: String,
    pub content: String,
}

fn command(args: &str) -> String {
    format!(
        "{} pagashell-cron {args}",
        server_status_command(include_str!("crontab.sh"))
    )
}

pub async fn ssh_read_crontab(session_id: u32) -> Result<RemoteCrontab> {
    execute(session_id, command("read"), None).await
}

pub async fn ssh_write_crontab(
    session_id: u32,
    expected: String,
    content: String,
) -> Result<RemoteCrontab> {
    ensure!(expected.len() <= LIMIT && content.len() <= LIMIT, TOO_LARGE);
    ensure!(
        !expected.contains('\0')
            && !content.contains('\0')
            && (content.is_empty() || content.ends_with('\n')),
        INVALID
    );
    // Send the exact baseline and replacement through stdin, never argv.
    let cmd = command(&format!("write {} {}", expected.len(), content.len()));
    let mut payload = expected.into_bytes();
    payload.extend_from_slice(content.as_bytes());
    execute(session_id, cmd, Some(&payload)).await
}

async fn execute(session_id: u32, command: String, input: Option<&[u8]>) -> Result<RemoteCrontab> {
    let error = if input.is_some() { UNKNOWN } else { READ_ERROR };
    let policy = ReadOnlyExecPolicy {
        overall_timeout: Some(Duration::from_secs(15)),
        closed: "SSH 会话已关闭，请重新连接",
        timeout: error,
        connection: error,
        denied: error,
        too_large: if input.is_some() { UNKNOWN } else { TOO_LARGE },
        incomplete: error,
    };
    let (bytes, code) = bounded_exec(
        session_id,
        command,
        &policy,
        LIMIT + 1024,
        READ_ERROR,
        None,
        input,
    )
    .await?;
    match code {
        0 => parse(&bytes).map_err(|e| if input.is_some() { anyhow!(UNKNOWN) } else { e }),
        40 => bail!("服务器未安装 crontab 或当前用户无法使用"),
        41 => bail!(READ_ERROR),
        42 => bail!("远端定时任务已变更，请刷新后重新编辑"),
        43 => bail!("服务器拒绝保存，请检查 cron 语法和用户权限"),
        _ => bail!(error),
    }
}

fn parse(bytes: &[u8]) -> Result<RemoteCrontab> {
    let text = std::str::from_utf8(bytes).map_err(|_| anyhow!(INVALID))?;
    let (header, content) = text.split_once('\n').ok_or_else(|| anyhow!(INVALID))?;
    let fields: Vec<_> = header.split('\t').collect();
    let ["PAGASHELL_CRON", login, server_time, zone, length] = fields.as_slice() else {
        bail!(INVALID)
    };
    ensure!(content.len() <= LIMIT, TOO_LARGE);
    ensure!(
        length.trim().parse().ok() == Some(content.len())
            && !login.is_empty()
            && !server_time.is_empty()
            && !content.contains('\0')
            && !header.chars().any(|c| c.is_control() && c != '\t'),
        INVALID
    );
    Ok(RemoteCrontab {
        login: (*login).into(),
        server_time: (*server_time).into(),
        zone: (*zone).into(),
        content: content.into(),
    })
}

#[cfg(all(test, unix))]
#[path = "crontab_tests.rs"]
mod tests;
