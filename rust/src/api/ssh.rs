//! SSH/SFTP 引擎：基于 russh 的纯 Rust 实现，经 flutter_rust_bridge 暴露给 Dart。
//!
//! 会话以 u32 句柄标识，注册在进程级会话表中；终端通道由单一 owner task
//! 持有，读写/resize/关闭通过 mpsc 指令传递，避免跨任务共享可变通道。

use std::collections::{HashMap, HashSet, VecDeque};
use std::future::Future;
use std::net::{IpAddr, SocketAddr};
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, LazyLock};
use std::time::Duration;

use anyhow::{anyhow, Context, Result};
use futures_util::{stream, StreamExt, TryStreamExt};
use russh::client::{self, Handle};
use russh::keys::agent::AgentIdentity;
use russh::keys::{
    decode_secret_key, HashAlg, PrivateKey, PrivateKeyWithHashAlg, PublicKey,
    PublicKeyOrCertificate,
};
use russh::{ChannelMsg, Disconnect, MethodKind};
use russh_sftp::client::error::Error as SftpError;
use russh_sftp::client::rawsession::Limits as SftpLimits;
use russh_sftp::client::{Config as SftpConfig, RawSftpSession, SftpSession};
use russh_sftp::protocol::{FileAttributes, OpenFlags, SftpHandle, StatusCode};
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt, BufReader, BufWriter};
use tokio::net::TcpListener;
use tokio::sync::{mpsc, watch, Mutex, Notify, RwLock, Semaphore};
use tokio::task::{JoinHandle, JoinSet};
use tokio_util::sync::CancellationToken;

use super::processes::{
    decode_process_details, parse_processes, ProcessInformation, ProcessSample, ProcessTable,
};
use super::server_status::{parse_status_with_storage_hint, StatusBaseline, StatusSample};
use super::terminal::TerminalFrame;
use crate::frb_generated::{RustOpaque, StreamSink};
use crate::ssh_x11;
#[cfg(test)]
use crate::terminal::stream::FRAME_INTERVAL;
use crate::terminal::stream::{FrameAcks, FramePacer, ShellOutput};
use crate::terminal::TerminalCore;

#[path = "ssh/mosh.rs"]
mod mosh;

/// SFTP 目录条目（跨 FFI 的普通数据结构）。
#[derive(Clone, Debug)]
pub struct SftpEntry {
    pub name: String,
    pub is_dir: bool,
    pub size: u64,
    pub modified_unix: u64,
    pub permissions: Option<u32>,
    pub is_symlink: bool,
    pub symlink_target: Option<String>,
}

#[derive(Clone, Debug)]
pub struct SftpTextFile {
    pub text: String,
    pub modified_unix: Option<u32>,
}

const SFTP_TEXT_LIMIT: usize = 2 * 1024 * 1024;

pub(super) fn check_text_bytes(bytes: &[u8]) -> Result<&str> {
    anyhow::ensure!(bytes.len() <= SFTP_TEXT_LIMIT, "文本文件不能超过 2 MiB");
    anyhow::ensure!(
        !bytes
            .iter()
            .any(|byte| matches!(byte, 0..=8 | 11..=12 | 14..=31 | 127)),
        "仅支持 UTF-8 文本文件"
    );
    std::str::from_utf8(bytes).context("仅支持 UTF-8 文本文件")
}

async fn checked_text_metadata(sftp: &SftpSession, path: &str) -> Result<FileAttributes> {
    let metadata = sftp
        .symlink_metadata(path)
        .await
        .context("无法读取文件信息")?;
    anyhow::ensure!(metadata.file_type().is_file(), "只可编辑普通文件");
    anyhow::ensure!(
        metadata
            .size
            .is_some_and(|size| size <= SFTP_TEXT_LIMIT as u64),
        "文本文件不能超过 2 MiB"
    );
    Ok(metadata)
}

async fn read_small_text_bytes(file: &mut russh_sftp::client::fs::File) -> Result<Vec<u8>> {
    let mut bytes = Vec::new();
    file.take((SFTP_TEXT_LIMIT + 1) as u64)
        .read_to_end(&mut bytes)
        .await
        .context("读取文本失败")?;
    check_text_bytes(&bytes)?;
    Ok(bytes)
}

pub async fn sftp_read_text(session_id: u32, path: String) -> Result<SftpTextFile> {
    with_metadata_sftp(session_id, true, |sftp| async move {
        read_small_text(&sftp, &path).await
    })
    .await
}

async fn read_small_text(sftp: &SftpSession, path: &str) -> Result<SftpTextFile> {
    let before = checked_text_metadata(sftp, path).await?;
    let mut file = sftp.open(path).await.context("读取文本失败")?;
    let bytes = read_small_text_bytes(&mut file).await?;
    let after = checked_text_metadata(sftp, path).await?;
    anyhow::ensure!(
        !remote_changed(&before, &after) && after.size == Some(bytes.len() as u64),
        "文件已被修改，请重新打开"
    );
    file.shutdown().await.context("读取文本失败")?;
    Ok(SftpTextFile {
        text: String::from_utf8(bytes).context("仅支持 UTF-8 文本文件")?,
        modified_unix: after.mtime,
    })
}

/// Validates size, mtime and the original bytes using a non-truncating handle.
/// SFTP v3 has no atomic compare-and-write. An external writer must still be
/// coordinated with by the user.
pub async fn sftp_save_text(
    session_id: u32,
    path: String,
    original: SftpTextFile,
    text: String,
) -> Result<()> {
    check_text_bytes(text.as_bytes())?;
    check_text_bytes(original.text.as_bytes())?;
    anyhow::ensure!(
        original.modified_unix.is_some(),
        "无法确认文件修改时间，不能保存"
    );
    with_metadata_sftp(session_id, true, |sftp| async move {
        save_small_text(&sftp, &path, &original, &text).await
    })
    .await
}

async fn save_small_text(
    sftp: &SftpSession,
    path: &str,
    original: &SftpTextFile,
    text: &str,
) -> Result<()> {
    let before = checked_text_metadata(sftp, path).await?;
    let expected_size = Some(original.text.len() as u64);
    anyhow::ensure!(
        before.mtime == original.modified_unix && before.size == expected_size,
        "文件已被修改，请重新打开"
    );
    let mut file = sftp
        .open_with_flags(path, OpenFlags::READ | OpenFlags::WRITE)
        .await
        .context("打开文件写入失败")?;
    let bytes = read_small_text_bytes(&mut file).await?;
    let handle = file.metadata().await.context("无法读取文件信息")?;
    let latest = checked_text_metadata(sftp, path).await?;
    anyhow::ensure!(
        handle.file_type().is_file()
            && !remote_changed(&before, &handle)
            && !remote_changed(&before, &latest)
            && bytes == original.text.as_bytes(),
        "文件已被修改，请重新打开"
    );
    file.seek(std::io::SeekFrom::Start(0))
        .await
        .context("写入文本失败")?;
    file.write_all(text.as_bytes())
        .await
        .context("写入文本失败")?;
    file.flush().await.context("写入文本失败")?;
    if text.len() < bytes.len() {
        file.set_metadata(FileAttributes {
            size: Some(text.len() as u64),
            ..FileAttributes::empty()
        })
        .await
        .context("写入文本失败")?;
    }
    file.shutdown().await.context("写入文本失败")
}

/// 服务间复制使用的实际数据路径，普通上传、下载不设置。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SftpCopyRoute {
    DirectPush,
    DirectPull,
    RelayUnsupported,
    RelayUnreachable,
    RelayInterrupted,
    RelayManual,
}

/// 传输进度事件。校验阶段单独上报已核对字节和断点，不计入传输量。
#[derive(Clone, Debug)]
pub struct TransferProgress {
    pub route: Option<SftpCopyRoute>,
    pub transferred: u64,
    pub total: u64,
    pub verifying: bool,
    /// 仅在文件完整写入且远端关闭确认成功后置为 true。
    pub completed: bool,
}

/// 传输块大小与进度上报节流阈值。
const TRANSFER_CHUNK: usize = 128 * 1024;
const TRANSFER_MAX_ADVERTISED_CHUNK: u64 = 256 * 1024;
const TRANSFER_FILE_BUFFER: usize = 1024 * 1024;
// 保持有界的写入流水线；较高 RTT 下允许最多约 2 MiB 的数据等待确认。
const TRANSFER_MAX_CONCURRENT_WRITES: usize = 16;
#[cfg(test)]
const TRANSFER_MAX_CONCURRENT_READS: usize = 16;
// A conservative fallback for servers which do not advertise a read limit.
const SFTP_DEFAULT_READ_LEN: u32 = 32 * 1024;
const TRANSFER_SFTP_POOL_MAX: usize = 3;
const TRANSFER_SFTP_IDLE_TTL: Duration = Duration::from_secs(60);
const PROGRESS_EMIT_EVERY: u64 = 512 * 1024;
const PROGRESS_EMIT_INTERVAL: Duration = Duration::from_millis(200);
const TRANSFER_IO_TIMEOUT: Duration = Duration::from_secs(10);
const TRANSFER_CLEANUP_TIMEOUT: Duration = Duration::from_secs(2);
const TRANSFER_RESPONSE_ATTEMPTS: usize = 3;
const TRANSFER_STALL: Duration =
    Duration::from_secs(TRANSFER_IO_TIMEOUT.as_secs() * TRANSFER_RESPONSE_ATTEMPTS as u64);
const SSH_CLEANUP_TIMEOUT: Duration = Duration::from_millis(500);

fn sftp_client_config() -> SftpConfig {
    let defaults = SftpConfig::default();
    SftpConfig {
        // Metadata sessions read bounded text files. Bulk reads use TransferSftp's own window.
        max_concurrent_reads: 1,
        max_concurrent_writes: TRANSFER_MAX_CONCURRENT_WRITES,
        // v4 otherwise splits a 128 KiB write into multiple 32 KiB framed requests.
        // The library still applies the server's packet and write limits.
        max_write_packet_len: defaults.max_packet_len,
        ..defaults
    }
}

#[derive(Debug)]
struct TransferTimeout;

impl std::fmt::Display for TransferTimeout {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "传输失败：远程服务无响应，已达到重试上限（2 次，30 秒）")
    }
}

impl std::error::Error for TransferTimeout {}

// 包括写入确认、flush 和 shutdown；库自身的 request timeout 不覆盖写入确认。
async fn transfer_io<T, E: Into<anyhow::Error>>(
    cancel: &CancellationToken,
    operation: impl Future<Output = std::result::Result<T, E>>,
) -> Result<T> {
    let cancelled = cancel.cancelled();
    tokio::pin!(operation);
    tokio::pin!(cancelled);
    for _ in 0..TRANSFER_RESPONSE_ATTEMPTS {
        tokio::select! {
            biased;
            _ = &mut cancelled => return Err(anyhow!("传输已取消")),
            result = tokio::time::timeout(TRANSFER_IO_TIMEOUT, &mut operation) => {
                match result {
                    Ok(result) => return result.map_err(Into::into),
                    // 保留同一请求继续等确认，不能重发可能已写入的块或重建同名文件。
                    Err(_) => continue,
                }
            }
        }
    }
    Err(anyhow::Error::new(TransferTimeout))
}

async fn transfer_cleanup<T>(operation: impl Future<Output = T>) {
    // 断线后的通道关闭必须有上限，不能挡住失败事件。
    let _ = tokio::time::timeout(TRANSFER_CLEANUP_TIMEOUT, operation).await;
}

enum ShellCmd {
    Data(Vec<u8>),
    Resize(u32, u32),
}

static TERMINAL_ACKS: LazyLock<std::sync::RwLock<HashMap<u32, Arc<FrameAcks>>>> =
    LazyLock::new(|| std::sync::RwLock::new(HashMap::new()));

struct FrameAckRegistration(u32, Arc<FrameAcks>);

impl FrameAckRegistration {
    fn new(session_id: u32, acks: Arc<FrameAcks>) -> Self {
        TERMINAL_ACKS
            .write()
            .unwrap()
            .insert(session_id, acks.clone());
        Self(session_id, acks)
    }
}

impl Drop for FrameAckRegistration {
    fn drop(&mut self) {
        let mut entries = TERMINAL_ACKS.write().unwrap();
        if entries
            .get(&self.0)
            .is_some_and(|acks| Arc::ptr_eq(acks, &self.1))
        {
            entries.remove(&self.0);
        }
    }
}

struct IncomingRemoteForward {
    channel: russh::Channel<client::Msg>,
    connected_port: u32,
    originator_is_loopback: bool,
    reply: client::ChannelOpenHandle,
}

type RemoteForwardSink = Arc<std::sync::RwLock<Option<mpsc::Sender<IncomingRemoteForward>>>>;

struct SessionEntry {
    peer: sftp_copy::Peer,
    copy_links: HashMap<u32, Arc<sftp_copy::Link>>,
    // A cancelled relay can lose the CLOSE acknowledgement. Do not open
    // another writer for that path until this connection has been retired.
    unconfirmed_copy_targets: HashSet<String>,
    copy_sockets: sftp_auth::Gate,
    mosh: Option<(SocketAddr, CancellationToken)>,
    x11: ssh_x11::Gate,
    recorder: Arc<crate::terminal::recording::Recorder>,
    // 认证需要独占访问；已认证连接的开通道和 disconnect 均只需共享访问。
    // 慢速 exec 通道不能挡住其他通道及退出时发送 disconnect。
    handle: Arc<RwLock<Handle<PinningHandler>>>,
    gateway_id: Option<u32>,
    shell_tx: Option<mpsc::Sender<ShellCmd>>,
    shell_task: Option<JoinHandle<()>>,
    pending_terminal_size: Option<(u32, u32)>,
    forwards: Option<(watch::Sender<bool>, JoinHandle<()>)>,
    forwards_starting: bool,
    remote_forwards: RemoteForwardSink,
    sftp_metadata: Arc<Mutex<Option<Arc<SftpSession>>>>,
    transfer_sftp_pool: Vec<PooledTransferSftp>,
    transfer_sftp_reaper: Option<JoinHandle<()>>,
    status_cache: Arc<Mutex<StatusSampleCache>>,
    sudo_probe_after: [Option<tokio::time::Instant>; 2],
}

static SESSIONS: LazyLock<Mutex<HashMap<u32, SessionEntry>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static NEXT_ID: AtomicU32 = AtomicU32::new(1);

#[derive(Clone)]
struct TransferCancellation {
    cancel: CancellationToken,
    finished: CancellationToken,
}

/// 进行中传输的取消标志表，键为 Dart 侧分配的 transfer_id。
static TRANSFER_CANCELS: LazyLock<Mutex<HashMap<u32, TransferCancellation>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// 未认证的握手结果。确认指纹后只能在这条连接上认证，避免二次连接竞态。
pub struct SshHandshake {
    pub session_id: u32,
    pub key_type: String,
    pub fingerprint: String,
}

struct PendingSession {
    host: String,
    port: u16,
    key: PublicKey,
    copy_sockets: sftp_auth::Gate,
    mosh_peer: Option<SocketAddr>,
    x11: ssh_x11::Gate,
    handle: Arc<RwLock<Handle<PinningHandler>>>,
    gateway_id: Option<u32>,
    fingerprint: String,
    authenticating: bool,
    cancelled: Arc<Notify>,
    remote_forwards: RemoteForwardSink,
}

static PENDING_SESSIONS: LazyLock<Mutex<HashMap<u32, PendingSession>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

struct PinningHandler {
    x11: ssh_x11::Gate,
    copy_sockets: sftp_auth::Gate,
    key: Arc<Mutex<Option<PublicKey>>>,
    remote_forwards: RemoteForwardSink,
}

impl client::Handler for PinningHandler {
    type Error = russh::Error;

    // 初次握手仅记录密钥，不发送凭据、不开放会话通道。
    // 认证由 ssh_authenticate 的指纹门禁控制；重协商沿用 russh 的密钥一致性检查。
    async fn check_server_key(
        &mut self,
        server_key: &PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        // Only bare host keys are negotiated. A host certificate would require CA validation.
        let PublicKeyOrCertificate::PublicKey {
            key: server_public_key,
            ..
        } = server_key
        else {
            return Ok(false);
        };
        let mut key = self.key.lock().await;
        match key.as_ref() {
            Some(pinned) => Ok(pinned.key_data() == server_public_key.key_data()),
            None => {
                *key = Some(server_public_key.clone());
                Ok(true)
            }
        }
    }

    async fn server_channel_open_x11(
        &mut self,
        channel: russh::Channel<client::Msg>,
        _originator_address: &str,
        _originator_port: u32,
        reply: client::ChannelOpenHandle,
        _session: &mut client::Session,
    ) -> Result<(), Self::Error> {
        self.x11.incoming(channel, reply);
        Ok(())
    }

    async fn server_channel_open_forwarded_streamlocal(
        &mut self,
        channel: russh::Channel<client::Msg>,
        socket_path: &str,
        reply: client::ChannelOpenHandle,
        _session: &mut client::Session,
    ) -> Result<(), Self::Error> {
        self.copy_sockets.incoming(socket_path, channel, reply);
        Ok(())
    }

    async fn server_channel_open_forwarded_tcpip(
        &mut self,
        channel: russh::Channel<client::Msg>,
        _connected_address: &str,
        connected_port: u32,
        originator_address: &str,
        _originator_port: u32,
        reply: client::ChannelOpenHandle,
        _session: &mut client::Session,
    ) -> Result<(), Self::Error> {
        let sender = self.remote_forwards.read().unwrap().clone();
        let Some(tx) = sender else {
            reply
                .reject(russh::ChannelOpenFailure::AdministrativelyProhibited)
                .await;
            return Ok(());
        };
        match tx.try_send(IncomingRemoteForward {
            channel,
            connected_port,
            originator_is_loopback: originator_address
                .parse::<IpAddr>()
                .is_ok_and(|ip| ip.to_canonical().is_loopback()),
            reply,
        }) {
            Ok(()) => {}
            Err(mpsc::error::TrySendError::Full(incoming)) => {
                incoming
                    .reply
                    .reject(russh::ChannelOpenFailure::ResourceShortage)
                    .await;
            }
            Err(mpsc::error::TrySendError::Closed(incoming)) => {
                incoming
                    .reply
                    .reject(russh::ChannelOpenFailure::AdministrativelyProhibited)
                    .await;
            }
        }
        Ok(())
    }
}

/// 只进行 SSH 握手并返回服务器指纹。此阶段不接收或发送密码。
pub async fn ssh_handshake(host: String, port: u16) -> Result<SshHandshake> {
    handshake(host, port, None, None, false).await
}

/// Keep host trust tied to the original hostname and UDP tied to this exact
/// IPv4 or IPv6 TCP peer, including its IPv6 scope.
pub async fn mosh_handshake(host: String, port: u16) -> Result<SshHandshake> {
    handshake(host, port, None, None, true).await
}

/// Only a terminal handle crosses the bridge, never the MOSH CONNECT record.
pub async fn mosh_open(
    session_id: u32,
    udp_ports: Option<String>,
    cols: u32,
    rows: u32,
) -> Result<u32> {
    mosh::open(session_id, udp_ports.as_deref(), cols, rows).await
}

/// 通过已校验并认证的网关建立 direct-tcpip 通道，目标仍需独立校验指纹。
/// gateway_id 必须为专用连接；失败或目标关闭时一并关闭该网关。
pub async fn ssh_handshake_via_gateway(
    host: String,
    port: u16,
    gateway_id: u32,
) -> Result<SshHandshake> {
    let result = handshake(host, port, Some(gateway_id), None, false).await;
    if result.is_err() {
        ssh_disconnect(gateway_id).await?;
    }
    result
}

/// A Page stream owns its TLS connection; closing the target closes the relay.
pub async fn ssh_handshake_via_page(
    host: String,
    port: u16,
    gateway: crate::api::page::PageGateway,
) -> Result<SshHandshake> {
    handshake(host, port, None, Some(gateway), false).await
}

#[flutter_rust_bridge::frb(ignore)]
#[derive(Clone)]
pub(crate) struct SshGatewayHandle {
    handle: Arc<RwLock<Handle<PinningHandler>>>,
}

impl SshGatewayHandle {
    pub(crate) fn is_closed(&self) -> bool {
        self.handle
            .try_read()
            .map(|guard| guard.is_closed())
            .unwrap_or(false)
    }

    pub(crate) async fn open_direct_tcpip(
        &self,
        host: String,
        port: u16,
    ) -> Result<russh::ChannelStream<client::Msg>> {
        let guard = self.handle.read().await;
        anyhow::ensure!(!guard.is_closed(), "网关连接不存在或已关闭");
        let channel = guard
            .channel_open_direct_tcpip(host, u32::from(port), "127.0.0.1", 0)
            .await?;
        Ok(channel.into_stream())
    }
}

#[flutter_rust_bridge::frb(ignore)]
pub(crate) async fn ssh_gateway_handle(gateway_id: u32) -> Result<SshGatewayHandle> {
    let handle = SESSIONS
        .lock()
        .await
        .get(&gateway_id)
        .context("网关连接不存在或已关闭")?
        .handle
        .clone();
    let gateway = SshGatewayHandle { handle };
    anyhow::ensure!(!gateway.is_closed(), "网关连接不存在或已关闭");
    Ok(gateway)
}

/// Only authenticated registry entries can open a desktop tunnel.
pub(crate) async fn desktop_tunnel(
    gateway_id: u32,
    host: String,
    port: u16,
) -> Result<russh::ChannelStream<client::Msg>> {
    let gateway = ssh_gateway_handle(gateway_id).await?;
    tokio::time::timeout(
        Duration::from_secs(15),
        gateway.open_direct_tcpip(host, port),
    )
    .await
    .context("网关隧道连接超时")?
}

fn hardware_aes_available() -> bool {
    #[cfg(any(target_arch = "x86", target_arch = "x86_64"))]
    {
        std::arch::is_x86_feature_detected!("aes")
            && std::arch::is_x86_feature_detected!("pclmulqdq")
    }
    #[cfg(target_arch = "aarch64")]
    {
        std::arch::is_aarch64_feature_detected!("aes")
            && std::arch::is_aarch64_feature_detected!("pmull")
    }
    #[cfg(not(any(target_arch = "x86", target_arch = "x86_64", target_arch = "aarch64")))]
    {
        false
    }
}

#[flutter_rust_bridge::frb(ignore)]
pub(crate) async fn ssh_handshake_addresses(
    host: String,
    addresses: &[SocketAddr],
    port: u16,
) -> Result<SshHandshake> {
    handshake_inner(host, port, None, None, false, Some(addresses)).await
}

async fn handshake(
    host: String,
    port: u16,
    gateway_id: Option<u32>,
    page_gateway: Option<crate::api::page::PageGateway>,
    for_mosh: bool,
) -> Result<SshHandshake> {
    handshake_inner(host, port, gateway_id, page_gateway, for_mosh, None).await
}

async fn handshake_inner(
    host: String,
    port: u16,
    gateway_id: Option<u32>,
    page_gateway: Option<crate::api::page::PageGateway>,
    for_mosh: bool,
    direct_addresses: Option<&[SocketAddr]>,
) -> Result<SshHandshake> {
    let using_page = page_gateway.is_some();
    let mut mosh_peer = None;
    let mut config = client::Config::default();
    config.keepalive_interval = Some(Duration::from_secs(30));
    config.nodelay = true;
    config.window_size = 16 * 1024 * 1024;
    if hardware_aes_available() {
        config.preferred.cipher = std::borrow::Cow::Borrowed(&[
            russh::cipher::AES_256_GCM,
            russh::cipher::AES_128_GCM,
            russh::cipher::CHACHA20_POLY1305,
            russh::cipher::AES_256_CTR,
            russh::cipher::AES_192_CTR,
            russh::cipher::AES_128_CTR,
        ]);
    }
    let config = Arc::new(config);

    let key = Arc::new(Mutex::new(None));
    let x11 = ssh_x11::Gate::default();
    let remote_forwards: RemoteForwardSink = Arc::new(std::sync::RwLock::new(None));
    let copy_sockets = sftp_auth::Gate::new();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
    let handle = tokio::time::timeout_at(deadline, async {
        let handler = PinningHandler {
            x11: x11.clone(),
            copy_sockets: copy_sockets.clone(),
            key: key.clone(),
            remote_forwards: remote_forwards.clone(),
        };
        if let Some(gateway) = page_gateway {
            let stream = crate::page::connect(gateway, &host, port, deadline).await?;
            client::connect_stream(config, stream, handler)
                .await
                .map_err(anyhow::Error::from)
        } else if let Some(id) = gateway_id {
            let handle = SESSIONS
                .lock()
                .await
                .get(&id)
                .ok_or_else(|| anyhow!("网关连接不存在或已关闭"))?
                .handle
                .clone();
            let channel = handle
                .read()
                .await
                .channel_open_direct_tcpip(host.clone(), u32::from(port), "127.0.0.1", 0)
                .await
                .context("无法通过网关建立隧道，请检查网关转发权限和目标地址")?;
            client::connect_stream(config, channel.into_stream(), handler)
                .await
                .map_err(anyhow::Error::from)
        } else if for_mosh {
            let (stream, peer) = mosh::connect(&host, port).await?;
            mosh_peer = Some(peer);
            client::connect_stream(config, stream, handler)
                .await
                .context("无法建立 Mosh 的 SSH 连接")
        } else {
            let addresses = match direct_addresses {
                Some(addrs) if !addrs.is_empty() => addrs.to_vec(),
                _ => tokio::net::lookup_host((host.as_str(), port))
                    .await
                    .map_err(anyhow::Error::from)?
                    .collect(),
            };
            let stream = crate::proxy::connect_happy_eyeballs(&addresses)
                .await
                .map_err(anyhow::Error::from)?;
            stream.set_nodelay(true).map_err(anyhow::Error::from)?;
            client::connect_stream(config, stream, handler)
                .await
                .map_err(anyhow::Error::from)
        }
    })
    .await
    .map_err(|_| anyhow!("连接超时: {host}:{port}"))?
    .map_err(|error| {
        if using_page || for_mosh {
            error
        } else {
            error.context(format!("无法连接 {host}:{port}"))
        }
    })?;

    let key = key.lock().await;
    let key = key
        .as_ref()
        .ok_or_else(|| anyhow!("服务器未提供主机密钥"))?;
    let fingerprint = key.fingerprint(HashAlg::Sha256).to_string();
    let result = SshHandshake {
        session_id: NEXT_ID.fetch_add(1, Ordering::Relaxed),
        key_type: key.algorithm().to_string(),
        fingerprint: fingerprint.clone(),
    };
    PENDING_SESSIONS.lock().await.insert(
        result.session_id,
        PendingSession {
            host,
            port,
            key: key.clone(),
            copy_sockets,
            mosh_peer,
            x11,
            handle: Arc::new(RwLock::new(handle)),
            gateway_id,
            fingerprint,
            authenticating: false,
            cancelled: Arc::new(Notify::new()),
            remote_forwards,
        },
    );
    let id = result.session_id;
    // 即使 Dart 侧退出确认页面或异常，也不无限保留未认证连接。
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_secs(180)).await;
        let pending = PENDING_SESSIONS.lock().await.remove(&id);
        if let Some(pending) = pending {
            pending.cancelled.notify_one();
            disconnect_handle(&pending.handle).await;
            if let Some(gateway_id) = pending.gateway_id {
                let _ = ssh_disconnect(gateway_id).await;
            }
        }
    });
    Ok(result)
}

enum Credentials {
    Password(String),
    PrivateKey {
        encoded: String,
        passphrase: Option<String>,
    },
    Agent {
        endpoint: Option<String>,
        key_fingerprint: Option<String>,
    },
}

/// 校验导入的私钥及口令，不连接服务器、不返回敏感的解析错误原文。
pub async fn ssh_validate_private_key(
    private_key: String,
    passphrase: Option<String>,
) -> Result<()> {
    load_private_key(private_key, passphrase).await.map(|_| ())
}

#[flutter_rust_bridge::frb(ignore)]
pub(crate) async fn load_private_key(
    encoded: String,
    passphrase: Option<String>,
) -> Result<PrivateKey> {
    if encoded.len() > 1024 * 1024 {
        return Err(anyhow!("私钥文件不能超过 1 MiB"));
    }
    // 加密私钥的 KDF 可能耗时，放到阻塞线程池，避免阻塞协议运行时。
    tokio::task::spawn_blocking(move || {
        decode_secret_key(
            encoded.trim(),
            passphrase.as_deref().filter(|p| !p.is_empty()),
        )
        .map_err(|_| anyhow!("私钥格式无效或口令错误，请检查 OpenSSH、PEM 或 PPK 私钥与口令"))
    })
    .await
    .map_err(|_| anyhow!("私钥解析失败"))?
}

/// 在已确认指纹的同一条连接上进行密码认证。
pub async fn ssh_authenticate(
    session_id: u32,
    expected_fingerprint: String,
    username: String,
    password: String,
) -> Result<u32> {
    authenticate(
        session_id,
        expected_fingerprint,
        username,
        Credentials::Password(password),
    )
    .await
}

/// 在已确认指纹的同一条连接上进行私钥认证，私钥只在本机用于签名。
pub async fn ssh_authenticate_private_key(
    session_id: u32,
    expected_fingerprint: String,
    username: String,
    private_key: String,
    passphrase: Option<String>,
) -> Result<u32> {
    authenticate(
        session_id,
        expected_fingerprint,
        username,
        Credentials::PrivateKey {
            encoded: private_key,
            passphrase,
        },
    )
    .await
}

pub struct RustSshAgentKey {
    pub fingerprint: String,
    pub algorithm: String,
    pub comment: String,
}

/// 只读取本机 Agent 提供的公开标识，不签名、不连接 SSH 服务。
pub async fn ssh_list_agent_keys(endpoint: Option<String>) -> Result<Vec<RustSshAgentKey>> {
    let (_, keys) = crate::ssh_agent::load(endpoint.as_deref()).await?;
    let mut seen = HashSet::new();
    Ok(keys
        .iter()
        .filter_map(|identity| {
            let key = identity.public_key();
            let fingerprint = key.fingerprint(HashAlg::Sha256).to_string();
            seen.insert(fingerprint.clone()).then(|| RustSshAgentKey {
                fingerprint,
                algorithm: key.algorithm().to_string(),
                comment: identity
                    .comment()
                    .chars()
                    .filter(|c| !c.is_control())
                    .take(120)
                    .collect(),
            })
        })
        .collect())
}

/// 复用已核验指纹的连接；私钥留在 Agent 中。
pub async fn ssh_authenticate_agent(
    session_id: u32,
    expected_fingerprint: String,
    username: String,
    endpoint: Option<String>,
    key_fingerprint: Option<String>,
) -> Result<u32> {
    authenticate(
        session_id,
        expected_fingerprint,
        username,
        Credentials::Agent {
            endpoint,
            key_fingerprint,
        },
    )
    .await
}

async fn negotiate_rsa_sha2(handle: &Handle<PinningHandler>) -> Result<Option<HashAlg>> {
    Ok(handle
        .best_supported_rsa_hash()
        .await
        .map_err(|_| anyhow!("无法协商 RSA 签名算法"))?
        .unwrap_or(Some(HashAlg::Sha256)))
}

type LoginResult = (client::AuthResult, Option<sftp_auth::Identity>);

async fn authenticate_with_agent(
    handle: &mut Handle<PinningHandler>,
    username: String,
    endpoint: Option<&str>,
    key_fingerprint: Option<&str>,
) -> Result<LoginResult> {
    let (mut agent, mut keys) = crate::ssh_agent::load(endpoint).await?;
    anyhow::ensure!(!keys.is_empty(), "SSH Agent 中没有可用密钥");
    if let Some(fingerprint) = key_fingerprint {
        keys.retain(|identity| {
            identity
                .public_key()
                .fingerprint(HashAlg::Sha256)
                .to_string()
                == fingerprint
        });
        anyhow::ensure!(!keys.is_empty(), "SSH Agent 中找不到指定指纹的密钥");
    }

    // Limit automatic offers so a large vault does not exhaust MaxAuthTries.
    const MAX_OFFERS: usize = 5;
    let mut attempted = 0;
    for identity in keys {
        if attempted >= MAX_OFFERS {
            break;
        }
        let hash = if identity.public_key().algorithm().is_rsa() {
            let Some(hash) = negotiate_rsa_sha2(handle).await? else {
                continue;
            };
            Some(hash)
        } else {
            None
        };
        attempted += 1;
        let result = match &identity {
            AgentIdentity::PublicKey { key, .. } => {
                handle
                    .authenticate_publickey_with(&username, key.clone(), hash, &mut agent)
                    .await
            }
            AgentIdentity::Certificate { certificate, .. } => {
                handle
                    .authenticate_certificate_with(&username, certificate.clone(), hash, &mut agent)
                    .await
            }
        }
        .map_err(|_| anyhow!("SSH Agent 无法完成签名或连接已关闭"))?;
        match result {
            client::AuthResult::Success => {
                return Ok((
                    result,
                    Some(sftp_auth::Identity::Agent {
                        endpoint: endpoint.map(str::to_owned),
                        identity: Box::new(identity),
                    }),
                ));
            }
            client::AuthResult::Failure {
                partial_success: true,
                ..
            } => {
                return Err(anyhow!("服务器要求额外的 SSH 认证，当前连接未完成"));
            }
            client::AuthResult::Failure {
                ref remaining_methods,
                ..
            } if !remaining_methods.contains(&MethodKind::PublicKey) => {
                return Ok((result, None));
            }
            _ => {}
        }
    }
    anyhow::ensure!(attempted > 0, "服务器不支持 SSH Agent 密钥的签名算法");
    Err(anyhow!(
        "SSH Agent 认证失败，请核对密钥指纹、用户名及服务器授权公钥"
    ))
}

async fn authenticate_inner(
    handle: &mut Handle<PinningHandler>,
    username: String,
    credentials: Credentials,
) -> Result<LoginResult> {
    match credentials {
        Credentials::Password(password) => handle
            .authenticate_password(username, password)
            .await
            .map(|auth| (auth, None))
            .map_err(|_| anyhow!("密码认证过程出错")),
        Credentials::PrivateKey {
            encoded,
            passphrase,
        } => {
            let key = Arc::new(load_private_key(encoded, passphrase).await?);
            let hash = if key.algorithm().is_rsa() {
                Some(negotiate_rsa_sha2(handle).await?.ok_or_else(|| {
                    anyhow!("服务器不支持 RSA SHA-2 签名，请使用 Ed25519 或 ECDSA 私钥")
                })?)
            } else {
                None
            };
            handle
                .authenticate_publickey(username, PrivateKeyWithHashAlg::new(key.clone(), hash))
                .await
                .map(|auth| (auth, Some(sftp_auth::Identity::Private(key))))
                .map_err(|_| anyhow!("私钥认证过程出错"))
        }
        Credentials::Agent {
            endpoint,
            key_fingerprint,
        } => {
            authenticate_with_agent(
                handle,
                username,
                endpoint.as_deref(),
                key_fingerprint.as_deref(),
            )
            .await
        }
    }
}

async fn authenticate(
    session_id: u32,
    expected_fingerprint: String,
    username: String,
    credentials: Credentials,
) -> Result<u32> {
    let (timeout, rejection) = match &credentials {
        Credentials::Password(_) => (15, "认证失败：用户名或密码错误"),
        Credentials::PrivateKey { .. } => (
            15,
            "私钥认证失败，请检查用户名及服务器 authorized_keys 配置",
        ),
        // An external Agent may require interactive user confirmation.
        Credentials::Agent { .. } => (
            60,
            "SSH Agent 认证失败，请核对密钥指纹、用户名及服务器授权公钥",
        ),
    };
    let (handle, cancelled, matches) = {
        let mut pending = PENDING_SESSIONS.lock().await;
        let entry = pending
            .get_mut(&session_id)
            .ok_or_else(|| anyhow!("待确认连接不存在或已超时"))?;
        if entry.authenticating {
            return Err(anyhow!("连接正在认证中"));
        }
        entry.authenticating = true;
        (
            entry.handle.clone(),
            entry.cancelled.clone(),
            entry.fingerprint == expected_fingerprint,
        )
    };
    if !matches {
        ssh_disconnect(session_id).await?;
        return Err(anyhow!("主机指纹不匹配，已拒绝认证"));
    }
    let auth = {
        let mut guard = handle.write().await;
        tokio::select! {
            biased;
            _ = cancelled.notified() => None,
            result = tokio::time::timeout(Duration::from_secs(timeout), authenticate_inner(&mut guard, username.clone(), credentials)) => Some(result),
        }
    };
    let (auth, signer) = match auth {
        Some(Ok(Ok(auth))) => auth,
        Some(Ok(Err(error))) => {
            ssh_disconnect(session_id).await?;
            return Err(error);
        }
        _ => {
            ssh_disconnect(session_id).await?;
            return Err(anyhow!("连接已取消、认证出错或超时"));
        }
    };
    if !auth.success() {
        ssh_disconnect(session_id).await?;
        return Err(anyhow!(rejection));
    }

    // 与断开操作使用相同锁顺序，避免待认证记录移除与就绪记录插入之间的空隙。
    let mut pending = PENDING_SESSIONS.lock().await;
    let entry = pending
        .remove(&session_id)
        .ok_or_else(|| anyhow!("连接已取消"))?;
    SESSIONS.lock().await.insert(
        session_id,
        SessionEntry {
            peer: sftp_copy::Peer::new(entry.host, entry.port, username, entry.key, signer),
            copy_links: HashMap::new(),
            unconfirmed_copy_targets: HashSet::new(),
            copy_sockets: entry.copy_sockets,
            mosh: entry.mosh_peer.map(|peer| (peer, CancellationToken::new())),
            x11: entry.x11,
            recorder: Arc::default(),
            handle,
            gateway_id: entry.gateway_id,
            shell_tx: None,
            shell_task: None,
            pending_terminal_size: None,
            forwards: None,
            forwards_starting: false,
            remote_forwards: entry.remote_forwards,
            sftp_metadata: Arc::default(),
            transfer_sftp_pool: Vec::new(),
            transfer_sftp_reaper: None,
            status_cache: Arc::default(),
            sudo_probe_after: [None; 2],
        },
    );
    Ok(session_id)
}

pub(super) async fn recorder(id: u32) -> Result<Arc<crate::terminal::recording::Recorder>> {
    SESSIONS
        .lock()
        .await
        .get(&id)
        .map(|s| s.recorder.clone())
        .ok_or_else(|| anyhow!("终端已关闭"))
}

/// Open a shell whose raw bytes are parsed and retained entirely in Rust.
pub async fn ssh_start_terminal(
    session_id: u32,
    cols: u32,
    rows: u32,
    scrollback: u32,
    output: StreamSink<TerminalFrame>,
) -> Result<()> {
    start_shell_output(
        session_id,
        cols,
        rows,
        ShellOutput {
            core: Box::new(TerminalCore::new(cols, rows, scrollback)),
            emit: Box::new(move |frame| output.add(frame).is_ok()),
        },
    )
    .await
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SshX11Status {
    Ready,
    NoDisplay,
    InvalidDisplay,
    NoAuthority,
    LocalUnavailable,
    AuthRejected,
    ServerRejected,
    Timeout,
    Unavailable,
    Interrupted,
}

/// Only explicitly started X11 sessions use this stream. Ordinary terminals
/// retain their existing frame format and do no local X server discovery.
#[derive(Clone)]
pub struct SshX11Event {
    pub status: Option<SshX11Status>,
    pub frame: Option<TerminalFrame>,
}

pub async fn ssh_probe_x11() -> SshX11Status {
    ssh_x11::probe().await
}

pub async fn ssh_stop_x11(session_id: u32) {
    if let Some(entry) = SESSIONS.lock().await.get(&session_id) {
        entry.x11.stop();
    }
}

/// 打开无 PTY 的保活会话通道以承载后台 X11 转发，并返回远端自动分配的 DISPLAY。
#[flutter_rust_bridge::frb(ignore)]
pub(crate) async fn ssh_start_daemon_x11(
    session_id: u32,
    on_status: impl Fn(SshX11Status) + Send + Sync + 'static,
    on_closed: impl FnOnce() + Send + 'static,
) -> Result<Option<Option<String>>> {
    let (handle, x11) = {
        let sessions = SESSIONS.lock().await;
        let entry = sessions
            .get(&session_id)
            .ok_or_else(|| anyhow!("会话不存在: {session_id}"))?;
        (entry.handle.clone(), entry.x11.clone())
    };

    let mut channel = {
        let guard = handle.read().await;
        guard.channel_open_session().await?
    };

    let Some(mut x11_lease) = x11
        .request(&mut channel, ssh_x11::Request::new(on_status))
        .await
    else {
        return Ok(None);
    };

    channel
        .exec(
            true,
            "printf 'PAGASHELL_X11_DISPLAY=%s\\n' \"${DISPLAY:-}\"; trap 'exit 0' TERM INT HUP; while :; do sleep 3600; done",
        )
        .await?;

    let mut display: Option<String> = None;
    let mut line_buf: Vec<u8> = Vec::new();
    let mut channel_closed = false;
    let _ = tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            match channel.wait().await {
                Some(ChannelMsg::Data { data }) => {
                    if line_buf.len() < 4096 {
                        let take = data.len().min(4096 - line_buf.len());
                        line_buf.extend_from_slice(&data[..take]);
                    }
                    let text = String::from_utf8_lossy(&line_buf);
                    if let Some(pos) = text.find("PAGASHELL_X11_DISPLAY=") {
                        let rest = &text[pos + "PAGASHELL_X11_DISPLAY=".len()..];
                        if let Some(nl) = rest.find('\n') {
                            let val = rest[..nl].trim_matches(['\r', ' ', '\t']);
                            if !val.is_empty() {
                                display = Some(val.to_owned());
                            }
                            break;
                        }
                    }
                    if line_buf.len() >= 4096 {
                        break;
                    }
                }
                Some(ChannelMsg::Close) | Some(ChannelMsg::ExitStatus { .. }) | None => {
                    channel_closed = true;
                    break;
                }
                Some(_) => {}
            }
        }
    })
    .await;

    if channel_closed {
        drop(x11_lease);
        on_closed();
        return Ok(None);
    }

    struct X11CloseGuard(Option<Box<dyn FnOnce() + Send>>);
    impl Drop for X11CloseGuard {
        fn drop(&mut self) {
            if let Some(cb) = self.0.take() {
                cb();
            }
        }
    }

    let mut sessions = SESSIONS.lock().await;
    let Some(entry) = sessions.get_mut(&session_id) else {
        drop(sessions);
        drop(x11_lease);
        on_closed();
        return Err(anyhow!("会话已关闭"));
    };
    if let Some(prev) = entry.shell_task.take() {
        prev.abort();
    }
    entry.shell_tx = None;
    let guard = X11CloseGuard(Some(Box::new(on_closed)));
    entry.shell_task = Some(tokio::spawn(async move {
        let _closed_guard = guard;
        let lease = &mut x11_lease;
        while let Some(msg) = channel.wait().await {
            if matches!(msg, ChannelMsg::Close | ChannelMsg::ExitStatus { .. }) {
                break;
            }
        }
        let _ = lease;
    }));
    Ok(Some(display))
}

pub async fn ssh_start_x11_terminal(
    session_id: u32,
    cols: u32,
    rows: u32,
    scrollback: u32,
    output: StreamSink<SshX11Event>,
) {
    let frames = output.clone();
    let statuses = output.clone();
    let request = ssh_x11::Request::new(move |status| {
        let _ = statuses.add(SshX11Event {
            status: Some(status),
            frame: None,
        });
    });
    if let Err(error) = start_shell_program(
        session_id,
        cols,
        rows,
        ShellOutput {
            core: Box::new(TerminalCore::new(cols, rows, scrollback)),
            emit: Box::new(move |frame| {
                frames
                    .add(SshX11Event {
                        frame: Some(frame),
                        status: None,
                    })
                    .is_ok()
            }),
        },
        ShellProgram::X11(request),
    )
    .await
    {
        let _ = output.add_error(error);
    }
}

/// Start a fixed Docker exec command on a dedicated SSH PTY.
pub async fn ssh_start_docker_terminal(
    session_id: u32,
    container_id: String,
    cols: u32,
    rows: u32,
    scrollback: u32,
    output: StreamSink<TerminalFrame>,
) {
    let frames = output.clone();
    start_docker_terminal_output(
        session_id,
        &container_id,
        cols,
        rows,
        ShellOutput {
            core: Box::new(TerminalCore::new(cols, rows, scrollback)),
            emit: Box::new(move |frame| frames.add(frame).is_ok()),
        },
        Arc::new(move |error| {
            let _ = output.add_error(error);
        }),
    )
    .await;
}

async fn start_docker_terminal_output(
    session_id: u32,
    container_id: &str,
    cols: u32,
    rows: u32,
    output: ShellOutput,
    report_error: Arc<dyn Fn(anyhow::Error) + Send + Sync>,
) {
    let errors = report_error.clone();
    let result = async {
        let command = super::docker::docker_terminal_command(session_id, container_id).await?;
        tokio::time::timeout(
            Duration::from_secs(8),
            start_shell_program(
                session_id,
                cols,
                rows,
                output,
                ShellProgram::Docker(
                    command,
                    Box::new(move |code, diagnostic| {
                        errors(anyhow!(super::docker::docker_terminal_exec_error(
                            code,
                            &diagnostic
                        )));
                    }),
                ),
            ),
        )
        .await
        .map_err(|_| anyhow!("容器终端连接超时，请重试"))?
    }
    .await;
    // FRB 的 StreamSink API 不会把返回 Future 的 Err 转入输出流。
    // 所有可预期的启动失败必须通过同一错误流送达 Dart。
    if let Err(error) = result {
        report_error(error);
    }
}

async fn start_shell_output(
    session_id: u32,
    cols: u32,
    rows: u32,
    output: ShellOutput,
) -> Result<()> {
    start_shell_program(session_id, cols, rows, output, ShellProgram::Login).await
}

type ShellExitReporter = Box<dyn FnOnce(u32, Vec<u8>) + Send>;

enum ShellProgram {
    Login,
    X11(ssh_x11::Request),
    Docker(String, ShellExitReporter),
}

async fn start_shell_program(
    session_id: u32,
    cols: u32,
    rows: u32,
    mut output: ShellOutput,
    program: ShellProgram,
) -> Result<()> {
    let (handle, x11, (cols, rows)) = {
        let sessions = SESSIONS.lock().await;
        let entry = sessions
            .get(&session_id)
            .ok_or_else(|| anyhow!("会话不存在: {session_id}"))?;
        (
            entry.handle.clone(),
            entry.x11.clone(),
            entry.pending_terminal_size.unwrap_or((cols, rows)),
        )
    };

    let mut channel = {
        let guard = handle.read().await;
        guard.channel_open_session().await?
    };
    let (mut x11_lease, command, report_exit) = match program {
        ShellProgram::Login => (None, None, None),
        ShellProgram::X11(request) => (x11.request(&mut channel, request).await, None, None),
        ShellProgram::Docker(command, report) => (None, Some(command), Some(report)),
    };
    channel
        .request_pty(false, "xterm-256color", cols, rows, 0, 0, &[])
        .await?;
    if let Some(command) = command {
        channel.exec(true, command).await?;
    } else {
        channel.request_shell(false).await?;
    }
    output.resize(cols, rows);

    let (tx, mut rx) = mpsc::channel::<ShellCmd>(64);
    let acks = Arc::<FrameAcks>::default();
    let mut sessions = SESSIONS.lock().await;
    let entry = sessions
        .get_mut(&session_id)
        .ok_or_else(|| anyhow!("会话不存在: {session_id}"))?;
    // 布局通知可能早于 PTY 就绪。先补发启动期间的最新尺寸，再发布
    // 命令队列，使后续 resize 不会被旧尺寸覆盖。
    if let Some((c, r)) = entry.pending_terminal_size.take() {
        if (c, r) != (cols, rows) {
            tx.try_send(ShellCmd::Resize(c, r))
                .map_err(|_| anyhow!("终端已关闭"))?;
        }
    }
    // 与队列一起注册任务，关闭时可直接取消正在等待 SSH 流控的写入，
    // 不必把 Close 排在可能已经填满的输入队列后面。
    let mut pacer = FramePacer::new(acks.clone());
    let ack_registration = FrameAckRegistration::new(session_id, acks);
    output.core.recorder = Some(entry.recorder.clone());
    let (mut channel, writer) = channel.split();
    if let Some(prev) = entry.shell_task.take() {
        prev.abort();
    }
    entry.shell_tx = Some(tx);
    entry.shell_task = Some(tokio::spawn(async move {
        let _ack_registration = ack_registration;
        let mut channel_closed = false;
        let mut exit_code = None;
        let mut pending_packet = None;
        let mut outbound = VecDeque::new();
        let mut writing = None;
        // Only container terminals retain a bounded startup diagnostic for classification.
        let mut startup_diagnostic = Vec::new();
        loop {
            if channel_closed && !output.pending() {
                break;
            }
            if !channel_closed && writing.is_none() {
                if let Some(command) = outbound.pop_front() {
                    let writer = &writer;
                    writing = Some(Box::pin(async move {
                        match command {
                            ShellCmd::Data(data) => writer.data_bytes(data).await,
                            ShellCmd::Resize(c, r) => writer.window_change(c, r, 0, 0).await,
                        }
                    }));
                }
            }
            // A full russh receive queue blocks its connection loop, including
            // SSH writes. Keep draining it while Dart applies a frame. The
            // terminal's scrollback bounds the retained output.
            tokio::select! {
                msg = channel.wait(), if !channel_closed && pending_packet.is_none() => match msg {
                    Some(ChannelMsg::Data { data }) | Some(ChannelMsg::ExtendedData { data, .. }) => {
                        if report_exit.is_some() {
                            let length = data.len().min(8192 - startup_diagnostic.len());
                            startup_diagnostic.extend_from_slice(&data[..length]);
                        }
                        if !data.is_empty() {
                            output.record_output(&data);
                            pending_packet = Some((data, 0usize));
                        }
                    }
                    Some(ChannelMsg::Close) | None => {
                        x11_lease.take();
                        channel_closed = true;
                        output.finish();
                    },
                    Some(ChannelMsg::ExitStatus { exit_status }) => exit_code = Some(exit_status),
                    Some(ChannelMsg::Failure) if report_exit.is_some() => {
                        exit_code = Some(75);
                        channel_closed = true;
                        output.finish();
                    },
                    Some(_) => {}
                },
                _ = tokio::task::consume_budget(), if !channel_closed && pending_packet.is_some() => {
                    let (data, offset) = pending_packet.as_mut().unwrap();
                    let batch_end = (*offset + 16 * 1024).min(data.len());
                    let replies = output.feed_parsed(&data[*offset..batch_end]);
                    *offset = batch_end;
                    if batch_end == data.len() { pending_packet = None; }
                    if !replies.is_empty() { outbound.push_back(ShellCmd::Data(replies)); }
                }
                _ = tokio::time::sleep(output.sync_remaining().unwrap_or(Duration::ZERO)), if output.synchronizing() => {
                    let replies = output.expire_sync();
                    if !channel_closed && !replies.is_empty() { outbound.push_back(ShellCmd::Data(replies)); }
                }
                _ = pacer.due(), if output.pending() && !output.synchronizing() => {
                    let replies = output.expire_sync();
                    if !channel_closed && !replies.is_empty() { outbound.push_back(ShellCmd::Data(replies)); }
                    if !output.flush(&mut pacer) { break; }
                },
                result = async { writing.as_mut().unwrap().await }, if !channel_closed && writing.is_some() => {
                    writing = None;
                    if result.is_err() { break; }
                },
                cmd = rx.recv(), if !channel_closed && outbound.is_empty() => match cmd {
                    Some(ShellCmd::Data(data)) => {
                        outbound.push_back(ShellCmd::Data(data));
                    }
                    Some(ShellCmd::Resize(c, r)) => {
                        output.resize(c, r);
                        outbound.push_back(ShellCmd::Resize(c, r));
                    }
                    None => {
                        let _ = tokio::time::timeout(SSH_CLEANUP_TIMEOUT, async {
                            let _ = writer.eof().await;
                            let _ = writer.close().await;
                        }).await;
                        break;
                    }
                },
            }
            // A peer that refuses both queries and input cannot grow this queue indefinitely.
            if outbound.len() > 64 {
                break;
            }
        }
        if let (Some(report), Some(code)) = (report_exit, exit_code.filter(|code| *code != 0)) {
            report(code, startup_diagnostic);
        }
    }));
    Ok(())
}

/// 向终端写入用户输入。
pub async fn ssh_write(session_id: u32, data: Vec<u8>) -> Result<()> {
    shell_tx(session_id)
        .await?
        .send(ShellCmd::Data(data))
        .await
        .map_err(|_| anyhow!("终端已关闭"))
}

/// 通知远端终端尺寸变化；shell 尚未就绪时保留最新尺寸，启动后补发。
pub async fn ssh_resize(session_id: u32, cols: u32, rows: u32) -> Result<()> {
    let tx = {
        let mut sessions = SESSIONS.lock().await;
        let entry = sessions
            .get_mut(&session_id)
            .ok_or_else(|| anyhow!("会话不存在: {session_id}"))?;
        match entry.shell_tx.clone() {
            Some(tx) => tx,
            None => {
                entry.pending_terminal_size = Some((cols, rows));
                return Ok(());
            }
        }
    };
    tx.send(ShellCmd::Resize(cols, rows))
        .await
        .map_err(|_| anyhow!("终端已关闭"))
}

/// Dart 已应用指定帧，放行下一帧。关闭会话、重复或迟到的 ack 静默忽略。
#[flutter_rust_bridge::frb(sync)]
pub fn ssh_terminal_ack(session_id: u32, frame_id: u32) {
    if let Some(acks) = TERMINAL_ACKS.read().unwrap().get(&session_id) {
        acks.ack(frame_id);
    }
}

/// Resolve counters and device topology off the UI isolate. A prior sample
/// from a different SSH connection is discarded even if the host is the same.
pub async fn ssh_read_status_sample(
    session_id: u32,
    previous: Option<RustOpaque<StatusBaseline>>,
) -> Result<StatusSample> {
    let cache = SESSIONS
        .lock()
        .await
        .get(&session_id)
        .ok_or_else(|| anyhow!("会话不存在: {session_id}"))?
        .status_cache
        .clone();
    let mut cache = cache.lock().await;
    let plan = cache.plan(tokio::time::Instant::now());
    let command = status_sample_command(plan);
    let (output, code) = read_only_exec(session_id, command, &STATUS_POLICY, STATUS_LIMIT).await?;
    anyhow::ensure!(code == 0, "无法获取服务状态，请检查远端系统及读取权限");
    let output = String::from_utf8(output).map_err(|_| anyhow!("服务状态输出格式无效"))?;
    let skip_storage = !plan.1
        && cache.storage.is_some()
        && previous
            .as_deref()
            .is_some_and(|p| p.matches_storage_version(session_id, cache.storage_version));
    let (merged, version) =
        cache.merge_for_sample(output, plan, tokio::time::Instant::now(), skip_storage)?;
    parse_status_with_storage_hint(
        &merged,
        Some(session_id),
        previous.as_deref(),
        version,
        skip_storage,
    )
}

/// 用独立、无 PTY 的 exec 通道执行固定只读采集脚本，不影响交互终端。
#[flutter_rust_bridge::frb(ignore)]
pub(crate) async fn ssh_read_server_status(session_id: u32) -> Result<String> {
    let cache = SESSIONS
        .lock()
        .await
        .get(&session_id)
        .ok_or_else(|| anyhow!("会话不存在: {session_id}"))?
        .status_cache
        .clone();
    let mut cache = cache.lock().await;
    let plan = cache.plan(tokio::time::Instant::now());
    let command = status_sample_command(plan);
    let (output, code) = read_only_exec(session_id, command, &STATUS_POLICY, STATUS_LIMIT).await?;
    anyhow::ensure!(code == 0, "无法获取服务状态，请检查远端系统及读取权限");
    let output = String::from_utf8(output).map_err(|_| anyhow!("服务状态输出格式无效"))?;
    cache.merge(output, plan, tokio::time::Instant::now())
}

const STATUS_LIMIT: usize = 512 * 1024;
const STATUS_STORAGE_INTERVAL: Duration = Duration::from_secs(30);
static STATUS_SCRIPT: LazyLock<String> =
    LazyLock::new(|| server_status_command(include_str!("server_status.sh")));

fn status_sample_command((system, storage): (bool, bool)) -> String {
    format!(
        "{} paga-status {} {}",
        *STATUS_SCRIPT,
        u8::from(system),
        u8::from(storage)
    )
}
const STATUS_POLICY: ReadOnlyExecPolicy = ReadOnlyExecPolicy {
    overall_timeout: Some(Duration::from_secs(8)),
    closed: "服务状态连接已关闭",
    timeout: "服务状态采集超时",
    connection: "无法获取服务状态，请检查远端系统及读取权限",
    denied: "服务器不允许采集服务状态",
    too_large: "服务状态数据过大",
    incomplete: "服务状态输出格式无效",
};

#[flutter_rust_bridge::frb(ignore)]
#[derive(Default)]
struct StatusSampleCache {
    system: Option<String>,
    storage: Option<(tokio::time::Instant, String)>,
    storage_version: u64,
}

impl StatusSampleCache {
    fn plan(&self, now: tokio::time::Instant) -> (bool, bool) {
        (
            self.system.is_none(),
            self.storage
                .as_ref()
                .is_none_or(|(expires, _)| now >= *expires),
        )
    }

    fn merge(
        &mut self,
        output: String,
        plan: (bool, bool),
        now: tokio::time::Instant,
    ) -> Result<String> {
        self.merge_for_sample(output, plan, now, false)
            .map(|(merged, _)| merged)
    }

    fn merge_for_sample(
        &mut self,
        output: String,
        plan: (bool, bool),
        now: tokio::time::Instant,
        skip_storage: bool,
    ) -> Result<(String, Option<u64>)> {
        const END: &str = "PAGASHELL_STATUS_END";
        let Some(sample) = output.trim_end().strip_suffix(END) else {
            return Ok((output, None));
        };
        if plan.0 {
            self.system = Some(status_sections(
                sample,
                &[
                    "ARCHITECTURE",
                    "OS_RELEASE",
                    "MAC_VERSION",
                    "MAC_MEMORY_TOTAL",
                ],
            ));
        }
        if plan.1 {
            self.storage = Some((
                now + STATUS_STORAGE_INTERVAL,
                status_sections(
                    sample,
                    &[
                        "FILESYSTEMS",
                        "LINUX_STORAGE",
                        "LINUX_DEVICE_ALIASES",
                        "MAC_STORAGE",
                        "MAC_APFS",
                    ],
                ),
            ));
            self.storage_version = self.storage_version.wrapping_add(1).max(1);
        }
        let version = self.storage.is_some().then_some(self.storage_version);
        if plan.0 && plan.1 {
            return Ok((output, version));
        }
        let mut merged = sample.to_owned();
        if !plan.0 {
            merged.push_str(self.system.as_deref().unwrap_or_default());
        }
        if !plan.1 && !skip_storage {
            if let Some((_, storage)) = &self.storage {
                merged.push_str(storage);
            }
        }
        merged.push_str(END);
        merged.push('\n');
        anyhow::ensure!(merged.len() <= STATUS_LIMIT, STATUS_POLICY.too_large);
        Ok((merged, version))
    }
}

fn status_sections(sample: &str, names: &[&str]) -> String {
    let mut result = String::new();
    let mut include = false;
    for line in sample.lines() {
        if let Some(name) = line.strip_prefix("PAGASHELL_STATUS_") {
            include = names.contains(&name);
        }
        if include {
            result.push_str(line);
            result.push('\n');
        }
    }
    result
}

#[derive(Clone, Copy)]
pub(super) enum SudoProbe {
    Ports,
    Docker,
}

pub(super) fn should_probe_sudo(session_id: u32, probe: SudoProbe) -> bool {
    // The cache is advisory. Do not wait for the registry outside the exec deadline.
    SESSIONS.try_lock().map_or(true, |entries| {
        entries
            .get(&session_id)
            .and_then(|entry| entry.sudo_probe_after[probe as usize])
            .is_none_or(|after| tokio::time::Instant::now() >= after)
    })
}

pub(super) fn defer_sudo_probe(session_id: u32, probe: SudoProbe) {
    if let Ok(mut entries) = SESSIONS.try_lock() {
        if let Some(entry) = entries.get_mut(&session_id) {
            entry.sudo_probe_after[probe as usize] =
                Some(tokio::time::Instant::now() + Duration::from_secs(60));
        }
    }
}

#[flutter_rust_bridge::frb(ignore)]
pub(crate) fn server_status_command(script: &str) -> String {
    // include_str! 保留检出文件的换行；Windows 构建也必须发送 POSIX 换行。
    let script = script.replace("\r\n", "\n").replace('\'', "'\\''");
    format!("sh -c '{script}'")
}

static PROCESSES_SCRIPT: LazyLock<String> =
    LazyLock::new(|| server_status_command(include_str!("processes.sh")));

/// 列举进程，不分配 PTY，也不读取进程的命令行参数。
pub async fn ssh_read_processes(
    session_id: u32,
    previous: Option<RustOpaque<ProcessTable>>,
) -> Result<ProcessSample> {
    let (output, code) = process_exec(session_id, PROCESSES_SCRIPT.clone()).await?;
    if code != 0 {
        return Err(anyhow!("无法读取进程列表，请检查远端系统及权限"));
    }
    parse_processes(&output, Some(session_id), previous.as_deref())
}

/// 按需只读查询单个进程，采集前后核对 PID 与启动时间。
pub async fn ssh_read_process_details(
    session_id: u32,
    pid: u32,
    started_at: String,
) -> Result<ProcessInformation> {
    let command = process_target_command(include_str!("process_details.sh"), pid, &started_at)?;
    let (output, code) = process_exec(session_id, command).await?;
    match code {
        0 => decode_process_details(output, pid, started_at),
        64 => Err(anyhow!("进程管理仅支持 Linux 和 macOS")),
        65 => Err(anyhow!("进程已退出，请刷新列表")),
        66 => Err(anyhow!("进程已变化，请刷新后重试")),
        _ => Err(anyhow!("无法读取进程详情，请检查进程状态和读取权限")),
    }
}

/// 只向单个有效 PID 发送 TERM；执行前核对启动时间，不自动提升权限或重试。
pub async fn ssh_terminate_process(session_id: u32, pid: u32, started_at: String) -> Result<()> {
    let command = terminate_process_command(pid, &started_at)?;
    let (_, code) = process_exec(session_id, command).await?;
    match code {
        0 => Ok(()),
        64 => Err(anyhow!("进程管理仅支持 Linux 和 macOS")),
        65 => Err(anyhow!("进程已退出，请刷新列表")),
        66 => Err(anyhow!("进程已变化，请刷新后重试")),
        67 => Err(anyhow!("无法结束进程，进程可能已退出或权限不足")),
        _ => Err(anyhow!("结束进程失败，请检查连接和操作权限")),
    }
}

fn terminate_process_command(pid: u32, started_at: &str) -> Result<String> {
    if pid <= 1 || pid > i32::MAX as u32 {
        return Err(anyhow!("不能结束此进程"));
    }
    process_target_command(include_str!("terminate_process.sh"), pid, started_at)
}

fn process_target_command(script: &str, pid: u32, started_at: &str) -> Result<String> {
    if pid == 0 || pid > i32::MAX as u32 {
        return Err(anyhow!("进程编号无效，请刷新列表"));
    }
    // lstart 只允许 C locale 的日期字段，绝不把名称或自由命令拼进脚本。
    if started_at.is_empty()
        || started_at.len() > 64
        || started_at.split_whitespace().count() != 5
        || !started_at
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b' ' || byte == b':')
    {
        return Err(anyhow!("进程启动时间无效，请刷新列表"));
    }
    let started_at = started_at.split_whitespace().collect::<Vec<_>>().join(" ");
    Ok(format!(
        "{} paga-process {pid} '{started_at}'",
        server_status_command(script)
    ))
}

async fn process_exec(session_id: u32, command: String) -> Result<(Vec<u8>, u32)> {
    read_only_exec(session_id, command, &PROCESS_EXEC_POLICY, 4 * 1024 * 1024).await
}

#[flutter_rust_bridge::frb(ignore)]
pub(crate) struct ReadOnlyExecPolicy {
    pub overall_timeout: Option<Duration>,
    pub closed: &'static str,
    pub timeout: &'static str,
    pub connection: &'static str,
    pub denied: &'static str,
    pub too_large: &'static str,
    pub incomplete: &'static str,
}

const PROCESS_EXEC_POLICY: ReadOnlyExecPolicy = ReadOnlyExecPolicy {
    overall_timeout: None,
    closed: "进程管理连接已关闭",
    timeout: "进程操作超时",
    connection: "无法执行进程操作，请检查连接",
    denied: "此连接不允许进程管理",
    too_large: "进程数据过大",
    incomplete: "进程操作未完成，请刷新后检查",
};

#[flutter_rust_bridge::frb(ignore)]
pub(crate) async fn read_only_exec(
    session_id: u32,
    command: String,
    policy: &ReadOnlyExecPolicy,
    max_bytes: usize,
) -> Result<(Vec<u8>, u32)> {
    bounded_exec(
        session_id,
        command,
        policy,
        max_bytes,
        policy.connection,
        None,
        None,
    )
    .await
}

#[flutter_rust_bridge::frb(ignore)]
pub(super) async fn bounded_exec(
    session_id: u32,
    command: String,
    policy: &ReadOnlyExecPolicy,
    max_bytes: usize,
    open_error: &'static str,
    mut stderr: Option<&mut Vec<u8>>,
    stdin: Option<&[u8]>,
) -> Result<(Vec<u8>, u32)> {
    let deadline = policy
        .overall_timeout
        .map(|limit| tokio::time::Instant::now() + limit);
    let get_handle = async {
        let sessions = SESSIONS.lock().await;
        Ok::<_, anyhow::Error>(
            sessions
                .get(&session_id)
                .ok_or_else(|| anyhow!(policy.closed))?
                .handle
                .clone(),
        )
    };
    let handle = if let Some(deadline) = deadline {
        tokio::time::timeout_at(deadline, get_handle)
            .await
            .map_err(|_| anyhow!(policy.timeout))??
    } else {
        get_handle.await?
    };
    let step_deadline =
        || deadline.unwrap_or_else(|| tokio::time::Instant::now() + Duration::from_secs(8));
    let mut channel = tokio::time::timeout_at(step_deadline(), async {
        handle.read().await.channel_open_session().await
    })
    .await
    .map_err(|_| anyhow!(policy.timeout))?
    .map_err(|_| anyhow!(open_error))?;
    let result = tokio::time::timeout_at(step_deadline(), async {
        channel
            .exec(true, command)
            .await
            .map_err(|_| anyhow!(policy.connection))?;
        // Only fixed commands that consume their input before replying opt in.
        if let Some(input) = stdin {
            if !input.is_empty() {
                channel
                    .data(input)
                    .await
                    .map_err(|_| anyhow!(policy.connection))?;
            }
            channel
                .eof()
                .await
                .map_err(|_| anyhow!(policy.connection))?;
        }
        let mut output = Vec::new();
        let mut received = 0usize;
        let mut exit_status = None;
        while let Some(message) = channel.wait().await {
            let (data, target) = match message {
                ChannelMsg::Data { data } => (data, Some(&mut output)),
                ChannelMsg::ExtendedData { data, ext: 1 } => (data, stderr.as_deref_mut()),
                ChannelMsg::ExtendedData { data, .. } => (data, None),
                ChannelMsg::Failure => return Err(anyhow!(policy.denied)),
                ChannelMsg::ExitStatus { exit_status: code } => {
                    exit_status = Some(code);
                    continue;
                }
                ChannelMsg::Close => break,
                _ => continue,
            };
            // Count all received streams, even if the caller drops stderr.
            received = received.saturating_add(data.len());
            anyhow::ensure!(received <= max_bytes, policy.too_large);
            if let Some(target) = target {
                target.extend_from_slice(&data);
            }
        }
        let code = exit_status.ok_or_else(|| anyhow!(policy.incomplete))?;
        Ok((output, code))
    })
    .await
    .map_err(|_| anyhow!(policy.timeout))
    .and_then(|value| value);
    let _ = tokio::time::timeout(SSH_CLEANUP_TIMEOUT, channel.close()).await;
    result
}

/// 远端密钥管理命令执行结果（捕获 stdout、stderr 与退出码）。
#[flutter_rust_bridge::frb(ignore)]
pub(crate) struct KeyOpsExecOutput {
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
    pub exit_code: u32,
}

/// 在既有 SSH 会话上执行受限的非交互命令（用于免密部署与远端公钥管理）。
#[flutter_rust_bridge::frb(ignore)]
pub(crate) async fn key_ops_exec(
    session_id: u32,
    command: String,
    timeout: Duration,
    max_bytes: usize,
) -> Result<KeyOpsExecOutput> {
    let policy = ReadOnlyExecPolicy {
        overall_timeout: Some(timeout),
        closed: "SSH 会话已关闭，请重新连接",
        timeout: "远端密钥操作超时",
        connection: "无法执行远端密钥操作，请检查连接",
        denied: "远端服务器拒绝执行密钥操作",
        too_large: "远端返回数据过大，已中止操作",
        incomplete: "远端密钥操作未正常结束，请检查连接",
    };
    let mut stderr = Vec::new();
    let (stdout, exit_code) = bounded_exec(
        session_id,
        command,
        &policy,
        max_bytes,
        "无法打开远端执行通道，请检查连接",
        Some(&mut stderr),
        None,
    )
    .await?;
    Ok(KeyOpsExecOutput {
        stdout,
        stderr,
        exit_code,
    })
}

/// Docker HTTP 使用独立无 PTY 通道，HTTP body 不进入 shell 参数或终端。
#[flutter_rust_bridge::frb(ignore)]
pub(crate) async fn docker_api_channel(
    session_id: u32,
    command: String,
) -> Result<russh::Channel<russh::client::Msg>> {
    let handle = SESSIONS
        .lock()
        .await
        .get(&session_id)
        .ok_or_else(|| anyhow!("Docker 操作连接已关闭"))?
        .handle
        .clone();
    let channel = handle
        .read()
        .await
        .channel_open_session()
        .await
        .map_err(|_| anyhow!("无法连接 Docker API，请检查连接"))?;
    if channel.exec(true, command).await.is_err() {
        let _ = tokio::time::timeout(SSH_CLEANUP_TIMEOUT, channel.close()).await;
        return Err(anyhow!("无法连接 Docker API，请检查连接"));
    }
    Ok(channel)
}

pub(super) async fn open_agent_channel(
    session_id: u32,
) -> Result<russh::Channel<russh::client::Msg>> {
    let handle = SESSIONS
        .lock()
        .await
        .get(&session_id)
        .ok_or_else(|| anyhow!("SSH 会话已关闭"))?
        .handle
        .clone();
    let channel = handle.read().await.channel_open_session().await;
    channel.map_err(|_| anyhow!("无法打开 SSH 后台通道"))
}

async fn disconnect_handle(handle: &RwLock<Handle<PinningHandler>>) {
    let _ = tokio::time::timeout(SSH_CLEANUP_TIMEOUT, async {
        handle
            .read()
            .await
            .disconnect(Disconnect::ByApplication, "", "en")
            .await
    })
    .await;
}

/// 关闭会话：结束 shell 通道并断开连接。
pub async fn ssh_disconnect(session_id: u32) -> Result<()> {
    let pending = PENDING_SESSIONS.lock().await.remove(&session_id);
    if let Some(pending) = pending {
        pending.cancelled.notify_one();
        disconnect_handle(&pending.handle).await;
        if let Some(id) = pending.gateway_id {
            Box::pin(ssh_disconnect(id)).await?;
        }
    }
    let entry = {
        let mut sessions = SESSIONS.lock().await;
        let entry = sessions.remove(&session_id);
        if let Some(session) = &entry {
            for (id, link) in &session.copy_links {
                link.retire();
                if let Some(other) = sessions.get_mut(id) {
                    other.copy_links.remove(&session_id);
                }
            }
        }
        entry
    };
    if let Some(entry) = entry {
        if let Some((_, cancel)) = entry.mosh {
            cancel.cancel();
        }
        entry.x11.stop();
        super::agent_ops::close_session(session_id);
        super::paga_code::close_session(session_id);
        super::docker::close_logs_for_session(session_id).await;
        *entry.remote_forwards.write().unwrap() = None;
        if let Some((cancel, mut task)) = entry.forwards {
            let _ = cancel.send(true);
            if tokio::time::timeout(Duration::from_secs(2), &mut task)
                .await
                .is_err()
            {
                task.abort();
                let _ = task.await;
            }
        }
        if let Some(task) = entry.shell_task {
            task.abort();
            let _ = task.await;
        }
        if let Some(reaper) = entry.transfer_sftp_reaper {
            reaper.abort();
        }
        for pooled in entry.transfer_sftp_pool {
            let _ = pooled.transport.session.close_session();
        }
        let _ = entry.recorder.stop().await;
        futures_util::future::join_all(entry.copy_links.values().map(|link| link.wait_closed()))
            .await;
        disconnect_handle(&entry.handle).await;
        if let Some(id) = entry.gateway_id {
            Box::pin(ssh_disconnect(id)).await?;
        }
    }
    Ok(())
}

#[flutter_rust_bridge::frb(ignore)]
pub(crate) async fn ssh_session_is_alive(session_id: u32) -> bool {
    let handle = {
        let guard = SESSIONS.lock().await;
        guard.get(&session_id).map(|entry| entry.handle.clone())
    };
    let Some(handle) = handle else {
        return false;
    };
    let guard = handle.read().await;
    !guard.is_closed()
}

const FORWARD_BUFFER: usize = 64 * 1024;
const MAX_FORWARD_CONNECTIONS: usize = 256;
const FORWARD_OPEN_TIMEOUT: Duration = Duration::from_secs(15);

/// 端口转发方向：Local（`-L`，本机监听 → 远端目标）或 Remote（`-R`，远端监听 → 本地目标）。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ForwardPortDirection {
    Local,
    Remote,
}

/// 监听地址支持仅本机（127.0.0.1）或所有 IPv4 网卡（0.0.0.0）。
#[derive(Clone)]
pub struct ForwardPortSpec {
    pub direction: ForwardPortDirection,
    pub listen_port: u16,
    pub target_host: String,
    pub target_port: u16,
    pub bind_host: String,
}

#[derive(Clone)]
pub struct PortForwardEvent {
    /// ready: 所有端口已监听；connectionRecovered: 失败端口后续建连成功；
    /// connectionError: 单次目标连接建立失败；closed: 隧道结束。
    pub kind: String,
    pub direction: Option<ForwardPortDirection>,
    pub listen_port: Option<u16>,
    pub message: Option<String>,
}

/// 一条专用 SSH 会话上的多端口转发（支持同时配置 `-L` 本地转发与 `-R` 远程转发）。
/// 任一本地 bind 或远端 `tcpip-forward` 失败时不保留部分监听，并通过错误流上报 Dart。
pub async fn ssh_start_port_forwards(
    session_id: u32,
    ports: Vec<ForwardPortSpec>,
    output: StreamSink<PortForwardEvent>,
) {
    let sink = output.clone();
    if let Err(error) =
        start_port_forwards(session_id, ports, move |event| sink.add(event).is_ok()).await
    {
        let _ = output.add_error(error);
    }
}

#[flutter_rust_bridge::frb(ignore)]
pub(crate) async fn start_port_forwards(
    session_id: u32,
    ports: Vec<ForwardPortSpec>,
    emit: impl Fn(PortForwardEvent) -> bool + Send + Sync + 'static,
) -> Result<()> {
    let (local_specs, remote_specs) = validate_forward_specs(ports)?;

    let (handle, remote_forwards_sink) = {
        let mut sessions = SESSIONS.lock().await;
        let entry = sessions
            .get_mut(&session_id)
            .ok_or_else(|| anyhow!("会话已关闭"))?;
        if entry.forwards.is_some() || entry.forwards_starting {
            return Err(anyhow!("端口转发已启动"));
        }
        entry.forwards_starting = true;
        (entry.handle.clone(), entry.remote_forwards.clone())
    };

    let bound_local = match bind_local_forward_ports(local_specs).await {
        Ok(bound) => bound,
        Err(error) => {
            clear_forwards_starting(session_id).await;
            return Err(error);
        }
    };

    let (remote_rx, registered_remote) = if remote_specs.is_empty() {
        (None, Vec::new())
    } else {
        let (tx, rx) = mpsc::channel(MAX_FORWARD_CONNECTIONS);
        *remote_forwards_sink.write().unwrap() = Some(tx);
        match register_remote_forwards(&handle, remote_specs).await {
            Ok(registered) => (Some(rx), registered),
            Err(error) => {
                *remote_forwards_sink.write().unwrap() = None;
                drop(rx);
                drop(bound_local);
                clear_forwards_starting(session_id).await;
                return Err(error);
            }
        }
    };

    let mut sessions = SESSIONS.lock().await;
    let Some(entry) = sessions.get_mut(&session_id) else {
        drop(sessions);
        *remote_forwards_sink.write().unwrap() = None;
        drop(remote_rx);
        cancel_remote_forwards(&handle, &registered_remote).await;
        drop(bound_local);
        return Err(anyhow!("会话已关闭"));
    };
    entry.forwards_starting = false;
    entry.forwards = Some(spawn_port_forwards(
        bound_local,
        registered_remote,
        remote_rx,
        remote_forwards_sink,
        handle,
        emit,
    ));
    Ok(())
}

async fn clear_forwards_starting(session_id: u32) {
    if let Some(entry) = SESSIONS.lock().await.get_mut(&session_id) {
        entry.forwards_starting = false;
    }
}

fn validate_forward_specs(
    ports: Vec<ForwardPortSpec>,
) -> Result<(Vec<ForwardPortSpec>, Vec<ForwardPortSpec>)> {
    if ports.is_empty() {
        return Err(anyhow!("请配置至少一组端口映射"));
    }
    let mut seen_local = HashSet::new();
    let mut seen_remote = HashSet::new();
    let mut local_specs = Vec::new();
    let mut remote_specs = Vec::new();
    for mut port in ports {
        if port.listen_port == 0 || port.target_port == 0 || port.target_host.trim().is_empty() {
            return Err(anyhow!("请填写有效的目标地址和端口（1-65535）"));
        }
        port.target_host = port.target_host.trim().to_owned();
        let bind_host = match port.bind_host.trim() {
            "" | "127.0.0.1" => "127.0.0.1".to_owned(),
            "0.0.0.0" => "0.0.0.0".to_owned(),
            _ => {
                return Err(anyhow!(match port.direction {
                    ForwardPortDirection::Local => "请填写有效的本地监听地址",
                    ForwardPortDirection::Remote => "请填写有效的远端监听地址",
                }))
            }
        };
        port.bind_host = bind_host;
        match port.direction {
            ForwardPortDirection::Local => {
                if !seen_local.insert(port.listen_port) {
                    return Err(anyhow!("本地端口不能重复"));
                }
                local_specs.push(port);
            }
            ForwardPortDirection::Remote => {
                if !seen_remote.insert(port.listen_port) {
                    return Err(anyhow!("远程监听端口不能重复"));
                }
                remote_specs.push(port);
            }
        }
    }
    Ok((local_specs, remote_specs))
}

async fn bind_local_forward_ports(
    ports: Vec<ForwardPortSpec>,
) -> Result<Vec<(TcpListener, ForwardPortSpec)>> {
    let mut bound = Vec::with_capacity(ports.len());
    for port in ports {
        let listener = TcpListener::bind((port.bind_host.as_str(), port.listen_port))
            .await
            .map_err(|_| {
                anyhow!(
                    "无法监听本地端口 {}，请检查端口占用或权限",
                    port.listen_port
                )
            })?;
        bound.push((listener, port));
    }
    Ok(bound)
}

fn remote_bind_error(port: u16, error: russh::Error) -> anyhow::Error {
    match error {
        russh::Error::Disconnect | russh::Error::SendError => anyhow!(SSH_CONNECTION_CLOSED),
        _ => anyhow!(
            "无法在远端监听端口 {port}，请检查远端端口占用或 SSH 服务器的 AllowTcpForwarding 配置"
        ),
    }
}

async fn register_remote_forwards(
    handle: &Arc<RwLock<Handle<PinningHandler>>>,
    remote_specs: Vec<ForwardPortSpec>,
) -> Result<Vec<ForwardPortSpec>> {
    let mut registered = Vec::with_capacity(remote_specs.len());
    for spec in remote_specs {
        let result = tokio::time::timeout(FORWARD_OPEN_TIMEOUT, async {
            let guard = handle.read().await;
            if guard.is_closed() {
                return Err(anyhow!(SSH_CONNECTION_CLOSED));
            }
            guard
                .tcpip_forward(spec.bind_host.clone(), u32::from(spec.listen_port))
                .await
                .map_err(|err| remote_bind_error(spec.listen_port, err))?;
            Ok::<_, anyhow::Error>(())
        })
        .await;
        match result {
            Ok(Ok(())) => registered.push(spec),
            Ok(Err(error)) => {
                cancel_remote_forwards(handle, &registered).await;
                return Err(error);
            }
            Err(_) => {
                cancel_remote_forwards(handle, &registered).await;
                return Err(anyhow!("请求远端监听端口 {} 超时", spec.listen_port));
            }
        }
    }
    Ok(registered)
}

async fn cancel_remote_forwards(
    handle: &Arc<RwLock<Handle<PinningHandler>>>,
    registered: &[ForwardPortSpec],
) {
    if registered.is_empty() {
        return;
    }
    let _ = tokio::time::timeout(SSH_CLEANUP_TIMEOUT, async {
        let guard = handle.read().await;
        if guard.is_closed() {
            return;
        }
        for spec in registered {
            let _ = guard
                .cancel_tcpip_forward(spec.bind_host.clone(), u32::from(spec.listen_port))
                .await;
        }
    })
    .await;
}

fn spawn_port_forwards(
    bound_local: Vec<(TcpListener, ForwardPortSpec)>,
    registered_remote: Vec<ForwardPortSpec>,
    remote_rx: Option<mpsc::Receiver<IncomingRemoteForward>>,
    remote_forwards_sink: RemoteForwardSink,
    handle: Arc<RwLock<Handle<PinningHandler>>>,
    emit: impl Fn(PortForwardEvent) -> bool + Send + Sync + 'static,
) -> (watch::Sender<bool>, JoinHandle<()>) {
    let (cancel, mut cancelled) = watch::channel(false);
    let stop = cancel.clone();
    let emit = Arc::new(emit);
    let slots = Arc::new(Semaphore::new(MAX_FORWARD_CONNECTIONS));
    let task = tokio::spawn(async move {
        let mut listeners = JoinSet::new();
        for (listener, port) in bound_local {
            let handle = handle.clone();
            let emit = emit.clone();
            let cancelled = cancelled.clone();
            let slots = slots.clone();
            listeners.spawn(forward_listener(
                listener, port, handle, cancelled, slots, emit,
            ));
        }
        if let Some(incoming) = remote_rx {
            listeners.spawn(remote_forward_dispatcher(
                incoming,
                registered_remote.clone(),
                cancelled.clone(),
                slots.clone(),
                emit.clone(),
            ));
        }
        if emit(PortForwardEvent {
            kind: "ready".into(),
            direction: None,
            listen_port: None,
            message: None,
        }) {
            let monitor = async {
                let mut tick = tokio::time::interval(Duration::from_millis(250));
                tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
                loop {
                    tick.tick().await;
                    if let Ok(guard) = handle.try_read() {
                        if guard.is_closed() {
                            break;
                        }
                    }
                }
            };
            tokio::select! {
                _ = cancelled.changed() => {},
                _ = listeners.join_next() => {},
                _ = monitor => {},
            }
        }
        *remote_forwards_sink.write().unwrap() = None;
        let _ = stop.send(true);
        while listeners.join_next().await.is_some() {}
        cancel_remote_forwards(&handle, &registered_remote).await;
        emit(PortForwardEvent {
            kind: "closed".into(),
            direction: None,
            listen_port: None,
            message: None,
        });
    });
    (cancel, task)
}

async fn forward_listener(
    listener: TcpListener,
    port: ForwardPortSpec,
    handle: Arc<RwLock<Handle<PinningHandler>>>,
    mut cancelled: watch::Receiver<bool>,
    slots: Arc<Semaphore>,
    emit: Arc<impl Fn(PortForwardEvent) -> bool + Send + Sync + 'static>,
) {
    let mut connections = JoinSet::new();
    let has_error = Arc::new(AtomicBool::new(false));
    while !*cancelled.borrow() {
        tokio::select! {
            _ = cancelled.changed() => break,
            _ = connections.join_next(), if !connections.is_empty() => {},
            accepted = listener.accept() => {
                let (mut socket, peer) = match accepted {
                    Ok(accepted) => accepted,
                    Err(error) if crate::proxy::is_transient_accept_error(&error) => {
                        tokio::select! {
                            biased;
                            _ = cancelled.changed() => break,
                            _ = tokio::time::sleep(crate::proxy::ACCEPT_RETRY_DELAY) => continue,
                        }
                    }
                    Err(_) => break,
                };
                let Ok(permit) = slots.clone().try_acquire_owned() else {
                    has_error.store(true, Ordering::Release);
                    emit(PortForwardEvent {
                        kind: "connectionError".into(),
                        direction: Some(ForwardPortDirection::Local),
                        listen_port: Some(port.listen_port),
                        message: Some("端口转发并发连接数已达上限".into()),
                    });
                    continue;
                };
                let _ = socket.set_nodelay(true);
                let handle = handle.clone();
                let port = port.clone();
                let emit = emit.clone();
                let mut cancelled = cancelled.clone();
                let has_error = has_error.clone();
                connections.spawn(async move {
                    let _permit = permit;
                    let connect = async {
                        let channel = tokio::time::timeout(FORWARD_OPEN_TIMEOUT, async {
                            let guard = handle.read().await;
                            if guard.is_closed() {
                                return Err(anyhow!("网关连接不存在或已关闭"));
                            }
                            guard
                                .channel_open_direct_tcpip(
                                    port.target_host,
                                    u32::from(port.target_port),
                                    peer.ip().to_string(),
                                    u32::from(peer.port()),
                                )
                                .await
                                .map_err(|_| anyhow!("无法通过网关建立隧道，请检查网关转发权限和目标地址"))
                        })
                        .await
                        .map_err(|_| anyhow!("目标端口连接超时"))??;
                        Ok::<_, anyhow::Error>(channel.into_stream())
                    };
                    let mut remote = tokio::select! {
                        biased;
                        _ = cancelled.changed() => return,
                        result = connect => match result {
                            Ok(stream) => {
                                if has_error.swap(false, Ordering::AcqRel) {
                                    emit(PortForwardEvent {
                                        kind: "connectionRecovered".into(),
                                        direction: Some(ForwardPortDirection::Local),
                                        listen_port: Some(port.listen_port),
                                        message: None,
                                    });
                                }
                                stream
                            }
                            Err(error) => {
                                if !*cancelled.borrow() {
                                    has_error.store(true, Ordering::Release);
                                    let detail = error.to_string();
                                    let first_line = detail.lines().next().unwrap_or(&detail).to_owned();
                                    emit(PortForwardEvent {
                                        kind: "connectionError".into(),
                                        direction: Some(ForwardPortDirection::Local),
                                        listen_port: Some(port.listen_port),
                                        message: Some(first_line),
                                    });
                                }
                                return;
                            }
                        },
                    };
                    let relay = async {
                        let _ = tokio::io::copy_bidirectional_with_sizes(
                            &mut socket,
                            &mut remote,
                            FORWARD_BUFFER,
                            FORWARD_BUFFER,
                        )
                        .await;
                    };
                    tokio::select! {
                        biased;
                        _ = cancelled.changed() => {},
                        _ = relay => {},
                    }
                });
            }
        }
    }
    connections.abort_all();
    while connections.join_next().await.is_some() {}
}

struct RemoteForwardRoute {
    spec: ForwardPortSpec,
    has_error: Arc<AtomicBool>,
}

async fn remote_forward_dispatcher(
    mut incoming: mpsc::Receiver<IncomingRemoteForward>,
    registered_remote: Vec<ForwardPortSpec>,
    mut cancelled: watch::Receiver<bool>,
    slots: Arc<Semaphore>,
    emit: Arc<impl Fn(PortForwardEvent) -> bool + Send + Sync + 'static>,
) {
    let routes: HashMap<u16, RemoteForwardRoute> = registered_remote
        .into_iter()
        .map(|spec| {
            (
                spec.listen_port,
                RemoteForwardRoute {
                    spec,
                    has_error: Arc::new(AtomicBool::new(false)),
                },
            )
        })
        .collect();
    let mut connections = JoinSet::new();
    while !*cancelled.borrow() {
        tokio::select! {
            _ = cancelled.changed() => break,
            _ = connections.join_next(), if !connections.is_empty() => {},
            maybe_req = incoming.recv() => {
                let Some(req) = maybe_req else {
                    break;
                };
                let route = u16::try_from(req.connected_port)
                    .ok()
                    .and_then(|port| routes.get(&port))
                    // sshd can override a requested loopback bind (GatewayPorts yes).
                    // Reject external peers before connecting to the local target.
                    .filter(|route| route.spec.bind_host == "0.0.0.0" || req.originator_is_loopback);
                let Some(route) = route else {
                    req.reply
                        .reject(russh::ChannelOpenFailure::AdministrativelyProhibited)
                        .await;
                    continue;
                };
                let spec = route.spec.clone();
                let has_error = route.has_error.clone();
                let Ok(permit) = slots.clone().try_acquire_owned() else {
                    has_error.store(true, Ordering::Release);
                    emit(PortForwardEvent {
                        kind: "connectionError".into(),
                        direction: Some(ForwardPortDirection::Remote),
                        listen_port: Some(spec.listen_port),
                        message: Some("端口转发并发连接数已达上限".into()),
                    });
                    req.reply
                        .reject(russh::ChannelOpenFailure::ResourceShortage)
                        .await;
                    continue;
                };
                let emit = emit.clone();
                let mut cancelled = cancelled.clone();
                connections.spawn(async move {
                    let _permit = permit;
                    let connect = tokio::time::timeout(
                        FORWARD_OPEN_TIMEOUT,
                        tokio::net::TcpStream::connect((spec.target_host.as_str(), spec.target_port)),
                    );
                    let mut local_socket = tokio::select! {
                        biased;
                        _ = cancelled.changed() => {
                            req.reply
                                .reject(russh::ChannelOpenFailure::ConnectFailed)
                                .await;
                            return;
                        }
                        result = connect => match result {
                            Ok(Ok(socket)) => socket,
                            Ok(Err(err)) => {
                                req.reply
                                    .reject(russh::ChannelOpenFailure::ConnectFailed)
                                    .await;
                                if !*cancelled.borrow() {
                                    has_error.store(true, Ordering::Release);
                                    emit(PortForwardEvent {
                                        kind: "connectionError".into(),
                                        direction: Some(ForwardPortDirection::Remote),
                                        listen_port: Some(spec.listen_port),
                                        message: Some(format!(
                                            "无法连接本地目标 {}:{} ({err})",
                                            spec.target_host, spec.target_port
                                        )),
                                    });
                                }
                                return;
                            }
                            Err(_) => {
                                req.reply
                                    .reject(russh::ChannelOpenFailure::ConnectFailed)
                                    .await;
                                if !*cancelled.borrow() {
                                    has_error.store(true, Ordering::Release);
                                    emit(PortForwardEvent {
                                        kind: "connectionError".into(),
                                        direction: Some(ForwardPortDirection::Remote),
                                        listen_port: Some(spec.listen_port),
                                        message: Some("本地目标端口连接超时".into()),
                                    });
                                }
                                return;
                            }
                        },
                    };
                    let _ = local_socket.set_nodelay(true);
                    if has_error.swap(false, Ordering::AcqRel) {
                        emit(PortForwardEvent {
                            kind: "connectionRecovered".into(),
                            direction: Some(ForwardPortDirection::Remote),
                            listen_port: Some(spec.listen_port),
                            message: None,
                        });
                    }
                    req.reply.accept().await;
                    let mut remote_stream = req.channel.into_stream();
                    let relay = async {
                        let _ = tokio::io::copy_bidirectional_with_sizes(
                            &mut local_socket,
                            &mut remote_stream,
                            FORWARD_BUFFER,
                            FORWARD_BUFFER,
                        )
                        .await;
                    };
                    tokio::select! {
                        biased;
                        _ = cancelled.changed() => {},
                        _ = relay => {},
                    }
                });
            }
        }
    }
    connections.abort_all();
    while connections.join_next().await.is_some() {}
}

const SSH_CONNECTION_CLOSED: &str = "SSH连接已断开，请刷新重新连接";

async fn new_sftp_session<T, F: Future<Output = Result<T>>>(
    session_id: u32,
    initialize: impl FnOnce(russh::ChannelStream<client::Msg>) -> F,
) -> Result<T> {
    let handle = {
        let sessions = SESSIONS.lock().await;
        sessions
            .get(&session_id)
            .ok_or_else(|| anyhow!(SSH_CONNECTION_CLOSED))?
            .handle
            .clone()
    };

    let result = async {
        let guard = handle.read().await;
        if guard.is_closed() {
            anyhow::bail!(SSH_CONNECTION_CLOSED);
        }
        let channel = guard.channel_open_session().await?;
        drop(guard);
        channel.request_subsystem(true, "sftp").await?;
        initialize(channel.into_stream()).await
    }
    .await;
    // 连接可能在开通道或初始化子系统期间退出，不能继续把失效句柄当目录错误。
    if result.is_err() && handle.read().await.is_closed() {
        anyhow::bail!(SSH_CONNECTION_CLOSED);
    }
    result
}

async fn open_sftp(session_id: u32) -> Result<SftpSession> {
    new_sftp_session(session_id, |stream| async {
        SftpSession::new_with_config(stream, sftp_client_config())
            .await
            .context("SFTP 子系统初始化失败")
    })
    .await
}

async fn with_metadata_sftp<T, F: Future<Output = Result<T>>>(
    session_id: u32,
    opens_handle: bool,
    operation: impl FnOnce(Arc<SftpSession>) -> F,
) -> Result<T> {
    let (handle, cache) = {
        let sessions = SESSIONS.lock().await;
        let session = sessions
            .get(&session_id)
            .ok_or_else(|| anyhow!(SSH_CONNECTION_CLOSED))?;
        (session.handle.clone(), session.sftp_metadata.clone())
    };
    anyhow::ensure!(!handle.read().await.is_closed(), SSH_CONNECTION_CLOSED);
    let sftp = {
        let mut slot = cache.lock().await;
        if let Some(sftp) = slot.as_ref() {
            Arc::clone(sftp)
        } else {
            let sftp =
                Arc::new(transfer_io(&CancellationToken::new(), open_sftp(session_id)).await?);
            *slot = Some(sftp.clone());
            sftp
        }
    };

    let result = operation(sftp.clone()).await;
    if let Err(error) = &result {
        let ssh_closed = handle.read().await.is_closed();
        // russh-sftp's read_dir does not close a handle when READDIR fails;
        // dropping an unsuccessful text handle also skips local limit accounting.
        if opens_handle || ssh_closed || sftp_channel_failed(error) {
            let mut slot = cache.lock().await;
            if slot
                .as_ref()
                .is_some_and(|cached| Arc::ptr_eq(cached, &sftp))
            {
                // Existing operations can finish on their Arc. The next call opens a new one.
                *slot = None;
            }
        }
        if ssh_closed {
            anyhow::bail!(SSH_CONNECTION_CLOSED);
        }
    }
    result
}

fn sftp_channel_failed(error: &anyhow::Error) -> bool {
    error
        .chain()
        .any(|cause| match cause.downcast_ref::<SftpError>() {
            Some(
                SftpError::Timeout
                | SftpError::IO(_)
                | SftpError::UnexpectedBehavior(_)
                | SftpError::UnexpectedPacket,
            ) => true,
            Some(SftpError::Status(status)) => matches!(
                status.status_code,
                StatusCode::NoConnection | StatusCode::ConnectionLost
            ),
            _ => cause.downcast_ref::<std::io::Error>().is_some_and(|error| {
                use std::io::ErrorKind::*;
                matches!(
                    error.kind(),
                    BrokenPipe | ConnectionAborted | ConnectionReset | NotConnected | TimedOut
                )
            }),
        })
}

/// 列出远程目录，复用会话的 SFTP 元数据通道。
pub async fn sftp_list_dir(session_id: u32, path: String) -> Result<Vec<SftpEntry>> {
    with_metadata_sftp(session_id, true, |sftp| async move {
        let entries = sftp.read_dir(&path).await.context("读取目录失败")?;
        let sftp = &sftp;
        stream::iter(entries)
            .map(|entry| async move {
                let meta = entry.metadata();
                let kind = meta.file_type();
                let name = entry.file_name();
                let is_symlink = kind.is_symlink();
                let symlink_target = if is_symlink && !name.contains('/') {
                    match sftp.read_link(entry.path()).await.context("读取软链接失败") {
                        Ok(target) => Some(target),
                        Err(error) if sftp_channel_failed(&error) => return Err(error),
                        Err(_) => None,
                    }
                } else {
                    None
                };
                Ok(SftpEntry {
                    name,
                    is_dir: kind.is_dir(),
                    size: meta.size.unwrap_or(0),
                    modified_unix: u64::from(meta.mtime.unwrap_or(0)),
                    permissions: meta.permissions.map(|mode| mode & 0o7777),
                    is_symlink,
                    symlink_target,
                })
            })
            .buffered(16)
            .try_collect()
            .await
    })
    .await
}

/// Check a single upload target without following the final symlink. A missing
/// parent must not be mistaken for an available filename.
pub async fn sftp_target_is_dir(session_id: u32, path: String) -> Result<Option<bool>> {
    let (parent, name) = path.rsplit_once('/').unwrap_or((".", &path));
    let parent = if parent.is_empty() { "/" } else { parent };
    let path = path.as_str();
    let result = with_metadata_sftp(session_id, false, |sftp| async move {
        match sftp.symlink_metadata(path).await {
            Ok(attrs) => Ok((true, attrs)),
            Err(SftpError::Status(s)) if s.status_code == StatusCode::NoSuchFile => {
                Ok((false, sftp.metadata(parent).await?))
            }
            Err(error) => Err(error.into()),
        }
    })
    .await;
    match result {
        Ok((exists, attrs)) => {
            let kind = attrs.file_type();
            if kind.is_dir() {
                return Ok(exists.then_some(true));
            }
            if exists && (kind.is_file() || kind.is_symlink()) {
                return Ok(Some(false));
            }
        }
        Err(error) => {
            if !matches!(error.downcast_ref::<SftpError>(), Some(SftpError::Status(s))
                if s.status_code == StatusCode::OpUnsupported)
            {
                return Err(error.context("读取目录失败"));
            }
        }
    }
    // Some servers lack LSTAT or omit the type bits from their attributes.
    Ok(sftp_list_dir(session_id, parent.to_owned())
        .await?
        .into_iter()
        .find(|entry| entry.name == name)
        .map(|entry| entry.is_dir))
}

/// Modify a single remote file or directory. Do not change owner, group,
/// timestamps, or the contents of a directory.
pub async fn sftp_chmod(session_id: u32, path: String, mode: u32) -> Result<()> {
    anyhow::ensure!(!path.is_empty() && mode <= 0o7777, "远程文件权限值无效");
    with_metadata_sftp(session_id, false, |sftp| async move {
        let meta = sftp
            .symlink_metadata(&path)
            .await
            .context("读取远程文件权限失败")?;
        let kind = meta.file_type();
        anyhow::ensure!(
            kind.is_file() || kind.is_dir(),
            "仅可修改普通文件或目录的权限"
        );
        let mut attrs = FileAttributes::empty();
        attrs.permissions = Some((meta.permissions.unwrap_or(0) & !0o7777) | mode);
        sftp.set_metadata(&path, attrs)
            .await
            .context("修改远程文件权限失败")
    })
    .await
}

/// 规范化远程路径（解析 `.`/`..`/符号链接）；用「.」可取得家目录。
pub async fn sftp_canonicalize(session_id: u32, path: String) -> Result<String> {
    with_metadata_sftp(session_id, false, |sftp| async move {
        let result = sftp.canonicalize(&path).await;
        if path == "." && matches!(result, Err(SftpError::Timeout)) {
            return result.context("SFTP 连接探测超时，请重试");
        }
        result.context("解析路径失败")
    })
    .await
}

/// 创建远程目录。
pub async fn sftp_mkdir(session_id: u32, path: String) -> Result<()> {
    with_metadata_sftp(session_id, false, |sftp| async move {
        sftp.create_dir(&path).await.context("创建目录失败")
    })
    .await
}

/// 重命名/移动远程文件或目录。
pub async fn sftp_rename(session_id: u32, from: String, to: String) -> Result<()> {
    with_metadata_sftp(session_id, false, |sftp| async move {
        sftp.rename(&from, &to).await.context("重命名失败")
    })
    .await
}

/// 删除远程文件；[is_dir] 为 true 时递归删除目录。
pub async fn sftp_remove(session_id: u32, path: String, is_dir: bool) -> Result<()> {
    with_metadata_sftp(session_id, is_dir, |sftp| async move {
        if is_dir {
            remove_dir_recursive(&sftp, &path).await
        } else {
            sftp.remove_file(&path).await.context("删除文件失败")
        }
    })
    .await
}

/// 递归删除目录（异步递归需要 Box::pin）。
fn remove_dir_recursive<'a>(
    sftp: &'a SftpSession,
    path: &'a str,
) -> Pin<Box<dyn Future<Output = Result<()>> + Send + 'a>> {
    Box::pin(async move {
        let base = path.trim_end_matches('/');
        let mut files = Vec::new();
        let mut dirs = Vec::new();
        for entry in sftp.read_dir(path).await.context("读取目录失败")? {
            let child = format!("{}/{}", base, entry.file_name());
            if entry.metadata().is_dir() {
                dirs.push(child);
            } else {
                files.push(child);
            }
        }
        stream::iter(files)
            .map(|child| async move {
                sftp.remove_file(&child)
                    .await
                    .with_context(|| format!("删除失败: {child}"))
            })
            .buffer_unordered(16)
            .try_collect::<Vec<()>>()
            .await?;
        stream::iter(dirs)
            .map(|child| async move { remove_dir_recursive(sftp, &child).await })
            .buffer_unordered(4)
            .try_collect::<Vec<()>>()
            .await?;
        sftp.remove_dir(path).await.context("删除目录失败")?;
        Ok(())
    })
}

/// 取消传输并等待文件句柄和缓冲区收尾，才允许重连使用同一目标。
pub async fn sftp_cancel_transfer(transfer_id: u32) -> Result<()> {
    let transfer = TRANSFER_CANCELS.lock().await.get(&transfer_id).cloned();
    if let Some(transfer) = transfer {
        transfer.cancel.cancel();
        transfer.finished.cancelled().await;
    }
    Ok(())
}

/// 下载远程文件到本地，进度经 [progress] 流回 Dart（约每 512KB 一次）。
///
/// 失败或中断保留本地已写入文件，失败以错误结束。
pub async fn sftp_download(
    session_id: u32,
    transfer_id: u32,
    remote_path: String,
    local_path: String,
    resume: bool,
    progress: StreamSink<TransferProgress>,
) {
    let cancel = register_transfer(transfer_id).await;
    let result = async {
        let mut sftp = TransferSftp::acquire(session_id, &cancel).await?;
        let outcome = download_inner(
            &mut sftp,
            &cancel,
            &remote_path,
            &local_path,
            resume,
            &|event| {
                let _ = progress.add(event);
            },
        )
        .await;
        if outcome.is_ok() {
            sftp.release().await;
        } else {
            let _ = sftp.session.close_session();
        }
        outcome
    }
    .await;
    finish_transfer(session_id, transfer_id, progress, result).await;
}

struct PooledTransferSftp {
    transport: TransferSftp,
    idle_since: tokio::time::Instant,
}

fn prune_expired_transfer_sftp(pool: &mut Vec<PooledTransferSftp>) {
    let now = tokio::time::Instant::now();
    pool.retain(|entry| {
        if now.saturating_duration_since(entry.idle_since) >= TRANSFER_SFTP_IDLE_TTL {
            let _ = entry.transport.session.close_session();
            false
        } else {
            true
        }
    });
}

fn spawn_transfer_sftp_reaper(session_id: u32) -> JoinHandle<()> {
    tokio::spawn(async move {
        loop {
            tokio::time::sleep(TRANSFER_SFTP_IDLE_TTL).await;
            let mut sessions = SESSIONS.lock().await;
            let Some(entry) = sessions.get_mut(&session_id) else {
                break;
            };
            prune_expired_transfer_sftp(&mut entry.transfer_sftp_pool);
            if entry.transfer_sftp_pool.is_empty() {
                entry.transfer_sftp_reaper = None;
                break;
            }
        }
    })
}

struct TransferSftp {
    session: RawSftpSession,
    read_len: u32,
    packet_len: u64,
    write_len: u64,
    ssh_session: Option<u32>,
    reused: bool,
}

impl TransferSftp {
    async fn connect(id: u32, cancel: &CancellationToken) -> Result<Self> {
        let mut sftp = transfer_io(cancel, new_sftp_session(id, Self::new)).await?;
        sftp.ssh_session = Some(id);
        Ok(sftp)
    }

    async fn acquire(id: u32, cancel: &CancellationToken) -> Result<Self> {
        anyhow::ensure!(!cancel.is_cancelled(), "传输已取消");
        let cached = {
            let mut sessions = SESSIONS.lock().await;
            let entry = sessions.get_mut(&id).context(SSH_CONNECTION_CLOSED)?;
            prune_expired_transfer_sftp(&mut entry.transfer_sftp_pool);
            entry.transfer_sftp_pool.pop()
        };
        if let Some(pooled) = cached {
            let mut transport = pooled.transport;
            transport.session.set_timeout(TRANSFER_STALL.as_secs());
            transport.reused = true;
            return Ok(transport);
        }
        Self::connect(id, cancel).await
    }

    async fn release(mut self) {
        let Some(id) = self.ssh_session else {
            let _ = self.session.close_session();
            return;
        };
        self.reused = false;
        self.session.set_timeout(TRANSFER_STALL.as_secs());
        let mut sessions = SESSIONS.lock().await;
        if let Some(entry) = sessions.get_mut(&id) {
            prune_expired_transfer_sftp(&mut entry.transfer_sftp_pool);
            if entry.transfer_sftp_pool.len() < TRANSFER_SFTP_POOL_MAX {
                entry.transfer_sftp_pool.push(PooledTransferSftp {
                    transport: self,
                    idle_since: tokio::time::Instant::now(),
                });
                if entry
                    .transfer_sftp_reaper
                    .as_ref()
                    .is_none_or(JoinHandle::is_finished)
                {
                    entry.transfer_sftp_reaper = Some(spawn_transfer_sftp_reaper(id));
                }
                return;
            }
        }
        let _ = self.session.close_session();
    }

    async fn new(
        stream: impl tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
    ) -> Result<Self> {
        // A transfer waits up to 30 s for progress. Do not let the SFTP
        // library's 10 s default cut short the very same pending request.
        let config = SftpConfig {
            request_timeout_secs: TRANSFER_STALL.as_secs(),
            ..sftp_client_config()
        };
        let mut packet_len = u64::from(config.max_packet_len);
        let mut read_len = u64::from(SFTP_DEFAULT_READ_LEN);
        let mut write_len = TRANSFER_CHUNK as u64;
        let mut max_chunk = TRANSFER_CHUNK as u64;
        let mut session = RawSftpSession::new_with_config(stream, config);
        let version = session.init().await.context("SFTP 子系统初始化失败")?;
        if version
            .extensions
            .get(russh_sftp::extensions::LIMITS)
            .is_some_and(|version| version == "1")
        {
            let limits =
                SftpLimits::from(session.limits().await.context("无法读取 SFTP 子系统限制")?);
            max_chunk = TRANSFER_MAX_ADVERTISED_CHUNK;
            packet_len = packet_len.min(limits.packet_len.unwrap_or(packet_len));
            read_len = limits.read_len.unwrap_or(read_len);
            write_len = limits
                .write_len
                .unwrap_or(TRANSFER_CHUNK as u64)
                .min(max_chunk);
            session.set_limits(limits);
        }
        // A DATA packet has a type, request id and a length field before its bytes.
        anyhow::ensure!(packet_len > 9 && read_len > 0, "SFTP 子系统数据包限制过小");
        let read_len = read_len.min(packet_len - 9).min(max_chunk) as u32;
        Ok(Self {
            session,
            read_len,
            packet_len,
            write_len,
            ssh_session: None,
            reused: false,
        })
    }

    async fn read(&self, handle: &SftpHandle, offset: u64, len: u32) -> Result<Vec<u8>> {
        match self.session.read(handle, offset, len).await {
            Ok(data) => {
                anyhow::ensure!(data.data.len() <= len as usize, "SFTP 读取响应超出请求长度");
                Ok(data.data)
            }
            Err(SftpError::Status(status)) if status.status_code == StatusCode::Eof => {
                Ok(Vec::new())
            }
            Err(error) => Err(error.into()),
        }
    }

    // A short read is progress. Each follow-up request gets its own stall
    // deadline while keeping the original offset and total block length.
    async fn finish_block(
        &self,
        cancel: &CancellationToken,
        handle: &SftpHandle,
        offset: u64,
        len: u32,
        mut data: Vec<u8>,
    ) -> Result<Vec<u8>> {
        while data.len() < len as usize {
            anyhow::ensure!(!data.is_empty(), "远程文件已变化，下载未完成");
            let filled = data.len();
            let more = transfer_io(
                cancel,
                self.read(handle, offset + filled as u64, len - filled as u32),
            )
            .await?;
            anyhow::ensure!(!more.is_empty(), "远程文件已变化，下载未完成");
            data.extend_from_slice(&more);
        }
        Ok(data)
    }

    #[cfg(test)]
    fn read_range<'a>(
        &'a self,
        cancel: &'a CancellationToken,
        handle: &'a SftpHandle,
        start: u64,
        end: u64,
        window: usize,
    ) -> impl futures_util::Stream<Item = Result<Vec<u8>>> + 'a {
        stream::iter((start..end).step_by(self.read_len as usize))
            .map(move |offset| async move {
                let len = (end - offset).min(u64::from(self.read_len)) as u32;
                let data = transfer_io(cancel, self.read(handle, offset, len)).await?;
                self.finish_block(cancel, handle, offset, len, data).await
            })
            .buffered(window)
    }
}

async fn open_download_once(
    session: &RawSftpSession,
    remote_path: &str,
    cancel: &CancellationToken,
) -> Result<(FileAttributes, SftpHandle)> {
    let (meta_res, open_res) = tokio::join!(
        transfer_io(cancel, session.stat(remote_path)),
        transfer_io(
            cancel,
            session.open(remote_path, OpenFlags::READ, FileAttributes::empty()),
        ),
    );
    match (meta_res, open_res) {
        (Ok(meta), Ok(opened)) => Ok((meta.attrs, opened.handle)),
        (Err(error), Ok(opened)) => {
            if !sftp_channel_failed(&error) {
                transfer_cleanup(session.close(&opened.handle)).await;
            }
            Err(error).context("读取远程文件信息失败")
        }
        (Ok(_), Err(error)) => Err(error).context("打开远程文件失败"),
        (Err(error), Err(_)) => Err(error).context("读取远程文件信息失败"),
    }
}

async fn open_download_retry_reused(
    sftp: &mut TransferSftp,
    remote_path: &str,
    queue_deadline: u64,
    cancel: &CancellationToken,
) -> Result<(FileAttributes, SftpHandle)> {
    let first = open_download_once(&sftp.session, remote_path, cancel).await;
    match first {
        Ok(pair) => Ok(pair),
        Err(error) if sftp.reused && !cancel.is_cancelled() && sftp_channel_failed(&error) => {
            let Some(id) = sftp.ssh_session else {
                return Err(error);
            };
            let _ = sftp.session.close_session();
            *sftp = TransferSftp::connect(id, cancel).await?;
            sftp.session.set_timeout(queue_deadline);
            open_download_once(&sftp.session, remote_path, cancel).await
        }
        Err(error) => Err(error),
    }
}

async fn open_upload_once(
    session: &RawSftpSession,
    remote_path: &str,
    resume: bool,
    cancel: &CancellationToken,
) -> Result<SftpHandle> {
    let open = |flags| session.open(remote_path, flags, FileAttributes::empty());
    if resume {
        match transfer_io(cancel, open(OpenFlags::READ | OpenFlags::WRITE)).await {
            Ok(file) => Ok(file.handle),
            Err(error) if is_missing_remote_file(&error) => transfer_io(
                cancel,
                open(OpenFlags::READ | OpenFlags::WRITE | OpenFlags::CREATE | OpenFlags::EXCLUDE),
            )
            .await
            .map(|file| file.handle)
            .context("创建远程文件失败"),
            Err(error) => Err(error).context("打开远程文件失败"),
        }
    } else {
        transfer_io(
            cancel,
            open(OpenFlags::WRITE | OpenFlags::CREATE | OpenFlags::TRUNCATE),
        )
        .await
        .map(|file| file.handle)
        .context("创建远程文件失败")
    }
}

async fn open_upload_retry_reused(
    sftp: &mut TransferSftp,
    remote_path: &str,
    resume: bool,
    queue_deadline: u64,
    cancel: &CancellationToken,
) -> Result<SftpHandle> {
    let first = open_upload_once(&sftp.session, remote_path, resume, cancel).await;
    match first {
        Ok(handle) => Ok(handle),
        Err(error) if sftp.reused && !cancel.is_cancelled() && sftp_channel_failed(&error) => {
            let Some(id) = sftp.ssh_session else {
                return Err(error);
            };
            let _ = sftp.session.close_session();
            *sftp = TransferSftp::connect(id, cancel).await?;
            sftp.session.set_timeout(queue_deadline);
            open_upload_once(&sftp.session, remote_path, resume, cancel).await
        }
        Err(error) => Err(error),
    }
}

#[cfg(test)]
async fn transfer_download(
    sftp: &TransferSftp,
    cancel: &CancellationToken,
    remote_path: &str,
    local_path: &str,
    resume: bool,
    progress: &(impl Fn(TransferProgress) + Sync),
) -> Result<()> {
    let queue_deadline = TRANSFER_STALL
        .as_secs()
        .saturating_mul(sftp_copy::relay::MAX_WINDOW as u64);
    sftp.session.set_timeout(queue_deadline);
    let result = async {
        let (meta_res, open_res) = tokio::join!(
            transfer_io(cancel, sftp.session.stat(remote_path)),
            transfer_io(
                cancel,
                sftp.session
                    .open(remote_path, OpenFlags::READ, FileAttributes::empty()),
            ),
        );
        let (meta, remote) = match (meta_res, open_res) {
            (Ok(meta), Ok(opened)) => (meta.attrs, opened.handle),
            (Err(error), Ok(opened)) => {
                transfer_cleanup(sftp.session.close(&opened.handle)).await;
                return Err(error).context("读取远程文件信息失败");
            }
            (Ok(_), Err(error)) => return Err(error).context("打开远程文件失败"),
            (Err(error), Err(_)) => return Err(error).context("读取远程文件信息失败"),
        };
        download_body(
            sftp,
            cancel,
            remote_path,
            local_path,
            resume,
            meta,
            remote,
            progress,
        )
        .await
    }
    .await;
    let _ = sftp.session.close_session();
    result
}

async fn download_inner(
    sftp: &mut TransferSftp,
    cancel: &CancellationToken,
    remote_path: &str,
    local_path: &str,
    resume: bool,
    progress: &(impl Fn(TransferProgress) + Sync),
) -> Result<()> {
    let queue_deadline = TRANSFER_STALL
        .as_secs()
        .saturating_mul(sftp_copy::relay::MAX_WINDOW as u64);
    sftp.session.set_timeout(queue_deadline);
    let (meta, remote) =
        open_download_retry_reused(sftp, remote_path, queue_deadline, cancel).await?;
    download_body(
        sftp,
        cancel,
        remote_path,
        local_path,
        resume,
        meta,
        remote,
        progress,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn download_body(
    sftp: &TransferSftp,
    cancel: &CancellationToken,
    remote_path: &str,
    local_path: &str,
    resume: bool,
    meta: FileAttributes,
    remote: SftpHandle,
    progress: &(impl Fn(TransferProgress) + Sync),
) -> Result<()> {
    let total = meta.size.unwrap_or(0);
    let mut local = if resume {
        match tokio::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(local_path)
            .await
        {
            Ok(file) => file,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                tokio::fs::OpenOptions::new()
                    .read(true)
                    .write(true)
                    .create_new(true)
                    .open(local_path)
                    .await
                    .context("创建本地文件失败")?
            }
            Err(error) => return Err(error).context("打开本地文件失败"),
        }
    } else {
        tokio::fs::File::create(local_path)
            .await
            .context("创建本地文件失败")?
    };

    let mut transferred = if resume {
        let before = local.metadata().await.context("读取本地文件信息失败")?;
        let offset = before.len();
        if meta.size.is_some_and(|size| offset > size) {
            return Err(resume_mismatch());
        }
        ResumeCheck::new(sftp, cancel, &remote, remote_path, &meta, progress)
            .verify(&mut local, offset)
            .await?;
        let after = local.metadata().await.context("读取本地文件信息失败")?;
        let source = transfer_io(cancel, sftp.session.stat(remote_path))
            .await
            .context("读取远程文件信息失败")?
            .attrs;
        if local_changed(&before, &after) || remote_changed(&meta, &source) {
            return Err(anyhow!("续传期间文件已变化，请重新发起传输"));
        }
        progress(TransferProgress {
            route: None,
            transferred: offset,
            total,
            verifying: false,
            completed: false,
        });
        offset
    } else {
        0
    };

    let start = transferred;
    let remote_ref = &remote;
    let mut local = BufWriter::with_capacity(TRANSFER_FILE_BUFFER, local);
    let transfer_result: Result<()> = match meta.size {
        Some(end) => {
            let pipe_blocks = (sftp_copy::relay::PIPE_BYTES / (sftp.read_len as usize).max(1))
                .clamp(
                    sftp_copy::relay::MIN_PIPE_BLOCKS,
                    sftp_copy::relay::MAX_PIPE_BLOCKS,
                );
            let (tx, mut rx) = mpsc::channel(pipe_blocks);
            let read_task = async {
                let tx = tx;
                let mut window = sftp_copy::relay::Window::new(sftp.read_len as usize);
                let mut next_offset = start;
                loop {
                    while next_offset < end && !window.full() {
                        anyhow::ensure!(!cancel.is_cancelled(), "传输已取消");
                        let len = (end - next_offset).min(u64::from(sftp.read_len)) as u32;
                        let req_offset = next_offset;
                        window
                            .submit(async move {
                                Ok((
                                    req_offset,
                                    len,
                                    sftp.read(remote_ref, req_offset, len).await?,
                                ))
                            })
                            .await;
                        next_offset += u64::from(len);
                    }
                    if window.is_empty() {
                        break;
                    }
                    let (req_offset, len, data) =
                        window.next(cancel).await.context("读取远程文件失败")?;
                    while next_offset < end && !window.full() {
                        anyhow::ensure!(!cancel.is_cancelled(), "传输已取消");
                        let len = (end - next_offset).min(u64::from(sftp.read_len)) as u32;
                        let req_offset = next_offset;
                        window
                            .submit(async move {
                                Ok((
                                    req_offset,
                                    len,
                                    sftp.read(remote_ref, req_offset, len).await?,
                                ))
                            })
                            .await;
                        next_offset += u64::from(len);
                    }
                    let bytes = sftp
                        .finish_block(cancel, remote_ref, req_offset, len, data)
                        .await
                        .context("读取远程文件失败")?;
                    if tx.send(bytes).await.is_err() {
                        break;
                    }
                }
                drop(tx);
                Ok::<_, anyhow::Error>(())
            };
            let write_task = async {
                let mut last_emit = start;
                let mut last_emit_at = tokio::time::Instant::now();
                while let Some(bytes) = rx.recv().await {
                    if cancel.is_cancelled() {
                        drop(rx);
                        return Err(anyhow!("传输已取消"));
                    }
                    local.write_all(&bytes).await.context("写入本地文件失败")?;
                    transferred += bytes.len() as u64;
                    if last_emit_at.elapsed() >= PROGRESS_EMIT_INTERVAL
                        || (last_emit == start && transferred - last_emit >= PROGRESS_EMIT_EVERY)
                    {
                        last_emit = transferred;
                        last_emit_at = tokio::time::Instant::now();
                        progress(TransferProgress {
                            route: None,
                            transferred,
                            total,
                            verifying: false,
                            completed: false,
                        });
                    }
                }
                Ok::<_, anyhow::Error>(())
            };
            let (read_res, write_res) = tokio::join!(read_task, write_task);
            read_res.and(write_res)
        }
        None => {
            let mut last_emit = start;
            let mut last_emit_at = tokio::time::Instant::now();
            loop {
                if cancel.is_cancelled() {
                    break Err(anyhow!("传输已取消"));
                }
                let bytes = transfer_io(cancel, sftp.read(remote_ref, transferred, sftp.read_len))
                    .await
                    .context("读取远程文件失败")?;
                if bytes.is_empty() {
                    break Ok(());
                }
                local.write_all(&bytes).await.context("写入本地文件失败")?;
                transferred += bytes.len() as u64;
                if last_emit_at.elapsed() >= PROGRESS_EMIT_INTERVAL
                    || (last_emit == start && transferred - last_emit >= PROGRESS_EMIT_EVERY)
                {
                    last_emit = transferred;
                    last_emit_at = tokio::time::Instant::now();
                    progress(TransferProgress {
                        route: None,
                        transferred,
                        total,
                        verifying: false,
                        completed: false,
                    });
                }
            }
        }
    };
    // Preserve the buffered prefix even when a remote read fails or the
    // transfer is canceled. A retry uses the actual file length.
    let flush_result = local.flush().await.context("写入本地文件失败");
    transfer_result?;
    flush_result?;
    let (stat_res, close_res) = tokio::join!(
        transfer_io(cancel, sftp.session.stat(remote_path)),
        transfer_io(cancel, sftp.session.close(remote_ref)),
    );
    let source_after = stat_res.context("读取远程文件信息失败")?.attrs;
    if (meta.size.is_some() && transferred != total) || remote_changed(&meta, &source_after) {
        return Err(anyhow!("远程文件已变化，下载未完成"));
    }
    close_res.context("关闭远程文件失败")?;
    progress(TransferProgress {
        route: None,
        transferred,
        total,
        verifying: false,
        completed: true,
    });
    Ok(())
}

/// 上传本地文件到远程路径，进度经 [progress] 流回 Dart。
///
/// 失败或中断保留远端已写入文件，失败以错误结束。
pub async fn sftp_upload(
    session_id: u32,
    transfer_id: u32,
    local_path: String,
    remote_path: String,
    resume: bool,
    progress: StreamSink<TransferProgress>,
) {
    let cancel = register_transfer(transfer_id).await;
    let result = async {
        SESSIONS
            .lock()
            .await
            .get(&session_id)
            .context(SSH_CONNECTION_CLOSED)?
            .check_write_target(&remote_path)?;
        let mut sftp = TransferSftp::acquire(session_id, &cancel).await?;
        let outcome = upload_inner(
            &mut sftp,
            &cancel,
            &local_path,
            &remote_path,
            resume,
            &|event| {
                let _ = progress.add(event);
            },
        )
        .await;
        if outcome.is_ok() {
            sftp.release().await;
        } else {
            let _ = sftp.session.close_session();
        }
        outcome
    }
    .await;
    finish_transfer(session_id, transfer_id, progress, result).await;
}

#[cfg(test)]
async fn transfer_upload(
    sftp: &TransferSftp,
    cancel: &CancellationToken,
    local_path: &str,
    remote_path: &str,
    resume: bool,
    progress: &(impl Fn(TransferProgress) + Sync),
) -> Result<()> {
    let queue_deadline = TRANSFER_STALL
        .as_secs()
        .saturating_mul(sftp_copy::relay::MAX_WINDOW as u64);
    sftp.session.set_timeout(queue_deadline);
    let result = async {
        let local = tokio::fs::File::open(local_path)
            .await
            .context("打开本地文件失败")?;
        let source_before = local.metadata().await.context("读取本地文件信息失败")?;
        let open = |flags| {
            sftp.session
                .open(remote_path, flags, FileAttributes::empty())
        };
        let remote = if resume {
            match transfer_io(cancel, open(OpenFlags::READ | OpenFlags::WRITE)).await {
                Ok(file) => file,
                Err(error) if is_missing_remote_file(&error) => transfer_io(
                    cancel,
                    open(
                        OpenFlags::READ | OpenFlags::WRITE | OpenFlags::CREATE | OpenFlags::EXCLUDE,
                    ),
                )
                .await
                .context("创建远程文件失败")?,
                Err(error) => return Err(error).context("打开远程文件失败"),
            }
        } else {
            transfer_io(
                cancel,
                open(OpenFlags::WRITE | OpenFlags::CREATE | OpenFlags::TRUNCATE),
            )
            .await
            .context("创建远程文件失败")?
        }
        .handle;
        upload_body(
            sftp,
            cancel,
            remote_path,
            local,
            source_before,
            remote,
            resume,
            progress,
        )
        .await
    }
    .await;
    // 包括断线重连触发的取消：只释放资源，不删除已写入的目标文件。
    let _ = sftp.session.close_session();
    result
}

async fn upload_inner(
    sftp: &mut TransferSftp,
    cancel: &CancellationToken,
    local_path: &str,
    remote_path: &str,
    resume: bool,
    progress: &(impl Fn(TransferProgress) + Sync),
) -> Result<()> {
    let queue_deadline = TRANSFER_STALL
        .as_secs()
        .saturating_mul(sftp_copy::relay::MAX_WINDOW as u64);
    sftp.session.set_timeout(queue_deadline);
    let local = tokio::fs::File::open(local_path)
        .await
        .context("打开本地文件失败")?;
    let source_before = local.metadata().await.context("读取本地文件信息失败")?;
    let remote =
        open_upload_retry_reused(sftp, remote_path, resume, queue_deadline, cancel).await?;
    upload_body(
        sftp,
        cancel,
        remote_path,
        local,
        source_before,
        remote,
        resume,
        progress,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn upload_body(
    sftp: &TransferSftp,
    cancel: &CancellationToken,
    remote_path: &str,
    mut local: tokio::fs::File,
    source_before: std::fs::Metadata,
    remote: SftpHandle,
    resume: bool,
    progress: &(impl Fn(TransferProgress) + Sync),
) -> Result<()> {
    let total = source_before.len();
    let start = if resume {
        let target_before = transfer_io(cancel, sftp.session.stat(remote_path))
            .await
            .context("读取远程文件信息失败")?
            .attrs;
        let offset = target_before
            .size
            .ok_or_else(|| anyhow!("无法确认续传文件大小，请重新发起传输"))?;
        if offset > total {
            return Err(resume_mismatch());
        }
        ResumeCheck::new(sftp, cancel, &remote, remote_path, &target_before, progress)
            .verify(&mut local, offset)
            .await?;
        let source_after = local.metadata().await.context("读取本地文件信息失败")?;
        let target_after = transfer_io(cancel, sftp.session.stat(remote_path))
            .await
            .context("读取远程文件信息失败")?
            .attrs;
        if local_changed(&source_before, &source_after)
            || remote_changed(&target_before, &target_after)
        {
            return Err(anyhow!("续传期间文件已变化，请重新发起传输"));
        }
        progress(TransferProgress {
            route: None,
            transferred: offset,
            total,
            verifying: false,
            completed: false,
        });
        offset
    } else {
        0
    };

    // Raw WRITE includes the packet length, type, request id, handle, offset and data length.
    let chunk = sftp.write_len.min(
        sftp.packet_len
            .saturating_sub(25 + remote.as_bytes().len() as u64),
    ) as usize;
    anyhow::ensure!(chunk > 0, "SFTP 子系统数据包限制过小");
    let pipe_blocks = (sftp_copy::relay::PIPE_BYTES / chunk.max(1)).clamp(
        sftp_copy::relay::MIN_PIPE_BLOCKS,
        sftp_copy::relay::MAX_PIPE_BLOCKS,
    );
    let (tx, mut rx) = mpsc::channel::<Vec<u8>>(pipe_blocks);
    let mut reader = BufReader::with_capacity(TRANSFER_FILE_BUFFER, local);
    let read_file = async {
        let tx = tx;
        loop {
            if cancel.is_cancelled() {
                return Err(anyhow!("传输已取消"));
            }
            // Assemble full `chunk`-sized blocks so BufReader remainder never emits runt WRITEs.
            let mut buf = vec![0u8; chunk];
            let mut filled = 0usize;
            while filled < chunk {
                if cancel.is_cancelled() {
                    return Err(anyhow!("传输已取消"));
                }
                let n = reader
                    .read(&mut buf[filled..])
                    .await
                    .context("读取本地文件失败")?;
                if n == 0 {
                    break;
                }
                filled += n;
            }
            if filled == 0 {
                break;
            }
            buf.truncate(filled);
            if tx.send(buf).await.is_err() {
                break;
            }
        }
        drop(tx);
        Ok::<_, anyhow::Error>(reader.into_inner())
    };
    let mut writes = sftp_copy::relay::WriteWindow::new(chunk);
    let write_remote = async {
        let mut sent = start;
        let mut last_emit = start;
        let mut last_emit_at = tokio::time::Instant::now();
        let mut eof = false;
        let mut block = Vec::<u8>::new();
        let mut pos = 0usize;
        while !eof || pos < block.len() || !writes.is_empty() {
            anyhow::ensure!(!cancel.is_cancelled(), "传输已取消");
            while writes
                .try_next()
                .await
                .context("写入远程文件失败")?
                .is_some()
            {}
            while !writes.full() {
                while pos >= block.len() {
                    match rx.try_recv() {
                        Ok(data) => {
                            block = data;
                            pos = 0;
                        }
                        Err(mpsc::error::TryRecvError::Empty) => break,
                        Err(mpsc::error::TryRecvError::Disconnected) => {
                            eof = true;
                            break;
                        }
                    }
                }
                if pos >= block.len() {
                    break;
                }
                anyhow::ensure!(!cancel.is_cancelled(), "传输已取消");
                let take = (block.len() - pos).min(chunk);
                let end = sent + take as u64;
                let ack = sftp
                    .session
                    .write_nowait(remote.as_bytes(), sent, &block[pos..pos + take])
                    .context("写入远程文件失败")?;
                writes.submit(ack, end);
                sent = end;
                pos += take;
                if sent > last_emit
                    && (last_emit_at.elapsed() >= PROGRESS_EMIT_INTERVAL
                        || (last_emit == start && sent - last_emit >= PROGRESS_EMIT_EVERY))
                {
                    last_emit = sent;
                    last_emit_at = tokio::time::Instant::now();
                    progress(TransferProgress {
                        route: None,
                        transferred: sent,
                        total,
                        verifying: false,
                        completed: false,
                    });
                }
            }
            if eof && pos >= block.len() && writes.is_empty() {
                break;
            }
            if pos >= block.len() && !eof && !writes.full() {
                if writes.is_empty() {
                    match rx.recv().await {
                        Some(data) => {
                            block = data;
                            pos = 0;
                        }
                        None => eof = true,
                    }
                } else {
                    tokio::select! {
                        ack = writes.next(cancel) => {
                            ack.context("写入远程文件失败")?;
                        }
                        data = rx.recv() => {
                            match data {
                                Some(data) => {
                                    block = data;
                                    pos = 0;
                                }
                                None => eof = true,
                            }
                        }
                    }
                }
            } else if !writes.is_empty() {
                writes.next(cancel).await.context("写入远程文件失败")?;
            }
        }
        Ok::<_, anyhow::Error>(sent)
    };
    let joined = tokio::try_join!(read_file, write_remote);
    let (local, transferred) = match joined {
        Ok(pair) => pair,
        Err(error) => {
            // Do not let a retry race outstanding writes, including a cancelled ACK wait.
            writes
                .drain_cleanup_then(async {
                    let _ = sftp.session.close(&remote).await;
                })
                .await;
            return Err(error);
        }
    };
    transfer_io(cancel, sftp.session.close(&remote))
        .await
        .context("关闭远程文件失败")?;
    let source_after = local.metadata().await.context("读取本地文件信息失败")?;
    if transferred != total || local_changed(&source_before, &source_after) {
        return Err(anyhow!("本地文件已变化，上传未完成"));
    }
    progress(TransferProgress {
        route: None,
        transferred,
        total,
        verifying: false,
        completed: true,
    });
    Ok(())
}

fn resume_mismatch() -> anyhow::Error {
    anyhow!("续传文件与源文件不一致，请重新发起传输并确认覆盖")
}

async fn sftp_transfer_error(session_id: u32, error: anyhow::Error) -> anyhow::Error {
    if error.to_string() == SSH_CONNECTION_CLOSED {
        return error;
    }
    if error.is::<TransferTimeout>() || sftp_channel_failed(&error) {
        return error.context(SSH_CONNECTION_CLOSED);
    }
    if !ssh_session_is_alive(session_id).await {
        return error.context(SSH_CONNECTION_CLOSED);
    }
    error
}

fn local_changed(before: &std::fs::Metadata, after: &std::fs::Metadata) -> bool {
    before.len() != after.len() || before.modified().ok() != after.modified().ok()
}

fn remote_changed(before: &FileAttributes, after: &FileAttributes) -> bool {
    before.size != after.size || before.mtime != after.mtime
}

fn is_missing_remote_file(error: &anyhow::Error) -> bool {
    matches!(
        error.downcast_ref::<russh_sftp::client::error::Error>(),
        Some(russh_sftp::client::error::Error::Status(status))
            if status.status_code == StatusCode::NoSuchFile
    )
}

#[path = "sftp_auth.rs"]
mod sftp_auth;

#[path = "sftp_copy.rs"]
mod sftp_copy;

/// 仅供用户明确授权的这次复制。owner_id 标识密码所属的已验证会话。
pub struct SftpCopyPassword {
    pub owner_id: u32,
    pub password: String,
}

/// 两栏就绪后建立一条可双向使用的原生 SFTP 连接。只有手动重新检测才刷新已失败的路径。
pub async fn sftp_prepare_copy(
    source_id: u32,
    destination_id: u32,
    observer_id: u32,
    refresh: bool,
    updates: StreamSink<Option<SftpCopyRoute>>,
) {
    let cancel = register_transfer(observer_id).await;
    // Acknowledge registration even when login takes a long time. Cancelling
    // this observer never cancels a file job that is using the same client.
    if updates.add(None).is_ok() {
        let result = sftp_copy::Link::watch(source_id, destination_id, refresh, cancel, |route| {
            updates.add(Some(route)).is_ok()
        })
        .await;
        if let Err(error) = result {
            let _ = updates.add_error(error);
        }
    }
    drop(updates);
    unregister_transfer(observer_id).await;
}

/// 两个已登录的 SSH 服务之间复制。只把任务和进度传到界面。
#[allow(clippy::too_many_arguments)]
pub async fn sftp_copy_between(
    source_id: u32,
    destination_id: u32,
    transfer_id: u32,
    source_path: String,
    destination_path: String,
    resume: bool,
    relay_only: bool,
    authorization: Option<SftpCopyPassword>,
    progress: StreamSink<TransferProgress>,
) {
    let password = authorization.map(|p| (p.owner_id, zeroize::Zeroizing::new(p.password)));
    let cancel = register_transfer(transfer_id).await;
    let report = |event| {
        if progress.add(event).is_err() {
            cancel.cancel();
        }
    };
    // FRB schedules stream setup and cancellation independently. Acknowledge
    // registration before any I/O so an immediate cancel cannot miss this ID.
    report(TransferProgress {
        route: None,
        transferred: 0,
        total: 0,
        verifying: false,
        completed: false,
    });
    let result = sftp_copy::copy_between(
        (source_id, &source_path),
        (destination_id, &destination_path),
        resume,
        relay_only,
        password,
        &cancel,
        &report,
    )
    .await;
    if let Err(error) = result {
        let _ = progress.add_error(sftp_copy::copy_error(source_id, destination_id, error).await);
    }
    drop(progress);
    unregister_transfer(transfer_id).await;
}

#[path = "sftp_resume.rs"]
mod sftp_resume;
use sftp_resume::ResumeCheck;

async fn register_transfer(transfer_id: u32) -> CancellationToken {
    let flag = CancellationToken::new();
    TRANSFER_CANCELS.lock().await.insert(
        transfer_id,
        TransferCancellation {
            cancel: flag.clone(),
            finished: CancellationToken::new(),
        },
    );
    flag
}

async fn finish_transfer(
    session_id: u32,
    transfer_id: u32,
    progress: StreamSink<TransferProgress>,
    result: Result<()>,
) {
    // FRB 的调用 Result 与进度流是两条通道，错误必须发到进度流。
    if let Err(error) = result {
        let _ = progress.add_error(sftp_transfer_error(session_id, error).await);
    }
    // StreamSink 析构时发送关闭消息，必须在唤醒取消方、释放 Dart 接收端之前完成。
    drop(progress);
    unregister_transfer(transfer_id).await;
}

async fn unregister_transfer(transfer_id: u32) {
    if let Some(transfer) = TRANSFER_CANCELS.lock().await.remove(&transfer_id) {
        transfer.finished.cancel();
    }
}

async fn shell_tx(session_id: u32) -> Result<mpsc::Sender<ShellCmd>> {
    SESSIONS
        .lock()
        .await
        .get(&session_id)
        .and_then(|e| e.shell_tx.clone())
        .ok_or_else(|| anyhow!("终端未启动或会话不存在: {session_id}"))
}

#[cfg(test)]
pub(crate) fn test_server_config(key: PrivateKey) -> russh::server::Config {
    let mut config = russh::server::Config::default();
    config.keys.push(key);
    config
}

#[cfg(test)]
#[path = "sftp_transfer_tests.rs"]
mod transfer_tests;

#[cfg(test)]
#[path = "ssh_x11_tests.rs"]
mod ssh_x11_tests;

#[cfg(test)]
pub(super) mod tests {
    use super::*;
    use russh::client::Handler as _;
    use russh::keys::ssh_key::private::{Ed25519Keypair, KeypairData};
    use russh::keys::ssh_key::{Algorithm, Cipher, Kdf, LineEnding};
    use russh::keys::{encode_pkcs8_pem, encode_pkcs8_pem_encrypted};
    use russh::server;
    use std::sync::atomic::AtomicBool;

    #[tokio::test(start_paused = true)]
    async fn frame_pacer_requires_matching_ack_and_preserves_minimum_interval() {
        let acks = Arc::new(FrameAcks::default());
        let mut pacer = FramePacer::new(acks.clone());
        let started = tokio::time::Instant::now();
        // 空闲后的首帧（如按键回显）立即发出。
        pacer.due().await;
        assert_eq!(started.elapsed(), Duration::ZERO);

        // 同步更新未结束、没有帧可发时只按最短间隔重试，不进入等待 ack。
        pacer.attempted();
        pacer.due().await;
        assert_eq!(started.elapsed(), FRAME_INTERVAL);

        // 即使等待很久也不放行；错误序号不能解除背压。
        pacer.attempted();
        let first = pacer.begin_frame();
        assert!(tokio::time::timeout(Duration::from_secs(5), pacer.due())
            .await
            .is_err());
        acks.ack(first + 1);
        assert!(tokio::time::timeout(Duration::from_secs(1), pacer.due())
            .await
            .is_err());
        acks.ack(first);
        let released = tokio::time::Instant::now();
        pacer.due().await;
        assert_eq!(released.elapsed(), Duration::ZERO);

        // 重复旧 ack 不会误放行下一帧；快速 ack 仍保留最短间隔。
        pacer.attempted();
        let second = pacer.begin_frame();
        let sent = tokio::time::Instant::now();
        acks.ack(first);
        assert!(tokio::time::timeout(FRAME_INTERVAL / 2, pacer.due())
            .await
            .is_err());
        acks.ack(second);
        pacer.due().await;
        assert_eq!(sent.elapsed(), FRAME_INTERVAL);

        // ack 早于等待开始也不会丢失（状态在原子量里，不依赖唤醒时序）。
        pacer.attempted();
        let third = pacer.begin_frame();
        let sent = tokio::time::Instant::now();
        tokio::time::sleep(Duration::from_millis(100)).await;
        acks.ack(third);
        pacer.due().await;
        assert_eq!(sent.elapsed(), Duration::from_millis(100));
    }

    #[tokio::test(start_paused = true)]
    async fn frame_ack_during_emit_is_not_lost_and_finish_respects_the_gate() {
        let acks = Arc::new(FrameAcks::default());
        let mut pacer = FramePacer::new(acks.clone());
        let immediate_ack = acks.clone();
        let mut output = ShellOutput {
            core: Box::new(TerminalCore::new(20, 3, 10)),
            emit: Box::new(move |frame| {
                immediate_ack.ack(frame.frame_id);
                true
            }),
        };
        assert!(output.flush(&mut pacer));
        assert!(!acks.is_waiting());
        pacer.due().await;

        let (tx, mut frames) = mpsc::unbounded_channel();
        let mut output = ShellOutput {
            core: Box::new(TerminalCore::new(20, 3, 10)),
            emit: Box::new(move |frame| tx.send(frame).is_ok()),
        };
        output.feed(b"first");
        assert!(output.flush(&mut pacer));
        let first = frames.recv().await.unwrap();
        output.feed(b"\x1b[?2026h-final");
        output.finish();
        assert!(output.pending());
        assert!(tokio::time::timeout(Duration::from_secs(1), pacer.due())
            .await
            .is_err());
        assert!(frames.try_recv().is_err());
        acks.ack(first.frame_id);
        pacer.due().await;
        assert!(output.flush(&mut pacer));
        let final_frame = frames.recv().await.unwrap();
        assert!(frame_text(&final_frame).contains("first-final"));
        assert!(!output.pending());
    }

    #[tokio::test(start_paused = true)]
    async fn transfer_stalled_upload_fails_after_bounded_response_waits_and_cleanup() {
        // 对端保留连接但不读数据，模拟上传断网后写入/确认永久阻塞。
        let (mut remote, _peer) = tokio::io::duplex(1);
        let cancel = CancellationToken::new();
        let started = tokio::time::Instant::now();
        let error = transfer_io(&cancel, remote.write_all(&[1, 2]))
            .await
            .unwrap_err();
        assert!(error.downcast_ref::<TransferTimeout>().is_some());
        assert_eq!(started.elapsed(), Duration::from_secs(30));
        assert!(error.to_string().contains("重试上限"));
        transfer_cleanup(std::future::pending::<()>()).await;
        assert_eq!(started.elapsed(), Duration::from_secs(32));
    }

    #[tokio::test(start_paused = true)]
    async fn transfer_stalled_download_fails_after_bounded_response_waits() {
        let (mut remote, _peer) = tokio::io::duplex(1);
        let mut buf = [0];
        let started = tokio::time::Instant::now();
        let error = transfer_io(&CancellationToken::new(), remote.read(&mut buf))
            .await
            .unwrap_err();
        assert!(error.downcast_ref::<TransferTimeout>().is_some());
        assert_eq!(started.elapsed(), Duration::from_secs(30));
    }

    #[tokio::test(start_paused = true)]
    async fn transfer_response_retry_keeps_the_same_request_without_duplicate_writes() {
        let (mut remote, mut peer) = tokio::io::duplex(1);
        let reader = tokio::spawn(async move {
            tokio::time::sleep(Duration::from_secs(15)).await;
            let mut bytes = [0; 2];
            peer.read_exact(&mut bytes).await.unwrap();
            bytes
        });
        transfer_io(&CancellationToken::new(), remote.write_all(&[1, 2]))
            .await
            .unwrap();
        assert_eq!(reader.await.unwrap(), [1, 2]);
    }

    #[tokio::test(start_paused = true)]
    async fn transfer_cancellation_interrupts_pending_io_without_waiting_for_timeout() {
        let cancel = CancellationToken::new();
        let stop = async {
            tokio::time::sleep(Duration::from_millis(250)).await;
            cancel.cancel();
        };
        let started = tokio::time::Instant::now();
        let (result, ()) = tokio::join!(
            transfer_io(&cancel, std::future::pending::<Result<()>>()),
            stop,
        );
        assert_eq!(result.unwrap_err().to_string(), "传输已取消");
        assert!(started.elapsed() < Duration::from_secs(1));
    }

    #[tokio::test(start_paused = true)]
    async fn transfer_does_not_retry_permanent_errors_or_cancelled_requests() {
        let cancel = CancellationToken::new();
        let started = tokio::time::Instant::now();
        let error = transfer_io(&cancel, async { Err::<(), _>(anyhow!("权限不足")) })
            .await
            .unwrap_err();
        assert_eq!(error.to_string(), "权限不足");
        assert_eq!(started.elapsed(), Duration::ZERO);
        cancel.cancel();
        let invoked = AtomicBool::new(false);
        let error = transfer_io(&cancel, async {
            invoked.store(true, Ordering::Relaxed);
            Ok::<_, anyhow::Error>(())
        })
        .await
        .unwrap_err();
        assert_eq!(error.to_string(), "传输已取消");
        assert!(!invoked.load(Ordering::Relaxed));
    }

    #[tokio::test(start_paused = true)]
    async fn transfer_deadline_is_per_operation_not_the_whole_file() {
        let cancel = CancellationToken::new();
        let started = tokio::time::Instant::now();
        for _ in 0..4 {
            transfer_io(&cancel, async {
                tokio::time::sleep(Duration::from_secs(9)).await;
                Ok::<_, anyhow::Error>(())
            })
            .await
            .unwrap();
        }
        assert_eq!(started.elapsed(), Duration::from_secs(36));
    }

    pub(super) fn test_key(seed: u8) -> PrivateKey {
        PrivateKey::new(
            KeypairData::Ed25519(Ed25519Keypair::from_seed(&[seed; 32])),
            "test-only",
        )
        .unwrap()
    }

    fn openssh(key: &PrivateKey) -> String {
        key.to_openssh(LineEnding::LF).unwrap().to_string()
    }

    fn encrypted_openssh(key: &PrivateKey) -> String {
        openssh(
            &key.encrypt_with(
                Cipher::Aes256Ctr,
                Kdf::Bcrypt {
                    salt: vec![19; 16],
                    rounds: 4,
                },
                12345,
                "test-passphrase",
            )
            .unwrap(),
        )
    }

    // Public test fixtures from ssh-key's tests/examples; never use these keys on a server.
    const PPK: &str = "PuTTY-User-Key-File-3: ssh-ed25519\n\
Encryption: none\n\
Comment: user@example.com\n\
Public-Lines: 2\n\
AAAAC3NzaC1lZDI1NTE5AAAAILM+rvN+ot98qgEN796jTiQfZfG1KaT0PtFDJ/XF\n\
Sqti\n\
Private-Lines: 1\n\
AAAAILYGwiLRDBba4WxwpNRRc0cuxhfgXGVpINJuVsCPtZHt\n\
Private-MAC: 94140d0344fad6aa1bf7b71e9c93db11ccac8a232f8a51e11c024869d608c82d\n";

    const ENCRYPTED_PPK: &str = "PuTTY-User-Key-File-3: ssh-ed25519\n\
Encryption: aes256-cbc\n\
Comment: user@example.com\n\
Public-Lines: 2\n\
AAAAC3NzaC1lZDI1NTE5AAAAILM+rvN+ot98qgEN796jTiQfZfG1KaT0PtFDJ/XF\n\
Sqti\n\
Key-Derivation: Argon2id\n\
Argon2-Memory: 8192\n\
Argon2-Passes: 34\n\
Argon2-Parallelism: 1\n\
Argon2-Salt: 63d1d43f7bf7700720496646a2f5ec17\n\
Private-Lines: 1\n\
DyWtExZ3dxFutnb12tIwXBC6kWdozrvP+r6faHKBGDb4+qEar9XBiC0BmGySMHUi\n\
Private-MAC: 52fd00d4ef47ebc506e4e709486c0c6bc0606e24fe2c6cb1b3d168f4da238a66\n";

    #[tokio::test]
    async fn private_key_import_accepts_openssh_and_pkcs8_with_or_without_encryption() {
        let key = test_key(7);
        let mut pem = Vec::new();
        encode_pkcs8_pem(&key, &mut pem).unwrap();
        let mut encrypted_pem = Vec::new();
        encode_pkcs8_pem_encrypted(&key, b"test-passphrase", 100, &mut encrypted_pem).unwrap();
        for (encoded, phrase) in [
            (openssh(&key), None),
            (encrypted_openssh(&key), Some("test-passphrase".into())),
            (String::from_utf8(pem).unwrap(), None),
            (
                String::from_utf8(encrypted_pem).unwrap(),
                Some("test-passphrase".into()),
            ),
        ] {
            let decoded = load_private_key(encoded, phrase).await.unwrap();
            assert_eq!(decoded.public_key().key_data(), key.public_key().key_data());
        }
    }

    #[tokio::test]
    async fn private_key_import_accepts_plain_and_encrypted_ppk() {
        let plain = load_private_key(PPK.into(), None).await.unwrap();
        let encrypted = load_private_key(ENCRYPTED_PPK.into(), Some("123".into()))
            .await
            .unwrap();
        assert_eq!(
            plain.public_key().key_data(),
            encrypted.public_key().key_data()
        );
    }

    #[tokio::test]
    async fn private_key_import_rejects_invalid_or_locked_keys_without_echoing_secrets() {
        let encoded = encrypted_openssh(&test_key(7));
        for phrase in [
            None,
            Some("".into()),
            Some("wrong-private-passphrase".into()),
        ] {
            let error = ssh_validate_private_key(encoded.clone(), phrase)
                .await
                .unwrap_err();
            assert_eq!(
                error.to_string(),
                "私钥格式无效或口令错误，请检查 OpenSSH、PEM 或 PPK 私钥与口令"
            );
        }
        let error = ssh_validate_private_key("invalid-sensitive-key".into(), None)
            .await
            .unwrap_err();
        assert!(!error.to_string().contains("invalid-sensitive-key"));
        let error = ssh_validate_private_key("x".repeat(1024 * 1024 + 1), None)
            .await
            .unwrap_err();
        assert_eq!(error.to_string(), "私钥文件不能超过 1 MiB");
    }

    struct ForwardTestServer {
        requests: mpsc::UnboundedSender<(String, u32)>,
        allow: bool,
    }

    impl server::Handler for ForwardTestServer {
        type Error = russh::Error;
        async fn auth_password(&mut self, _: &str, _: &str) -> Result<server::Auth, Self::Error> {
            Ok(server::Auth::Accept)
        }
        async fn channel_open_direct_tcpip(
            &mut self,
            channel: russh::Channel<server::Msg>,
            host: &str,
            port: u32,
            _: &str,
            _: u32,
            reply: server::ChannelOpenHandle,
            _: &mut server::Session,
        ) -> Result<(), Self::Error> {
            let _ = self.requests.send((host.into(), port));
            if self.allow {
                let mut target = tokio::net::TcpStream::connect(("127.0.0.1", port as u16)).await?;
                reply.accept().await;
                tokio::spawn(async move {
                    let _ = tokio::io::copy_bidirectional(&mut channel.into_stream(), &mut target)
                        .await;
                });
            }
            Ok(())
        }
    }

    async fn forwarding_service(
        allow: bool,
    ) -> (
        u16,
        mpsc::UnboundedReceiver<(String, u32)>,
        tokio::sync::oneshot::Sender<()>,
    ) {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let (requests, rx) = mpsc::unbounded_channel();
        let (shutdown, stopped) = tokio::sync::oneshot::channel();
        tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let config = Arc::new(test_server_config(test_key(41)));
            let session = server::run_stream(config, socket, ForwardTestServer { requests, allow })
                .await
                .unwrap();
            let handle = session.handle();
            tokio::select! {
                _ = session => {},
                _ = stopped => { let _ = handle.disconnect(Disconnect::ByApplication, String::new(), "en".into()).await; }
            }
        });
        (port, rx, shutdown)
    }

    async fn free_forward_port() -> u16 {
        let listener = TcpListener::bind(("0.0.0.0", 0)).await.unwrap();
        listener.local_addr().unwrap().port()
    }

    #[tokio::test]
    async fn dynamic_proxy_uses_authenticated_ssh_gateway_without_target_ssh() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpStream;
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let target_port = listener.local_addr().unwrap().port();
        let echo = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let (mut reader, mut writer) = socket.split();
            tokio::io::copy(&mut reader, &mut writer).await.unwrap();
        });
        let (gateway_port, mut requests, shutdown) = forwarding_service(true).await;
        let key = ssh_handshake("127.0.0.1".into(), gateway_port)
            .await
            .unwrap();
        assert_eq!(
            key.fingerprint,
            test_key(41)
                .public_key()
                .fingerprint(HashAlg::Sha256)
                .to_string()
        );
        let gateway_id = ssh_authenticate(
            key.session_id,
            key.fingerprint,
            "gateway-user".into(),
            "test-only".into(),
        )
        .await
        .unwrap();
        let port = free_forward_port().await;
        let proxy = crate::proxy::start(
            &serde_json::json!({"mode":"rule",
            "httpPort":port, "httpsPort":port,
            "rules":[{"type":"domainSuffix", "value":"internal.test"}]})
            .to_string(),
            Some(gateway_id),
            None,
        )
        .await
        .unwrap();
        let mut client = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        client.write_all(format!("CONNECT db.internal.test:{target_port} HTTP/1.1\r\nHost: db.internal.test\r\n\r\n").as_bytes()).await.unwrap();
        let mut response = Vec::new();
        while !response.ends_with(b"\r\n\r\n") {
            response.push(client.read_u8().await.unwrap());
        }
        assert!(response.starts_with(b"HTTP/1.1 200"));
        assert_eq!(
            requests.recv().await.unwrap(),
            ("db.internal.test".into(), target_port.into())
        );
        client
            .write_all(b"raw TLS bytes, no SSH login")
            .await
            .unwrap();
        let mut returned = [0; 27];
        client.read_exact(&mut returned).await.unwrap();
        assert_eq!(&returned, b"raw TLS bytes, no SSH login");
        proxy.stop().await;
        ssh_disconnect(gateway_id).await.unwrap();
        let _ = shutdown.send(());
        echo.await.unwrap();
    }

    #[tokio::test]
    async fn dynamic_proxy_stops_and_releases_listener_when_ssh_gateway_disconnects() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpStream;

        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let target_port = listener.local_addr().unwrap().port();
        let echo = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let (mut reader, mut writer) = socket.split();
            let _ = tokio::io::copy(&mut reader, &mut writer).await;
        });
        let (gateway_port, _requests, shutdown) = forwarding_service(true).await;
        let key = ssh_handshake("127.0.0.1".into(), gateway_port)
            .await
            .unwrap();
        let gateway_id = ssh_authenticate(
            key.session_id,
            key.fingerprint,
            "gateway-user".into(),
            "test-only".into(),
        )
        .await
        .unwrap();
        let proxy_port = free_forward_port().await;
        let proxy_id = crate::api::proxy::proxy_start(
            serde_json::json!({
                "mode": "global",
                "httpPort": proxy_port,
                "httpsPort": proxy_port,
            })
            .to_string(),
            Some(gateway_id),
            None,
        )
        .await
        .unwrap();
        let waiting = tokio::spawn(crate::api::proxy::proxy_wait(proxy_id));
        let mut client = TcpStream::connect(("127.0.0.1", proxy_port)).await.unwrap();
        client
            .write_all(
                format!(
                    "CONNECT db.internal.test:{target_port} HTTP/1.1\r\nHost: db.internal.test\r\n\r\n"
                )
                .as_bytes(),
            )
            .await
            .unwrap();
        let mut response = Vec::new();
        while !response.ends_with(b"\r\n\r\n") {
            response.push(client.read_u8().await.unwrap());
        }
        assert!(response.starts_with(b"HTTP/1.1 200"));

        let _ = shutdown.send(());
        let reason = tokio::time::timeout(Duration::from_secs(3), waiting)
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(reason.as_deref(), Some("SSH 网关连接已断开"));
        let mut byte = [0];
        let ended = tokio::time::timeout(Duration::from_secs(2), client.read(&mut byte))
            .await
            .unwrap();
        assert!(ended.is_err() || ended.unwrap() == 0);
        assert!(TcpListener::bind(("127.0.0.1", proxy_port)).await.is_ok());

        crate::api::proxy::proxy_stop(proxy_id).await.unwrap();
        ssh_disconnect(gateway_id).await.unwrap();
        echo.abort();
    }

    #[tokio::test]
    async fn multiple_local_ports_forward_through_gateway_and_stop_releases_everything() {
        let echo = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let target_port = echo.local_addr().unwrap().port();
        let echo_task = tokio::spawn(async move {
            loop {
                let (mut socket, _) = echo.accept().await.unwrap();
                tokio::spawn(async move {
                    let (mut read, mut write) = socket.split();
                    let _ = tokio::io::copy(&mut read, &mut write).await;
                });
            }
        });
        // 仅登录网关，目标是原始 TCP 回显服务，不接受 SSH 握手或认证。
        let (gateway_port, mut requests, _shutdown) = forwarding_service(true).await;
        let key = ssh_handshake("127.0.0.1".into(), gateway_port)
            .await
            .unwrap();
        assert_eq!(
            key.fingerprint,
            test_key(41)
                .public_key()
                .fingerprint(HashAlg::Sha256)
                .to_string()
        );
        let session_id = ssh_authenticate(
            key.session_id,
            key.fingerprint,
            "gateway-user".into(),
            "test-only".into(),
        )
        .await
        .unwrap();
        // 先占住两个临时端口，确保生成的端口号互异。
        let first = TcpListener::bind(("0.0.0.0", 0)).await.unwrap();
        let second = TcpListener::bind(("0.0.0.0", 0)).await.unwrap();
        let ports = [
            first.local_addr().unwrap().port(),
            second.local_addr().unwrap().port(),
        ];
        drop((first, second));
        let (events, mut received) = mpsc::unbounded_channel();
        start_port_forwards(
            session_id,
            ports
                .iter()
                .map(|port| ForwardPortSpec {
                    direction: ForwardPortDirection::Local,
                    listen_port: *port,
                    target_host: "database.internal.test".into(),
                    target_port,
                    bind_host: "0.0.0.0".into(),
                })
                .collect(),
            move |event| events.send(event).is_ok(),
        )
        .await
        .unwrap();
        assert_eq!(received.recv().await.unwrap().kind, "ready");
        // UDP connect 只查询路由。优先使用本地链路，避免默认路由指向无法回连的 TUN 地址。
        let probe = std::net::UdpSocket::bind(("0.0.0.0", 0)).unwrap();
        let interface_ip = probe
            .connect(("224.0.0.1", 9))
            .or_else(|_| probe.connect(("192.0.2.1", 9)))
            .and_then(|()| probe.local_addr())
            .map(|address| address.ip())
            .unwrap_or(std::net::Ipv4Addr::LOCALHOST.into());
        if !interface_ip.is_loopback() {
            eprintln!("forwarding test covers a non-loopback IPv4 interface");
        }
        let mut sockets = Vec::new();
        for (index, port) in ports.iter().enumerate() {
            let client_ip = if index == 0 {
                std::net::Ipv4Addr::LOCALHOST.into()
            } else {
                interface_ip
            };
            let mut socket = tokio::net::TcpStream::connect((client_ip, *port))
                .await
                .unwrap();
            let data = format!("database request {index}");
            socket.write_all(data.as_bytes()).await.unwrap();
            let mut reply = vec![0; data.len()];
            tokio::time::timeout(Duration::from_secs(3), socket.read_exact(&mut reply))
                .await
                .unwrap()
                .unwrap();
            assert_eq!(reply, data.as_bytes());
            assert_eq!(
                requests.recv().await.unwrap(),
                ("database.internal.test".into(), u32::from(target_port))
            );
            sockets.push(socket);
        }
        ssh_disconnect(session_id).await.unwrap();
        assert!(!SESSIONS.lock().await.contains_key(&session_id));
        for port in ports {
            assert!(TcpListener::bind(("0.0.0.0", port)).await.is_ok());
        }
        for mut socket in sockets {
            let mut byte = [0];
            let ended = tokio::time::timeout(Duration::from_secs(2), socket.read(&mut byte))
                .await
                .unwrap();
            assert!(ended.is_err() || ended.unwrap() == 0);
        }
        echo_task.abort();
    }

    #[tokio::test]
    async fn port_bind_failure_rolls_back_and_unverified_sessions_cannot_listen() {
        let (port, _, _shutdown) = forwarding_service(true).await;
        let pending = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        let local_port = free_forward_port().await;
        let mapping = ForwardPortSpec {
            direction: ForwardPortDirection::Local,
            listen_port: local_port,
            target_host: "127.0.0.1".into(),
            target_port: 3306,
            bind_host: "127.0.0.1".into(),
        };
        assert!(
            start_port_forwards(pending.session_id, vec![mapping.clone()], |_| true)
                .await
                .is_err()
        );
        let session_id = ssh_authenticate(
            pending.session_id,
            pending.fingerprint,
            "user".into(),
            "test-only".into(),
        )
        .await
        .unwrap();
        let occupied = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let blocked = occupied.local_addr().unwrap().port();
        let result = start_port_forwards(
            session_id,
            vec![
                mapping.clone(),
                ForwardPortSpec {
                    listen_port: blocked,
                    ..mapping.clone()
                },
            ],
            |_| true,
        )
        .await;
        assert!(result
            .unwrap_err()
            .to_string()
            .contains(&blocked.to_string()));
        assert!(TcpListener::bind(("127.0.0.1", local_port)).await.is_ok());

        let occupied_any = TcpListener::bind(("0.0.0.0", 0)).await.unwrap();
        let blocked_any = occupied_any.local_addr().unwrap().port();
        let any_result = start_port_forwards(
            session_id,
            vec![
                ForwardPortSpec {
                    bind_host: "0.0.0.0".into(),
                    ..mapping.clone()
                },
                ForwardPortSpec {
                    listen_port: blocked_any,
                    bind_host: "0.0.0.0".into(),
                    ..mapping.clone()
                },
            ],
            |_| true,
        )
        .await;
        assert!(any_result
            .unwrap_err()
            .to_string()
            .contains(&blocked_any.to_string()));
        assert!(TcpListener::bind(("0.0.0.0", local_port)).await.is_ok());
        assert!(SESSIONS
            .lock()
            .await
            .get(&session_id)
            .unwrap()
            .forwards
            .is_none());
        assert!(
            start_port_forwards(session_id, vec![mapping.clone(), mapping], |_| true)
                .await
                .is_err()
        );
        assert!(start_port_forwards(
            session_id,
            vec![ForwardPortSpec {
                direction: ForwardPortDirection::Local,
                listen_port: local_port,
                target_host: "127.0.0.1".into(),
                target_port: 3306,
                bind_host: "192.0.2.1".into(),
            }],
            |_| true,
        )
        .await
        .unwrap_err()
        .to_string()
        .contains("请填写有效的本地监听地址"));
        ssh_disconnect(session_id).await.unwrap();
    }

    #[tokio::test]
    async fn denied_target_emits_error_and_remote_disconnect_releases_listener() {
        let (port, mut requests, shutdown) = forwarding_service(false).await;
        let key = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        let id = ssh_authenticate(
            key.session_id,
            key.fingerprint,
            "user".into(),
            "test-only".into(),
        )
        .await
        .unwrap();
        let local_port = free_forward_port().await;
        let (events, mut received) = mpsc::unbounded_channel();
        start_port_forwards(
            id,
            vec![ForwardPortSpec {
                direction: ForwardPortDirection::Local,
                listen_port: local_port,
                target_host: "db.internal".into(),
                target_port: 3306,
                bind_host: "127.0.0.1".into(),
            }],
            move |event| events.send(event).is_ok(),
        )
        .await
        .unwrap();
        assert_eq!(received.recv().await.unwrap().kind, "ready");
        let _client = tokio::net::TcpStream::connect(("127.0.0.1", local_port))
            .await
            .unwrap();
        assert_eq!(requests.recv().await.unwrap(), ("db.internal".into(), 3306));
        let event = tokio::time::timeout(Duration::from_secs(3), received.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(event.kind, "connectionError");
        assert_eq!(event.direction, Some(ForwardPortDirection::Local));
        assert_eq!(event.listen_port, Some(local_port));
        assert_eq!(
            event.message.as_deref(),
            Some("无法通过网关建立隧道，请检查网关转发权限和目标地址")
        );
        shutdown.send(()).unwrap();
        let closed = tokio::time::timeout(Duration::from_secs(3), received.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(closed.kind, "closed");
        assert!(TcpListener::bind(("127.0.0.1", local_port)).await.is_ok());
        ssh_disconnect(id).await.unwrap();
    }

    #[derive(Clone, Debug, PartialEq, Eq)]
    enum RemoteForwardTestEvent {
        Registered(String, u32),
        Cancelled(String, u32),
    }

    struct RemoteForwardTestServer {
        events: mpsc::UnboundedSender<RemoteForwardTestEvent>,
        denied_ports: HashSet<u32>,
        allow_direct: bool,
        bind_real_listener: bool,
        direct_requests: mpsc::UnboundedSender<(String, u32)>,
        remote_listeners: HashMap<(String, u32), JoinHandle<()>>,
    }

    impl server::Handler for RemoteForwardTestServer {
        type Error = russh::Error;

        async fn auth_password(&mut self, _: &str, _: &str) -> Result<server::Auth, Self::Error> {
            Ok(server::Auth::Accept)
        }

        async fn channel_open_direct_tcpip(
            &mut self,
            channel: russh::Channel<server::Msg>,
            host: &str,
            port: u32,
            _: &str,
            _: u32,
            reply: server::ChannelOpenHandle,
            _: &mut server::Session,
        ) -> Result<(), Self::Error> {
            let _ = self.direct_requests.send((host.into(), port));
            if self.allow_direct {
                let mut target = tokio::net::TcpStream::connect(("127.0.0.1", port as u16)).await?;
                reply.accept().await;
                tokio::spawn(async move {
                    let _ = tokio::io::copy_bidirectional(&mut channel.into_stream(), &mut target)
                        .await;
                });
            }
            Ok(())
        }

        async fn tcpip_forward(
            &mut self,
            address: &str,
            port: &mut u32,
            session: &mut server::Session,
        ) -> Result<bool, Self::Error> {
            if self.denied_ports.contains(port) {
                return Ok(false);
            }
            let bind_port = *port;
            let bind_addr = address.to_owned();
            if self.bind_real_listener {
                let listener = TcpListener::bind(("127.0.0.1", bind_port as u16)).await?;
                let handle = session.handle();
                let advertised_addr = if bind_addr == "0.0.0.0" {
                    "127.0.0.1".to_owned()
                } else {
                    bind_addr.clone()
                };
                let task = tokio::spawn(async move {
                    loop {
                        let Ok((mut peer_socket, peer_addr)) = listener.accept().await else {
                            break;
                        };
                        let handle = handle.clone();
                        let advertised_addr = advertised_addr.clone();
                        tokio::spawn(async move {
                            let Ok(channel) = handle
                                .channel_open_forwarded_tcpip(
                                    advertised_addr,
                                    bind_port,
                                    peer_addr.ip().to_string(),
                                    u32::from(peer_addr.port()),
                                )
                                .await
                            else {
                                return;
                            };
                            let _ = tokio::io::copy_bidirectional(
                                &mut peer_socket,
                                &mut channel.into_stream(),
                            )
                            .await;
                        });
                    }
                });
                self.remote_listeners
                    .insert((bind_addr.clone(), bind_port), task);
            }
            let _ = self
                .events
                .send(RemoteForwardTestEvent::Registered(bind_addr, bind_port));
            Ok(true)
        }

        async fn cancel_tcpip_forward(
            &mut self,
            address: &str,
            port: u32,
            _: &mut server::Session,
        ) -> Result<bool, Self::Error> {
            if let Some(task) = self.remote_listeners.remove(&(address.to_owned(), port)) {
                task.abort();
                let _ = task.await;
            }
            let _ = self
                .events
                .send(RemoteForwardTestEvent::Cancelled(address.to_owned(), port));
            Ok(true)
        }
    }

    async fn remote_forwarding_service_with_handle(
        denied_ports: Vec<u32>,
    ) -> (
        u16,
        mpsc::UnboundedReceiver<RemoteForwardTestEvent>,
        mpsc::UnboundedReceiver<(String, u32)>,
        tokio::sync::oneshot::Receiver<server::Handle>,
        tokio::sync::oneshot::Sender<()>,
    ) {
        remote_forwarding_service_configured(denied_ports, true).await
    }

    async fn remote_forwarding_service_configured(
        denied_ports: Vec<u32>,
        bind_real_listener: bool,
    ) -> (
        u16,
        mpsc::UnboundedReceiver<RemoteForwardTestEvent>,
        mpsc::UnboundedReceiver<(String, u32)>,
        tokio::sync::oneshot::Receiver<server::Handle>,
        tokio::sync::oneshot::Sender<()>,
    ) {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let (events_tx, events_rx) = mpsc::unbounded_channel();
        let (direct_tx, direct_rx) = mpsc::unbounded_channel();
        let (handle_tx, handle_rx) = tokio::sync::oneshot::channel();
        let (shutdown, stopped) = tokio::sync::oneshot::channel();
        tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let config = Arc::new(test_server_config(test_key(41)));
            let session = server::run_stream(
                config,
                socket,
                RemoteForwardTestServer {
                    events: events_tx,
                    denied_ports: denied_ports.into_iter().collect(),
                    allow_direct: true,
                    bind_real_listener,
                    direct_requests: direct_tx,
                    remote_listeners: HashMap::new(),
                },
            )
            .await
            .unwrap();
            let handle = session.handle();
            let _ = handle_tx.send(handle.clone());
            tokio::select! {
                _ = session => {},
                _ = stopped => { let _ = handle.disconnect(Disconnect::ByApplication, String::new(), "en".into()).await; }
            }
        });
        (port, events_rx, direct_rx, handle_rx, shutdown)
    }

    #[tokio::test]
    async fn remote_only_forward_relays_traffic_and_cancels_on_disconnect() {
        let local_echo = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let local_target_port = local_echo.local_addr().unwrap().port();
        let echo_task = tokio::spawn(async move {
            loop {
                let (mut socket, _) = local_echo.accept().await.unwrap();
                tokio::spawn(async move {
                    let (mut read, mut write) = socket.split();
                    let _ = tokio::io::copy(&mut read, &mut write).await;
                });
            }
        });

        let (ssh_port, mut server_events, _direct_rx, handle_rx, _shutdown) =
            remote_forwarding_service_with_handle(Vec::new()).await;
        let key = ssh_handshake("127.0.0.1".into(), ssh_port).await.unwrap();
        let session_id = ssh_authenticate(
            key.session_id,
            key.fingerprint,
            "user".into(),
            "test-only".into(),
        )
        .await
        .unwrap();
        let server_handle = handle_rx.await.unwrap();

        let remote_listen_port = free_forward_port().await;
        let (events, mut received) = mpsc::unbounded_channel();
        start_port_forwards(
            session_id,
            vec![ForwardPortSpec {
                direction: ForwardPortDirection::Remote,
                listen_port: remote_listen_port,
                target_host: "127.0.0.1".into(),
                target_port: local_target_port,
                bind_host: "0.0.0.0".into(),
            }],
            move |event| events.send(event).is_ok(),
        )
        .await
        .unwrap();
        assert_eq!(received.recv().await.unwrap().kind, "ready");
        assert_eq!(
            server_events.recv().await.unwrap(),
            RemoteForwardTestEvent::Registered("0.0.0.0".into(), u32::from(remote_listen_port))
        );

        let mut peer = tokio::net::TcpStream::connect(("127.0.0.1", remote_listen_port))
            .await
            .unwrap();
        peer.write_all(b"hello remote forward").await.unwrap();
        let mut reply = [0; 20];
        tokio::time::timeout(Duration::from_secs(3), peer.read_exact(&mut reply))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(&reply, b"hello remote forward");

        // A wildcard rule still allows a peer reported on a non-loopback address.
        let external = tokio::time::timeout(
            Duration::from_secs(3),
            server_handle.channel_open_forwarded_tcpip(
                "0.0.0.0",
                u32::from(remote_listen_port),
                "192.0.2.10",
                50000,
            ),
        )
        .await
        .unwrap()
        .unwrap();
        drop(external);

        ssh_disconnect(session_id).await.unwrap();
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(3), server_events.recv())
                .await
                .unwrap()
                .unwrap(),
            RemoteForwardTestEvent::Cancelled("0.0.0.0".into(), u32::from(remote_listen_port))
        );
        let mut byte = [0];
        let ended = tokio::time::timeout(Duration::from_secs(2), peer.read(&mut byte))
            .await
            .unwrap();
        assert!(ended.is_err() || ended.unwrap() == 0);
        echo_task.abort();
    }

    #[tokio::test]
    async fn mixed_local_and_remote_forwards_share_port_number_independently() {
        let echo = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let target_port = echo.local_addr().unwrap().port();
        let echo_task = tokio::spawn(async move {
            loop {
                let (mut socket, _) = echo.accept().await.unwrap();
                tokio::spawn(async move {
                    let (mut read, mut write) = socket.split();
                    let _ = tokio::io::copy(&mut read, &mut write).await;
                });
            }
        });

        let (ssh_port, mut server_events, mut direct_rx, handle_rx, _shutdown) =
            remote_forwarding_service_configured(Vec::new(), false).await;
        let key = ssh_handshake("127.0.0.1".into(), ssh_port).await.unwrap();
        let session_id = ssh_authenticate(
            key.session_id,
            key.fingerprint,
            "user".into(),
            "test-only".into(),
        )
        .await
        .unwrap();
        let server_handle = handle_rx.await.unwrap();

        let shared_port = free_forward_port().await;
        let (events, mut received) = mpsc::unbounded_channel();
        start_port_forwards(
            session_id,
            vec![
                ForwardPortSpec {
                    direction: ForwardPortDirection::Local,
                    listen_port: shared_port,
                    target_host: "127.0.0.1".into(),
                    target_port,
                    bind_host: "127.0.0.1".into(),
                },
                ForwardPortSpec {
                    direction: ForwardPortDirection::Remote,
                    listen_port: shared_port,
                    target_host: "127.0.0.1".into(),
                    target_port,
                    bind_host: "127.0.0.1".into(),
                },
            ],
            move |event| events.send(event).is_ok(),
        )
        .await
        .unwrap();
        assert_eq!(received.recv().await.unwrap().kind, "ready");
        assert_eq!(
            server_events.recv().await.unwrap(),
            RemoteForwardTestEvent::Registered("127.0.0.1".into(), u32::from(shared_port))
        );

        let mut local_client = tokio::net::TcpStream::connect(("127.0.0.1", shared_port))
            .await
            .unwrap();
        local_client.write_all(b"local-path").await.unwrap();
        let mut buf = [0; 10];
        tokio::time::timeout(Duration::from_secs(3), local_client.read_exact(&mut buf))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(&buf, b"local-path");
        assert_eq!(
            direct_rx.recv().await.unwrap(),
            ("127.0.0.1".into(), u32::from(target_port))
        );

        // Simulate sshd listening on a wider address despite the loopback request.
        for originator in ["192.0.2.10", "::ffff:192.0.2.10", ""] {
            let denied = tokio::time::timeout(
                Duration::from_secs(3),
                server_handle.channel_open_forwarded_tcpip(
                    "192.0.2.20",
                    u32::from(shared_port),
                    originator,
                    50001,
                ),
            )
            .await
            .unwrap();
            assert!(matches!(
                denied,
                Err(russh::Error::ChannelOpenFailure(
                    russh::ChannelOpenFailure::AdministrativelyProhibited
                ))
            ));
        }

        let mut ch = server_handle
            .channel_open_forwarded_tcpip(
                "127.0.0.1",
                u32::from(shared_port),
                "::ffff:127.0.0.1",
                50002,
            )
            .await
            .unwrap()
            .into_stream();
        ch.write_all(b"remote-path").await.unwrap();
        let mut remote_buf = [0; 11];
        tokio::time::timeout(Duration::from_secs(3), ch.read_exact(&mut remote_buf))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(&remote_buf, b"remote-path");

        ssh_disconnect(session_id).await.unwrap();
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(3), server_events.recv())
                .await
                .unwrap()
                .unwrap(),
            RemoteForwardTestEvent::Cancelled("127.0.0.1".into(), u32::from(shared_port))
        );
        echo_task.abort();
    }

    #[tokio::test]
    async fn partial_remote_denial_rolls_back_local_and_remote_bindings() {
        let allowed_remote = free_forward_port().await;
        let denied_remote = free_forward_port().await;
        let local_port = free_forward_port().await;

        let (ssh_port, mut server_events, _direct_rx, _handle_rx, _shutdown) =
            remote_forwarding_service_with_handle(vec![u32::from(denied_remote)]).await;
        let key = ssh_handshake("127.0.0.1".into(), ssh_port).await.unwrap();
        let session_id = ssh_authenticate(
            key.session_id,
            key.fingerprint,
            "user".into(),
            "test-only".into(),
        )
        .await
        .unwrap();

        let err = start_port_forwards(
            session_id,
            vec![
                ForwardPortSpec {
                    direction: ForwardPortDirection::Local,
                    listen_port: local_port,
                    target_host: "127.0.0.1".into(),
                    target_port: 3306,
                    bind_host: "127.0.0.1".into(),
                },
                ForwardPortSpec {
                    direction: ForwardPortDirection::Remote,
                    listen_port: allowed_remote,
                    target_host: "127.0.0.1".into(),
                    target_port: 8080,
                    bind_host: "127.0.0.1".into(),
                },
                ForwardPortSpec {
                    direction: ForwardPortDirection::Remote,
                    listen_port: denied_remote,
                    target_host: "127.0.0.1".into(),
                    target_port: 8081,
                    bind_host: "127.0.0.1".into(),
                },
            ],
            |_| true,
        )
        .await
        .unwrap_err();
        assert!(err.to_string().contains(&denied_remote.to_string()));
        assert_eq!(
            server_events.recv().await.unwrap(),
            RemoteForwardTestEvent::Registered("127.0.0.1".into(), u32::from(allowed_remote))
        );
        assert_eq!(
            server_events.recv().await.unwrap(),
            RemoteForwardTestEvent::Cancelled("127.0.0.1".into(), u32::from(allowed_remote))
        );
        assert!(TcpListener::bind(("127.0.0.1", local_port)).await.is_ok());

        {
            let sessions = SESSIONS.lock().await;
            let entry = sessions.get(&session_id).unwrap();
            assert!(entry.forwards.is_none());
            assert!(!entry.forwards_starting);
        }

        // Duplicate remote port and invalid remote bind_host are also rejected.
        let dup_err = start_port_forwards(
            session_id,
            vec![
                ForwardPortSpec {
                    direction: ForwardPortDirection::Remote,
                    listen_port: allowed_remote,
                    target_host: "127.0.0.1".into(),
                    target_port: 8080,
                    bind_host: "127.0.0.1".into(),
                },
                ForwardPortSpec {
                    direction: ForwardPortDirection::Remote,
                    listen_port: allowed_remote,
                    target_host: "127.0.0.1".into(),
                    target_port: 8081,
                    bind_host: "127.0.0.1".into(),
                },
            ],
            |_| true,
        )
        .await
        .unwrap_err();
        assert!(dup_err.to_string().contains("远程监听端口不能重复"));

        let bind_err = start_port_forwards(
            session_id,
            vec![ForwardPortSpec {
                direction: ForwardPortDirection::Remote,
                listen_port: allowed_remote,
                target_host: "127.0.0.1".into(),
                target_port: 8080,
                bind_host: "192.0.2.1".into(),
            }],
            |_| true,
        )
        .await
        .unwrap_err();
        assert!(bind_err.to_string().contains("请填写有效的远端监听地址"));

        ssh_disconnect(session_id).await.unwrap();
    }

    #[tokio::test]
    async fn remote_forward_reports_unreachable_target_and_recovers_and_rejects_unregistered() {
        let temp_target = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let target_port = temp_target.local_addr().unwrap().port();
        drop(temp_target);

        let (ssh_port, mut server_events, _direct_rx, handle_rx, _shutdown) =
            remote_forwarding_service_with_handle(Vec::new()).await;
        let key = ssh_handshake("127.0.0.1".into(), ssh_port).await.unwrap();
        let session_id = ssh_authenticate(
            key.session_id,
            key.fingerprint,
            "user".into(),
            "test-only".into(),
        )
        .await
        .unwrap();
        let server_handle = handle_rx.await.unwrap();

        let remote_listen_port = free_forward_port().await;
        let (events, mut received) = mpsc::unbounded_channel();
        start_port_forwards(
            session_id,
            vec![ForwardPortSpec {
                direction: ForwardPortDirection::Remote,
                listen_port: remote_listen_port,
                target_host: "127.0.0.1".into(),
                target_port,
                bind_host: "127.0.0.1".into(),
            }],
            move |event| events.send(event).is_ok(),
        )
        .await
        .unwrap();
        assert_eq!(received.recv().await.unwrap().kind, "ready");
        assert_eq!(
            server_events.recv().await.unwrap(),
            RemoteForwardTestEvent::Registered("127.0.0.1".into(), u32::from(remote_listen_port))
        );

        // Unsolicited forwarded-tcpip for an unregistered port must be rejected.
        let unsolicited = server_handle
            .channel_open_forwarded_tcpip(
                "127.0.0.1",
                u32::from(remote_listen_port.saturating_add(1)),
                "127.0.0.1",
                50000,
            )
            .await;
        assert!(unsolicited.is_err());

        // Registered port with unreachable local target rejects channel and emits connectionError.
        let rejected = server_handle
            .channel_open_forwarded_tcpip(
                "127.0.0.1",
                u32::from(remote_listen_port),
                "127.0.0.1",
                50001,
            )
            .await;
        assert!(rejected.is_err());
        let err_event = tokio::time::timeout(Duration::from_secs(3), received.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(err_event.kind, "connectionError");
        assert_eq!(err_event.direction, Some(ForwardPortDirection::Remote));
        assert_eq!(err_event.listen_port, Some(remote_listen_port));

        // Once local target comes up, connection succeeds and emits connectionRecovered.
        let local_echo = TcpListener::bind(("127.0.0.1", target_port)).await.unwrap();
        let echo_task = tokio::spawn(async move {
            let (mut socket, _) = local_echo.accept().await.unwrap();
            let (mut read, mut write) = socket.split();
            let _ = tokio::io::copy(&mut read, &mut write).await;
        });
        let mut peer = tokio::net::TcpStream::connect(("127.0.0.1", remote_listen_port))
            .await
            .unwrap();
        peer.write_all(b"recovered").await.unwrap();
        let mut reply = [0; 9];
        tokio::time::timeout(Duration::from_secs(3), peer.read_exact(&mut reply))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(&reply, b"recovered");
        let rec_event = tokio::time::timeout(Duration::from_secs(3), received.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(rec_event.kind, "connectionRecovered");
        assert_eq!(rec_event.direction, Some(ForwardPortDirection::Remote));
        assert_eq!(rec_event.listen_port, Some(remote_listen_port));

        ssh_disconnect(session_id).await.unwrap();
        echo_task.abort();
    }

    #[tokio::test]
    async fn server_disconnect_stops_remote_forward_and_emits_closed() {
        let (ssh_port, mut server_events, _direct_rx, _handle_rx, shutdown) =
            remote_forwarding_service_with_handle(Vec::new()).await;
        let key = ssh_handshake("127.0.0.1".into(), ssh_port).await.unwrap();
        let session_id = ssh_authenticate(
            key.session_id,
            key.fingerprint,
            "user".into(),
            "test-only".into(),
        )
        .await
        .unwrap();
        let remote_listen_port = free_forward_port().await;
        let (events, mut received) = mpsc::unbounded_channel();
        start_port_forwards(
            session_id,
            vec![ForwardPortSpec {
                direction: ForwardPortDirection::Remote,
                listen_port: remote_listen_port,
                target_host: "127.0.0.1".into(),
                target_port: 8080,
                bind_host: "127.0.0.1".into(),
            }],
            move |event| events.send(event).is_ok(),
        )
        .await
        .unwrap();
        assert_eq!(received.recv().await.unwrap().kind, "ready");
        assert_eq!(
            server_events.recv().await.unwrap(),
            RemoteForwardTestEvent::Registered("127.0.0.1".into(), u32::from(remote_listen_port))
        );

        shutdown.send(()).unwrap();
        let closed = tokio::time::timeout(Duration::from_secs(3), received.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(closed.kind, "closed");
        ssh_disconnect(session_id).await.unwrap();
    }

    struct TestServer {
        authentications: Arc<AtomicU32>,
        stall_auth: bool,
        authorized_key: PublicKey,
        channels: HashMap<russh::ChannelId, russh::Channel<server::Msg>>,
    }

    struct GatewayServer {
        requests: mpsc::UnboundedSender<(String, u32)>,
        target_port: u16,
        allow_forward: bool,
        expected_host: &'static str,
        expected_port: u32,
    }

    impl server::Handler for GatewayServer {
        type Error = russh::Error;

        async fn auth_password(&mut self, _: &str, _: &str) -> Result<server::Auth, Self::Error> {
            Ok(server::Auth::Accept)
        }

        async fn channel_open_direct_tcpip(
            &mut self,
            channel: russh::Channel<server::Msg>,
            host: &str,
            port: u32,
            _: &str,
            _: u32,
            reply: server::ChannelOpenHandle,
            _: &mut server::Session,
        ) -> Result<(), Self::Error> {
            self.requests.send((host.into(), port)).unwrap();
            assert_eq!(host, self.expected_host);
            assert_eq!(port, self.expected_port);
            if self.allow_forward {
                let mut socket =
                    tokio::net::TcpStream::connect(("127.0.0.1", self.target_port)).await?;
                reply.accept().await;
                tokio::spawn(async move {
                    let _ = tokio::io::copy_bidirectional(&mut channel.into_stream(), &mut socket)
                        .await;
                });
            }
            Ok(())
        }
    }

    async fn gateway_server_for(
        target_port: u16,
        allow_forward: bool,
        key_seed: u8,
        expected_host: &'static str,
        expected_port: u32,
    ) -> (
        u16,
        String,
        mpsc::UnboundedReceiver<(String, u32)>,
        tokio::task::JoinHandle<()>,
    ) {
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let port = listener.local_addr().unwrap().port();
        let (requests, rx) = mpsc::unbounded_channel();
        let key = test_key(key_seed);
        let fingerprint = key.public_key().fingerprint(HashAlg::Sha256).to_string();
        let config = Arc::new(test_server_config(key));
        let task = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            if let Ok(session) = server::run_stream(
                config,
                socket,
                GatewayServer {
                    requests,
                    target_port,
                    allow_forward,
                    expected_host,
                    expected_port,
                },
            )
            .await
            {
                let _ = session.await;
            }
        });
        (port, fingerprint, rx, task)
    }

    async fn gateway_server(
        target_port: u16,
        allow_forward: bool,
    ) -> (
        u16,
        mpsc::UnboundedReceiver<(String, u32)>,
        tokio::task::JoinHandle<()>,
    ) {
        let (port, _fingerprint, rx, task) = gateway_server_for(
            target_port,
            allow_forward,
            43,
            "internal-service.test",
            2222,
        )
        .await;
        (port, rx, task)
    }

    async fn authenticated_gateway(port: u16) -> u32 {
        let key = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        assert_eq!(
            key.fingerprint,
            test_key(43)
                .public_key()
                .fingerprint(HashAlg::Sha256)
                .to_string()
        );
        ssh_authenticate(
            key.session_id,
            key.fingerprint,
            "gateway-user".into(),
            "test-only".into(),
        )
        .await
        .unwrap()
    }

    #[tokio::test]
    async fn gateway_tunnel_verifies_target_and_closes_both_connections() {
        for outcome in ["success", "changed-key", "cancelled"] {
            let (target_port, fingerprint, auths, target_task) = local_server().await;
            let (port, mut requests, gateway_task) = gateway_server(target_port, true).await;
            let gateway_id = authenticated_gateway(port).await;
            let target =
                ssh_handshake_via_gateway("internal-service.test".into(), 2222, gateway_id)
                    .await
                    .unwrap();
            assert_eq!(
                requests.recv().await.unwrap(),
                ("internal-service.test".into(), 2222)
            );
            assert_eq!(target.fingerprint, fingerprint);
            assert_eq!(auths.load(Ordering::SeqCst), 0);
            if outcome == "cancelled" {
                ssh_disconnect(target.session_id).await.unwrap();
            } else {
                let result = ssh_authenticate_private_key(
                    target.session_id,
                    if outcome == "changed-key" {
                        "SHA256:wrong".into()
                    } else {
                        fingerprint
                    },
                    "test".into(),
                    openssh(&test_key(7)),
                    None,
                )
                .await;
                if outcome == "success" {
                    assert_eq!(result.unwrap(), target.session_id);
                    assert!(auths.load(Ordering::SeqCst) > 0);
                    assert_eq!(
                        sftp_canonicalize(target.session_id, ".".into())
                            .await
                            .unwrap(),
                        "/gateway-test"
                    );
                    ssh_disconnect(target.session_id).await.unwrap();
                } else {
                    assert!(result.is_err());
                    assert_eq!(auths.load(Ordering::SeqCst), 0);
                }
            }
            assert!(!PENDING_SESSIONS
                .lock()
                .await
                .contains_key(&target.session_id));
            assert!(!SESSIONS.lock().await.contains_key(&target.session_id));
            assert!(!SESSIONS.lock().await.contains_key(&gateway_id));
            tokio::time::timeout(Duration::from_secs(2), gateway_task)
                .await
                .unwrap()
                .unwrap();
            tokio::time::timeout(Duration::from_secs(2), target_task)
                .await
                .unwrap()
                .unwrap();
        }
    }

    #[tokio::test]
    #[ignore = "requires PAGAGATEWAY_BIN; uses real Go relay on loopback"]
    async fn page_go_relay_preserves_target_identity_authentication_and_sftp() {
        for (use_tls, outcome) in [
            (true, "success"),
            (true, "changed-key"),
            (true, "cancelled"),
            (false, "success"),
            (false, "changed-key"),
            (false, "cancelled"),
        ] {
            let (port, fingerprint, auths, task) = local_server().await;
            let relay = crate::page::GoRelay::start(&[port], use_tls).await;
            let mut wrong_pin = relay.gateway.clone();
            wrong_pin.server_fingerprint = "00".repeat(32);
            assert!(ssh_handshake_via_page("127.0.0.1".into(), port, wrong_pin)
                .await
                .is_err());
            let mut wrong_token = relay.gateway.clone();
            wrong_token.token = "x".repeat(32);
            let denied = ssh_handshake_via_page("127.0.0.1".into(), port, wrong_token)
                .await
                .err()
                .unwrap();
            assert!(denied.to_string().contains("访问令牌或 Client ID 无效"));
            let key = ssh_handshake_via_page("127.0.0.1".into(), port, relay.gateway.clone())
                .await
                .unwrap();
            assert_eq!(key.fingerprint, fingerprint);
            assert_eq!(auths.load(Ordering::SeqCst), 0);
            if outcome == "cancelled" {
                ssh_disconnect(key.session_id).await.unwrap();
            } else {
                let result = ssh_authenticate_private_key(
                    key.session_id,
                    if outcome == "changed-key" {
                        "wrong".into()
                    } else {
                        fingerprint
                    },
                    "test".into(),
                    openssh(&test_key(7)),
                    None,
                )
                .await;
                if outcome == "success" {
                    let id = result.unwrap();
                    assert_eq!(
                        sftp_canonicalize(id, ".".into()).await.unwrap(),
                        "/gateway-test"
                    );
                    ssh_disconnect(id).await.unwrap();
                } else {
                    assert!(result.is_err());
                    assert_eq!(auths.load(Ordering::SeqCst), 0);
                }
            }
            assert!(!PENDING_SESSIONS.lock().await.contains_key(&key.session_id));
            assert!(!SESSIONS.lock().await.contains_key(&key.session_id));
            tokio::time::timeout(Duration::from_secs(3), task)
                .await
                .unwrap()
                .unwrap();
        }
    }

    #[tokio::test]
    async fn denied_gateway_forwarding_closes_gateway_without_direct_fallback() {
        let (port, mut requests, task) = gateway_server(1, false).await;
        let gateway_id = authenticated_gateway(port).await;
        let result =
            ssh_handshake_via_gateway("internal-service.test".into(), 2222, gateway_id).await;
        assert!(result.is_err());
        assert_eq!(
            requests.recv().await.unwrap(),
            ("internal-service.test".into(), 2222)
        );
        assert!(!SESSIONS.lock().await.contains_key(&gateway_id));
        tokio::time::timeout(Duration::from_secs(2), task)
            .await
            .unwrap()
            .unwrap();
    }

    #[tokio::test]
    async fn gateway_target_authentication_can_be_cancelled_without_leaking_gateway() {
        let (target_port, fingerprint, auths, target_task) =
            local_server_with_stalled_auth(true).await;
        let (port, _requests, gateway_task) = gateway_server(target_port, true).await;
        let gateway_id = authenticated_gateway(port).await;
        let target = ssh_handshake_via_gateway("internal-service.test".into(), 2222, gateway_id)
            .await
            .unwrap();
        let id = target.session_id;
        let authentication = tokio::spawn(ssh_authenticate_private_key(
            id,
            fingerprint,
            "test".into(),
            openssh(&test_key(7)),
            None,
        ));
        tokio::time::timeout(Duration::from_secs(2), async {
            while auths.load(Ordering::SeqCst) == 0 {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        })
        .await
        .unwrap();
        tokio::time::timeout(Duration::from_secs(1), ssh_disconnect(id))
            .await
            .unwrap()
            .unwrap();
        assert!(tokio::time::timeout(Duration::from_secs(1), authentication)
            .await
            .unwrap()
            .unwrap()
            .is_err());
        assert!(!PENDING_SESSIONS.lock().await.contains_key(&id));
        assert!(!SESSIONS.lock().await.contains_key(&id));
        assert!(!SESSIONS.lock().await.contains_key(&gateway_id));
        tokio::time::timeout(Duration::from_secs(2), gateway_task)
            .await
            .unwrap()
            .unwrap();
        target_task.abort();
    }

    #[tokio::test]
    async fn chained_multi_hop_ssh_gateways_tunnel_and_disconnect_all_hops() {
        for outcome in ["success", "cancelled", "denied-at-hop2"] {
            let (target_port, target_fp, auths, target_task) = local_server().await;
            let (hop2_port, hop2_fp, mut hop2_requests, hop2_task) = gateway_server_for(
                target_port,
                outcome != "denied-at-hop2",
                44,
                "internal-service.test",
                2222,
            )
            .await;
            let (hop1_port, _hop1_fp, mut hop1_requests, hop1_task) =
                gateway_server_for(hop2_port, true, 43, "hop2.internal", 2202).await;

            let hop1_id = authenticated_gateway(hop1_port).await;
            let hop2_handshake = ssh_handshake_via_gateway("hop2.internal".into(), 2202, hop1_id)
                .await
                .unwrap();
            assert_eq!(
                hop1_requests.recv().await.unwrap(),
                ("hop2.internal".into(), 2202)
            );
            assert_eq!(hop2_handshake.fingerprint, hop2_fp);
            let hop2_id = ssh_authenticate(
                hop2_handshake.session_id,
                hop2_handshake.fingerprint,
                "hop2-user".into(),
                "test-only".into(),
            )
            .await
            .unwrap();

            let target_handshake =
                ssh_handshake_via_gateway("internal-service.test".into(), 2222, hop2_id).await;
            assert_eq!(
                hop2_requests.recv().await.unwrap(),
                ("internal-service.test".into(), 2222)
            );

            if outcome == "denied-at-hop2" {
                assert!(target_handshake.is_err());
                assert!(!SESSIONS.lock().await.contains_key(&hop2_id));
                assert!(!SESSIONS.lock().await.contains_key(&hop1_id));
                tokio::time::timeout(Duration::from_secs(2), hop2_task)
                    .await
                    .unwrap()
                    .unwrap();
                tokio::time::timeout(Duration::from_secs(2), hop1_task)
                    .await
                    .unwrap()
                    .unwrap();
                target_task.abort();
                continue;
            }

            let target = target_handshake.unwrap();
            assert_eq!(target.fingerprint, target_fp);
            assert_eq!(auths.load(Ordering::SeqCst), 0);

            if outcome == "cancelled" {
                ssh_disconnect(target.session_id).await.unwrap();
            } else {
                let target_id = ssh_authenticate_private_key(
                    target.session_id,
                    target_fp,
                    "test".into(),
                    openssh(&test_key(7)),
                    None,
                )
                .await
                .unwrap();
                assert_eq!(target_id, target.session_id);
                assert!(auths.load(Ordering::SeqCst) > 0);
                assert_eq!(
                    sftp_canonicalize(target_id, ".".into()).await.unwrap(),
                    "/gateway-test"
                );
                ssh_disconnect(target_id).await.unwrap();
            }

            assert!(!PENDING_SESSIONS
                .lock()
                .await
                .contains_key(&target.session_id));
            assert!(!SESSIONS.lock().await.contains_key(&target.session_id));
            assert!(!SESSIONS.lock().await.contains_key(&hop2_id));
            assert!(!SESSIONS.lock().await.contains_key(&hop1_id));
            tokio::time::timeout(Duration::from_secs(2), hop2_task)
                .await
                .unwrap()
                .unwrap();
            tokio::time::timeout(Duration::from_secs(2), hop1_task)
                .await
                .unwrap()
                .unwrap();
            tokio::time::timeout(Duration::from_secs(2), target_task)
                .await
                .unwrap()
                .unwrap();
        }
    }

    impl server::Handler for TestServer {
        type Error = russh::Error;

        async fn channel_open_session(
            &mut self,
            channel: russh::Channel<server::Msg>,
            reply: server::ChannelOpenHandle,
            _: &mut server::Session,
        ) -> Result<(), Self::Error> {
            self.channels.insert(channel.id(), channel);
            reply.accept().await;
            Ok(())
        }

        async fn subsystem_request(
            &mut self,
            id: russh::ChannelId,
            name: &str,
            session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            assert_eq!(name, "sftp");
            let channel = self.channels.remove(&id).unwrap();
            session.channel_success(id)?;
            tokio::spawn(russh_sftp::server::run(
                channel.into_stream(),
                TestSftp::default(),
            ));
            Ok(())
        }

        async fn channel_eof(
            &mut self,
            id: russh::ChannelId,
            session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            session.close(id)?;
            Ok(())
        }

        async fn auth_password(&mut self, _: &str, _: &str) -> Result<server::Auth, Self::Error> {
            self.authentications.fetch_add(1, Ordering::SeqCst);
            if self.stall_auth {
                tokio::time::sleep(Duration::from_secs(60)).await;
            }
            Ok(server::Auth::Accept)
        }

        async fn auth_publickey_offered(
            &mut self,
            _: &str,
            _: server::PublicKeyOffer<'_>,
        ) -> Result<server::Auth, Self::Error> {
            self.authentications.fetch_add(1, Ordering::SeqCst);
            Ok(server::Auth::Accept)
        }

        async fn auth_publickey(
            &mut self,
            user: &str,
            key: server::VerifiedPublicKey<'_>,
        ) -> Result<server::Auth, Self::Error> {
            self.authentications.fetch_add(1, Ordering::SeqCst);
            if self.stall_auth {
                tokio::time::sleep(Duration::from_secs(60)).await;
            }
            Ok(
                if user == "test" && key.public_key.key_data() == self.authorized_key.key_data() {
                    server::Auth::Accept
                } else {
                    server::Auth::Reject {
                        proceed_with_methods: None,
                        partial_success: false,
                    }
                },
            )
        }
    }

    #[derive(Default)]
    struct TestSftp {
        did_list: bool,
        mode: Option<u32>,
    }

    impl TestSftp {
        fn file_attrs(&self, name: &str) -> FileAttributes {
            let mut attrs = FileAttributes::empty();
            attrs.permissions = Some(if name == "link" {
                0o120777
            } else {
                self.mode.unwrap_or(0o100644)
            });
            attrs
        }

        fn ok(id: u32) -> russh_sftp::protocol::Status {
            russh_sftp::protocol::Status {
                id,
                status_code: StatusCode::Ok,
                error_message: String::new(),
                language_tag: String::new(),
            }
        }
    }

    impl russh_sftp::server::Handler for TestSftp {
        type Error = russh_sftp::protocol::StatusCode;
        fn unimplemented(&self) -> Self::Error {
            russh_sftp::protocol::StatusCode::OpUnsupported
        }
        async fn realpath(
            &mut self,
            id: u32,
            path: String,
        ) -> Result<russh_sftp::protocol::Name, Self::Error> {
            assert_eq!(path, ".");
            Ok(russh_sftp::protocol::Name {
                id,
                files: vec![russh_sftp::protocol::File::dummy("/gateway-test")],
            })
        }

        async fn opendir(
            &mut self,
            id: u32,
            path: String,
        ) -> Result<russh_sftp::protocol::Handle, Self::Error> {
            if path != "/gateway-test" {
                return Err(StatusCode::NoSuchFile);
            }
            self.did_list = false;
            Ok(russh_sftp::protocol::Handle {
                id,
                handle: "directory".into(),
            })
        }

        async fn readdir(
            &mut self,
            id: u32,
            handle: SftpHandle,
        ) -> Result<russh_sftp::protocol::Name, Self::Error> {
            assert_eq!(handle.as_bytes(), b"directory");
            if self.did_list {
                return Err(StatusCode::Eof);
            }
            self.did_list = true;
            Ok(russh_sftp::protocol::Name {
                id,
                files: ["file", "link", "unsupported", "unknown"]
                    .into_iter()
                    .map(|name| russh_sftp::protocol::File {
                        filename: name.into(),
                        longname: name.into(),
                        attrs: self.file_attrs(name),
                    })
                    .collect(),
            })
        }

        async fn close(
            &mut self,
            id: u32,
            _handle: SftpHandle,
        ) -> Result<russh_sftp::protocol::Status, Self::Error> {
            Ok(Self::ok(id))
        }

        async fn lstat(
            &mut self,
            id: u32,
            path: String,
        ) -> Result<russh_sftp::protocol::Attrs, Self::Error> {
            match path.as_str() {
                "/gateway-test/file" | "/gateway-test/link" => Ok(russh_sftp::protocol::Attrs {
                    id,
                    attrs: self.file_attrs(path.rsplit('/').next().unwrap()),
                }),
                "/gateway-test/denied" => Err(StatusCode::PermissionDenied),
                "/gateway-test/unsupported" => Err(StatusCode::OpUnsupported),
                "/gateway-test/unknown" => Ok(russh_sftp::protocol::Attrs {
                    id,
                    attrs: FileAttributes::empty(),
                }),
                "/gateway-test/sub" => self.stat(id, "/gateway-test".into()).await,
                _ => Err(StatusCode::NoSuchFile),
            }
        }

        async fn stat(
            &mut self,
            id: u32,
            path: String,
        ) -> Result<russh_sftp::protocol::Attrs, Self::Error> {
            if path != "/gateway-test" {
                return Err(StatusCode::NoSuchFile);
            }
            let mut attrs = FileAttributes::empty();
            attrs.permissions = Some(0o40755);
            Ok(russh_sftp::protocol::Attrs { id, attrs })
        }

        async fn readlink(
            &mut self,
            id: u32,
            path: String,
        ) -> Result<russh_sftp::protocol::Name, Self::Error> {
            assert_eq!(path, "/gateway-test/link");
            Ok(russh_sftp::protocol::Name {
                id,
                files: vec![russh_sftp::protocol::File::dummy("file")],
            })
        }

        async fn setstat(
            &mut self,
            id: u32,
            path: String,
            attrs: FileAttributes,
        ) -> Result<russh_sftp::protocol::Status, Self::Error> {
            assert_eq!(path, "/gateway-test/file");
            assert!(attrs.size.is_none() && attrs.uid.is_none() && attrs.gid.is_none());
            assert!(attrs.atime.is_none() && attrs.mtime.is_none());
            self.mode = attrs.permissions;
            Ok(Self::ok(id))
        }
    }

    async fn local_server() -> (u16, String, Arc<AtomicU32>, tokio::task::JoinHandle<()>) {
        local_server_with_stalled_auth(false).await
    }

    async fn local_server_with_stalled_auth(
        stall_auth: bool,
    ) -> (u16, String, Arc<AtomicU32>, tokio::task::JoinHandle<()>) {
        local_server_with_options(stall_auth, test_key(7).public_key().clone(), true).await
    }

    async fn local_server_with_options(
        stall_auth: bool,
        authorized_key: PublicKey,
        rsa_sha2: bool,
    ) -> (u16, String, Arc<AtomicU32>, tokio::task::JoinHandle<()>) {
        let key = test_key(42);
        let fingerprint = key.public_key().fingerprint(HashAlg::Sha256).to_string();
        let mut config = test_server_config(key);
        config.auth_rejection_time = Duration::ZERO;
        config.auth_rejection_time_initial = Some(Duration::ZERO);
        if !rsa_sha2 {
            config.preferred.key =
                std::borrow::Cow::Owned(vec![Algorithm::Ed25519, Algorithm::Rsa { hash: None }]);
        }
        let config = Arc::new(config);
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let port = listener.local_addr().unwrap().port();
        let authentications = Arc::new(AtomicU32::new(0));
        let handler = TestServer {
            authentications: authentications.clone(),
            stall_auth,
            authorized_key,
            channels: HashMap::new(),
        };
        let task = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            if let Ok(session) = server::run_stream(config, socket, handler).await {
                let _ = session.await;
            }
        });
        (port, fingerprint, authentications, task)
    }

    #[derive(Debug, PartialEq)]
    enum TerminalEvent {
        Opening,
        Pty(u32, u32),
        Shell,
        Resize(u32, u32),
        Data(Vec<u8>),
        Exec,
        DockerExec(String),
    }

    struct TerminalServer {
        events: mpsc::UnboundedSender<TerminalEvent>,
        allow_open: Arc<Notify>,
    }

    struct DockerTerminalServer {
        terminal: TerminalServer,
        exit_code: u32,
        startup_failure: Option<(bool, Vec<u8>)>,
    }

    impl server::Handler for DockerTerminalServer {
        type Error = russh::Error;

        async fn auth_password(
            &mut self,
            user: &str,
            password: &str,
        ) -> Result<server::Auth, Self::Error> {
            self.terminal.auth_password(user, password).await
        }

        async fn channel_open_session(
            &mut self,
            channel: russh::Channel<server::Msg>,
            reply: server::ChannelOpenHandle,
            session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            self.terminal
                .channel_open_session(channel, reply, session)
                .await
        }

        async fn pty_request(
            &mut self,
            channel: russh::ChannelId,
            term: &str,
            cols: u32,
            rows: u32,
            width: u32,
            height: u32,
            modes: &[(russh::Pty, u32)],
            session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            self.terminal
                .pty_request(channel, term, cols, rows, width, height, modes, session)
                .await
        }

        async fn shell_request(
            &mut self,
            channel: russh::ChannelId,
            session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            self.terminal.shell_request(channel, session).await
        }

        async fn exec_request(
            &mut self,
            channel: russh::ChannelId,
            data: &[u8],
            session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            let command = String::from_utf8(data.to_vec()).unwrap();
            self.terminal
                .events
                .send(TerminalEvent::DockerExec(command.clone()))
                .unwrap();
            session.channel_success(channel)?;
            if command.contains("PAGA_DOCKER_TERMINAL_V1") {
                session.data(
                    channel,
                    b"PAGA_DOCKER_TERMINAL_V1\n/usr/bin/docker\n/bin/sh\n\n0\n".to_vec(),
                )?;
                session.exit_status_request(channel, 0)?;
                session.eof(channel)?;
                session.close(channel)?;
            } else if let Some((stderr, diagnostic)) = &self.startup_failure {
                if *stderr {
                    session.extended_data(channel, 1, diagnostic.clone())?;
                } else {
                    session.data(channel, diagnostic.clone())?;
                }
                session.exit_status_request(channel, self.exit_code)?;
                session.eof(channel)?;
                session.close(channel)?;
            } else {
                session.data(channel, b"container$ ".to_vec())?;
            }
            Ok(())
        }

        async fn data(
            &mut self,
            channel: russh::ChannelId,
            data: &[u8],
            session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            if data == b"\x04" {
                session.exit_status_request(channel, self.exit_code)?;
            }
            self.terminal.data(channel, data, session).await
        }

        async fn window_change_request(
            &mut self,
            channel: russh::ChannelId,
            cols: u32,
            rows: u32,
            width: u32,
            height: u32,
            session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            self.terminal
                .window_change_request(channel, cols, rows, width, height, session)
                .await
        }
    }

    impl server::Handler for TerminalServer {
        type Error = russh::Error;

        async fn auth_password(&mut self, _: &str, _: &str) -> Result<server::Auth, Self::Error> {
            Ok(server::Auth::Accept)
        }

        async fn channel_open_session(
            &mut self,
            _: russh::Channel<server::Msg>,
            reply: server::ChannelOpenHandle,
            _: &mut server::Session,
        ) -> Result<(), Self::Error> {
            self.events.send(TerminalEvent::Opening).unwrap();
            self.allow_open.notified().await;
            reply.accept().await;
            Ok(())
        }

        async fn pty_request(
            &mut self,
            _: russh::ChannelId,
            _: &str,
            cols: u32,
            rows: u32,
            _: u32,
            _: u32,
            _: &[(russh::Pty, u32)],
            _: &mut server::Session,
        ) -> Result<(), Self::Error> {
            self.events.send(TerminalEvent::Pty(cols, rows)).unwrap();
            Ok(())
        }

        async fn shell_request(
            &mut self,
            channel: russh::ChannelId,
            session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            self.events.send(TerminalEvent::Shell).unwrap();
            session.data(channel, b"test$ ".to_vec())?;
            Ok(())
        }

        async fn data(
            &mut self,
            channel: russh::ChannelId,
            data: &[u8],
            session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            self.events
                .send(TerminalEvent::Data(data.to_vec()))
                .unwrap();
            if data == b"\x04" {
                // 模拟退出时仍未结束的同步更新，由客户端 finish 释放末帧。
                session.data(channel, b"\x1b[?2026h-final".to_vec())?;
                session.eof(channel)?;
                session.close(channel)?;
            } else if data == b"tail -f test.log\r" {
                session.data(channel, b"\r\nburst-start\r\n".to_vec())?;
                // Send more packets than the russh receive queue can hold, and
                // more lines than the terminal can keep in scrollback.
                let packet = b"log line\r\n".repeat(128);
                for _ in 0..128 {
                    session.data(channel, packet.clone())?;
                }
                session.data(channel, b"burst-end\x1b[6n".to_vec())?;
            } else {
                session.data(channel, data.to_vec())?;
            }
            Ok(())
        }

        async fn exec_request(
            &mut self,
            channel: russh::ChannelId,
            command: &[u8],
            session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            self.events.send(TerminalEvent::Exec).unwrap();
            // Reply to the full and the lightweight status command separately.
            // Never execute commands received by the loopback test server.
            let body = if command == status_sample_command((true, true)).as_bytes() {
                "PAGASHELL_STATUS_ARCHITECTURE\naarch64\n\
                 PAGASHELL_STATUS_FILESYSTEMS\n/dev/sda1 1000 400 500 44% /\n\
                 PAGASHELL_STATUS_UPTIME\n100\nPAGASHELL_STATUS_CPU\ncpu 100 0 0 900 0 0 0 0\n"
            } else {
                assert_eq!(command, status_sample_command((false, false)).as_bytes());
                "PAGASHELL_STATUS_UPTIME\n102\nPAGASHELL_STATUS_CPU\ncpu 150 0 0 1050 0 0 0 0\n"
            };
            let sample = format!(
                "PAGASHELL_STATUS_OS\nLinux\n{body}PAGASHELL_STATUS_MEMORY\n\
                 MemTotal: 1000 kB\nMemAvailable: 500 kB\nPAGASHELL_STATUS_END\n"
            );
            session.channel_success(channel)?;
            session.data(channel, sample.into_bytes())?;
            session.exit_status_request(channel, 0)?;
            session.eof(channel)?;
            session.close(channel)?;
            Ok(())
        }

        async fn window_change_request(
            &mut self,
            _: russh::ChannelId,
            cols: u32,
            rows: u32,
            _: u32,
            _: u32,
            _: &mut server::Session,
        ) -> Result<(), Self::Error> {
            self.events.send(TerminalEvent::Resize(cols, rows)).unwrap();
            Ok(())
        }
    }

    fn frame_has_char(frame: &TerminalFrame, ch: char) -> bool {
        frame.lines.iter().any(|line| {
            line.cells
                .as_chunks::<4>()
                .0
                .iter()
                .any(|cell| cell[3] & 0x1fffff == ch as u32)
        })
    }

    fn frame_text(frame: &TerminalFrame) -> String {
        frame
            .lines
            .iter()
            .flat_map(|line| line.cells.as_chunks::<4>().0.iter())
            .filter_map(|cell| char::from_u32(cell[3] & 0x1fffff))
            .filter(|c| *c != '\0')
            .collect()
    }

    async fn next_terminal_event(
        events: &mut mpsc::UnboundedReceiver<TerminalEvent>,
    ) -> TerminalEvent {
        tokio::time::timeout(Duration::from_secs(2), events.recv())
            .await
            .expect("SSH server did not receive terminal dimensions")
            .unwrap()
    }

    struct StatusServer {
        output: Vec<u8>,
        exit_code: u32,
        command: String,
        hang: bool,
    }

    impl server::Handler for StatusServer {
        type Error = russh::Error;

        async fn auth_password(&mut self, _: &str, _: &str) -> Result<server::Auth, Self::Error> {
            Ok(server::Auth::Accept)
        }

        async fn channel_open_session(
            &mut self,
            _: russh::Channel<server::Msg>,
            reply: server::ChannelOpenHandle,
            _: &mut server::Session,
        ) -> Result<(), Self::Error> {
            reply.accept().await;
            Ok(())
        }

        async fn exec_request(
            &mut self,
            channel: russh::ChannelId,
            command: &[u8],
            session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            assert_eq!(command, self.command.as_bytes());
            session.channel_success(channel)?;
            if self.hang {
                return Ok(());
            }
            session.data(channel, self.output.clone())?;
            session.exit_status_request(channel, self.exit_code)?;
            session.eof(channel)?;
            session.close(channel)?;
            Ok(())
        }

        async fn pty_request(
            &mut self,
            _: russh::ChannelId,
            _: &str,
            _: u32,
            _: u32,
            _: u32,
            _: u32,
            _: &[(russh::Pty, u32)],
            _: &mut server::Session,
        ) -> Result<(), Self::Error> {
            panic!("status collection must not request an interactive PTY");
        }
    }

    #[tokio::test]
    async fn status_collection_uses_a_separate_exec_channel_and_checks_exit_and_output_limit() {
        for (output, exit_code, expected_error) in [
            (b"PAGASHELL_STATUS_OS\nLinux\n".to_vec(), 0, None),
            (
                b"sensitive stderr must not be surfaced".to_vec(),
                1,
                Some("无法获取服务状态，请检查远端系统及读取权限"),
            ),
            (vec![b'x'; 512 * 1024 + 1], 0, Some("服务状态数据过大")),
        ] {
            let config = Arc::new(test_server_config(test_key(42)));
            let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
                .await
                .unwrap();
            let port = listener.local_addr().unwrap().port();
            let expected = output.clone();
            let task = tokio::spawn(async move {
                let (socket, _) = listener.accept().await.unwrap();
                let session = server::run_stream(
                    config,
                    socket,
                    StatusServer {
                        output,
                        exit_code,
                        command: status_sample_command((true, true)),
                        hang: false,
                    },
                )
                .await
                .unwrap();
                let _ = session.await;
            });
            let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
            let id = ssh_authenticate(
                handshake.session_id,
                handshake.fingerprint,
                "test".into(),
                "test-only".into(),
            )
            .await
            .unwrap();
            // 注册的交互 shell 队列不会被状态采集使用或关闭。
            let (tx, mut rx) = mpsc::channel(4);
            SESSIONS.lock().await.get_mut(&id).unwrap().shell_tx = Some(tx);
            let result = ssh_read_server_status(id).await;
            if let Some(message) = expected_error {
                assert_eq!(result.unwrap_err().to_string(), message);
            } else {
                assert_eq!(result.unwrap().as_bytes(), expected);
                // 再次采样创建新通道，关闭上一条采集通道不影响认证连接。
                assert_eq!(
                    ssh_read_server_status(id).await.unwrap().as_bytes(),
                    expected
                );
            }
            assert!(rx.try_recv().is_err());
            ssh_write(id, b"vim\n".to_vec()).await.unwrap();
            assert!(matches!(rx.recv().await, Some(ShellCmd::Data(data)) if data == b"vim\n"));
            ssh_disconnect(id).await.unwrap();
            task.abort();
        }
    }

    #[test]
    fn status_sample_cache_refreshes_storage_without_reusing_runtime_counters() {
        let mut cache = StatusSampleCache::default();
        let now = tokio::time::Instant::now();
        let first = "PAGASHELL_STATUS_OS\nLinux\nPAGASHELL_STATUS_ARCHITECTURE\naarch64\nPAGASHELL_STATUS_UPTIME\n900\nPAGASHELL_STATUS_FILESYSTEMS\nold disk data\nPAGASHELL_STATUS_END\n";
        assert_eq!(cache.plan(now), (true, true));
        assert_eq!(cache.merge(first.into(), (true, true), now).unwrap(), first);

        let later = now + Duration::from_secs(3);
        let quick =
            "PAGASHELL_STATUS_OS\nLinux\nPAGASHELL_STATUS_UPTIME\n903\nPAGASHELL_STATUS_END\n";
        assert_eq!(cache.plan(later), (false, false));
        let output = cache.merge(quick.into(), (false, false), later).unwrap();
        assert!(output.contains("UPTIME\n903"));
        assert!(!output.contains("UPTIME\n900"));
        assert!(
            output.contains("ARCHITECTURE\naarch64\nPAGASHELL_STATUS_FILESYSTEMS\nold disk data\n")
        );
        let next_storage = now + STATUS_STORAGE_INTERVAL;
        assert_eq!(cache.plan(next_storage), (false, true));
        let refresh = quick.replace(
            "PAGASHELL_STATUS_END",
            "PAGASHELL_STATUS_FILESYSTEMS\nnew disk data\nPAGASHELL_STATUS_END",
        );
        let output = cache.merge(refresh, (false, true), next_storage).unwrap();
        assert!(output.contains("FILESYSTEMS\nnew disk data"));
        assert!(!output.contains("old disk data"));
    }

    pub(super) async fn process_test_connection(
        handler: impl server::Handler<Error = russh::Error> + Send + 'static,
    ) -> (u32, JoinHandle<()>) {
        exec_test_connection(handler, None).await
    }

    pub(in crate::api) async fn mosh_test_connection(
        ip: IpAddr,
        output: Vec<u8>,
        code: u32,
        command: String,
    ) -> (u32, JoinHandle<()>) {
        exec_test_connection(
            StatusServer {
                output,
                exit_code: code,
                command,
                hang: false,
            },
            Some(ip),
        )
        .await
    }

    async fn exec_test_connection(
        handler: impl server::Handler<Error = russh::Error> + Send + 'static,
        mosh_ip: Option<IpAddr>,
    ) -> (u32, JoinHandle<()>) {
        let config = Arc::new(test_server_config(test_key(42)));
        let ip = mosh_ip.unwrap_or_else(|| std::net::Ipv4Addr::LOCALHOST.into());
        let listener = tokio::net::TcpListener::bind((ip, 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let task = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let session = server::run_stream(config, socket, handler).await.unwrap();
            let _ = session.await;
        });
        let handshake = if mosh_ip.is_some() {
            mosh_handshake(ip.to_string(), port).await.unwrap()
        } else {
            ssh_handshake("127.0.0.1".into(), port).await.unwrap()
        };
        let id = ssh_authenticate(
            handshake.session_id,
            handshake.fingerprint,
            "test".into(),
            "test-only".into(),
        )
        .await
        .unwrap();
        (id, task)
    }

    #[tokio::test]
    async fn docker_terminal_preflight_failures_are_reported_through_the_output_error_channel() {
        for (code, output, message) in [
            (80, "", "容器中未找到可用的 bash 或 sh"),
            (77, "", "没有权限获取 Docker 信息"),
            (75, "", "Docker 执行容器终端失败（退出码 75）"),
            (75, "PAGA_DOCKER_TERMINAL_FAILURE_V1\n127\n", "容器内命令未找到，无法启动 bash 或 sh（退出码 127）"),
            (75, "PAGA_DOCKER_TERMINAL_FAILURE_V1\n127\nprivate runtime failure", "容器内命令未找到，无法启动 bash 或 sh（退出码 127）"),
            (75, "PAGA_DOCKER_TERMINAL_FAILURE_V1\n126\nOCI runtime exec failed: exec: \"/bin/sh\": stat /bin/sh: no such file or directory", "容器中未找到可用的 bash 或 sh"),
            (77, "PAGA_DOCKER_TERMINAL_FAILURE_V1\n126\nOCI runtime exec failed: exec: \"/bin/sh\": permission denied", "容器中的 bash 或 sh 没有执行权限"),
        ] {
            let (id, task) = process_test_connection(StatusServer {
                output: output.as_bytes().to_vec(),
                exit_code: code,
                command: format!(
                    "{} paga-docker-terminal 'aabbccddeeff'",
                    server_status_command(include_str!("docker_terminal_prepare.sh"))
                ),
                hang: false,
            })
            .await;
            let (frames_tx, mut frames) = mpsc::unbounded_channel();
            let (errors_tx, mut errors) = mpsc::unbounded_channel();
            start_docker_terminal_output(
                id,
                "aabbccddeeff",
                80,
                24,
                ShellOutput {
                    core: Box::new(TerminalCore::new(80, 24, 100)),
                    emit: Box::new(move |frame| frames_tx.send(frame).is_ok()),
                },
                Arc::new(move |error| {
                    errors_tx.send(error.to_string()).unwrap();
                }),
            )
            .await;
            assert_eq!(errors.recv().await.as_deref(), Some(message));
            assert!(
                errors.recv().await.is_none(),
                "one failure must produce one error event"
            );
            assert!(
                frames.recv().await.is_none(),
                "preflight failure must not emit terminal frames"
            );
            assert!(SESSIONS.lock().await.get(&id).unwrap().shell_task.is_none());
            ssh_disconnect(id).await.unwrap();
            task.abort();
        }
    }

    #[tokio::test]
    async fn docker_queries_use_separate_channels_for_all_resources_and_details() {
        use crate::api::docker::{
            docker_command, ssh_read_docker_details, ssh_read_docker_resources, DockerResourceKind,
        };
        for kind in [
            DockerResourceKind::Container,
            DockerResourceKind::Image,
            DockerResourceKind::Network,
            DockerResourceKind::Volume,
        ] {
            for details in [false, true] {
                let resource_id = if matches!(kind, DockerResourceKind::Volume) {
                    "app_data".to_owned()
                } else {
                    "a".repeat(64)
                };
                let (id, task) = process_test_connection(StatusServer {
                    output: b"{\"id\":\"test\"}".to_vec(),
                    exit_code: 0,
                    command: docker_command(kind, details.then_some(resource_id.as_str())).unwrap(),
                    hang: false,
                })
                .await;
                let (tx, mut rx) = mpsc::channel(4);
                SESSIONS.lock().await.get_mut(&id).unwrap().shell_tx = Some(tx);
                for _ in 0..2 {
                    let output = if details {
                        ssh_read_docker_details(id, kind, resource_id.clone()).await
                    } else {
                        ssh_read_docker_resources(id, kind).await
                    };
                    assert_eq!(output.unwrap(), "{\"id\":\"test\"}");
                }
                assert!(rx.try_recv().is_err());
                ssh_write(id, b"vim\n".to_vec()).await.unwrap();
                assert!(matches!(rx.recv().await, Some(ShellCmd::Data(data)) if data == b"vim\n"));
                ssh_disconnect(id).await.unwrap();
                task.abort();
            }
        }
    }

    struct DockerLogServer {
        streaming: Option<russh::ChannelId>,
        closed: mpsc::UnboundedSender<()>,
    }

    impl server::Handler for DockerLogServer {
        type Error = russh::Error;

        async fn auth_password(&mut self, _: &str, _: &str) -> Result<server::Auth, Self::Error> {
            Ok(server::Auth::Accept)
        }

        async fn channel_open_session(
            &mut self,
            _: russh::Channel<server::Msg>,
            reply: server::ChannelOpenHandle,
            _: &mut server::Session,
        ) -> Result<(), Self::Error> {
            reply.accept().await;
            Ok(())
        }

        async fn exec_request(
            &mut self,
            channel: russh::ChannelId,
            command: &[u8],
            session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            session.channel_success(channel)?;
            if command == server_status_command(include_str!("docker_access.sh")).as_bytes() {
                session.data(channel, b"PAGA_DOCKER_ACCESS_V1\n/usr/bin/docker\nunix:///var/run/docker.sock\n0\n/fixture\n1.45\n".to_vec())?;
                session.exit_status_request(channel, 0)?;
                session.close(channel)?;
            } else {
                assert_eq!(
                    command,
                    server_status_command("exec '/usr/bin/docker' logs --follow --tail 200 --timestamps -- 0123456789ab </dev/null").as_bytes()
                );
                self.streaming = Some(channel);
                session.data(channel, b"first line\n".to_vec())?;
                session.extended_data(channel, 1, b"stderr line\n".to_vec())?;
            }
            Ok(())
        }

        async fn channel_close(
            &mut self,
            channel: russh::ChannelId,
            _: &mut server::Session,
        ) -> Result<(), Self::Error> {
            if self.streaming == Some(channel) {
                self.streaming = None;
                let _ = self.closed.send(());
            }
            Ok(())
        }
    }

    #[tokio::test]
    async fn docker_log_channel_streams_separately_and_releases_pending_reads() {
        use crate::api::docker::{
            ssh_close_docker_logs, ssh_open_docker_logs, stream_logs_for_test,
        };

        let (closed, mut closures) = mpsc::unbounded_channel();
        let (id, task) = process_test_connection(DockerLogServer {
            streaming: None,
            closed,
        })
        .await;
        assert!(ssh_open_docker_logs(id, "0123456789ab;invalid".into())
            .await
            .is_err());

        for disconnect in [false, true] {
            let logs = ssh_open_docker_logs(id, "0123456789ab".into())
                .await
                .unwrap();
            let (send, mut receive) = mpsc::unbounded_channel();
            let mut pending = tokio::spawn(stream_logs_for_test(logs, move |bytes| {
                send.send(bytes).is_ok()
            }));
            assert_eq!(
                tokio::time::timeout(Duration::from_secs(1), receive.recv())
                    .await
                    .unwrap()
                    .unwrap(),
                b"first line\nstderr line\n"
            );
            assert!(
                tokio::time::timeout(Duration::from_millis(20), &mut pending)
                    .await
                    .is_err()
            );
            if disconnect {
                ssh_disconnect(id).await.unwrap();
            } else {
                ssh_close_docker_logs(logs).await;
                assert!(
                    tokio::time::timeout(Duration::from_secs(1), closures.recv())
                        .await
                        .unwrap()
                        .is_some()
                );
            }
            tokio::time::timeout(Duration::from_secs(1), pending)
                .await
                .unwrap()
                .unwrap()
                .unwrap();
            stream_logs_for_test(logs, |_| panic!("stream was already closed"))
                .await
                .unwrap();
        }
        task.abort();
    }

    #[tokio::test]
    async fn docker_errors_and_output_limits_do_not_close_the_authenticated_session() {
        use crate::api::docker::{
            docker_command, ssh_read_docker_details, ssh_read_docker_resources, DockerResourceKind,
        };
        for (details, code, size, error) in [
            (false, 64, 10, "Docker 管理仅支持 Linux 和 macOS"),
            (false, 70, 10, "Docker 未运行"),
            (true, 70, 10, "Docker 未运行"),
            (false, 77, 10, "没有权限获取 Docker 信息"),
            (true, 77, 10, "没有权限获取 Docker 信息"),
            (false, 75, 10, "无法读取 Docker，请重试"),
            (false, 74, 10, "Docker 数据过大，请减少远端资源后重试"),
            (true, 78, 10, "Docker 资源可能已移除，请刷新后重试"),
            (true, 1, 10, "无法读取 Docker 详情，请重试"),
            (
                false,
                0,
                2 * 1024 * 1024 + 1,
                "Docker 数据过大，请减少远端资源后重试",
            ),
            (
                true,
                0,
                256 * 1024 + 1,
                "Docker 数据过大，请减少远端资源后重试",
            ),
        ] {
            let kind = DockerResourceKind::Container;
            let resource_id = "a".repeat(64);
            let (id, task) = process_test_connection(StatusServer {
                output: vec![b'x'; size],
                exit_code: code,
                command: docker_command(kind, details.then_some(resource_id.as_str())).unwrap(),
                hang: false,
            })
            .await;
            let result = if details {
                ssh_read_docker_details(id, kind, resource_id).await
            } else {
                ssh_read_docker_resources(id, kind).await
            };
            assert_eq!(result.unwrap_err().to_string(), error);
            assert!(SESSIONS.lock().await.contains_key(&id));
            ssh_disconnect(id).await.unwrap();
            task.abort();
        }
    }

    #[tokio::test]
    async fn docker_query_timeout_keeps_the_authenticated_session() {
        use crate::api::docker::{docker_command, ssh_read_docker_resources, DockerResourceKind};
        let kind = DockerResourceKind::Container;
        let (id, task) = process_test_connection(StatusServer {
            output: Vec::new(),
            exit_code: 0,
            command: docker_command(kind, None).unwrap(),
            hang: true,
        })
        .await;
        assert_eq!(
            ssh_read_docker_resources(id, kind)
                .await
                .unwrap_err()
                .to_string(),
            "Docker 查询超时，请重试"
        );
        assert!(SESSIONS.lock().await.contains_key(&id));
        ssh_disconnect(id).await.unwrap();
        task.abort();
    }

    #[tokio::test(start_paused = true)]
    async fn docker_query_deadline_includes_waiting_for_the_session_registry() {
        use crate::api::docker::{ssh_read_docker_resources, DockerResourceKind};
        let registry = SESSIONS.lock().await;
        let entered = Arc::new(Notify::new());
        let ready = entered.clone();
        let query = tokio::spawn(async move {
            ready.notify_one();
            ssh_read_docker_resources(u32::MAX, DockerResourceKind::Container).await
        });
        entered.notified().await;
        tokio::time::advance(Duration::from_secs(8)).await;
        assert_eq!(
            query.await.unwrap().unwrap_err().to_string(),
            "Docker 查询超时，请重试"
        );
        drop(registry);
    }

    struct DelayedStatusServer {
        delay: Duration,
        inner: StatusServer,
    }

    impl server::Handler for DelayedStatusServer {
        type Error = russh::Error;

        async fn auth_password(&mut self, _: &str, _: &str) -> Result<server::Auth, Self::Error> {
            Ok(server::Auth::Accept)
        }

        async fn channel_open_session(
            &mut self,
            _: russh::Channel<server::Msg>,
            reply: server::ChannelOpenHandle,
            _: &mut server::Session,
        ) -> Result<(), Self::Error> {
            tokio::time::sleep(self.delay).await;
            reply.accept().await;
            Ok(())
        }

        async fn exec_request(
            &mut self,
            channel: russh::ChannelId,
            command: &[u8],
            session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            server::Handler::exec_request(&mut self.inner, channel, command, session).await
        }
    }

    #[tokio::test]
    async fn docker_channel_open_and_read_share_one_total_deadline() {
        use crate::api::docker::{docker_command, ssh_read_docker_resources, DockerResourceKind};
        let kind = DockerResourceKind::Container;
        let (id, task) = process_test_connection(DelayedStatusServer {
            delay: Duration::from_secs(6),
            inner: StatusServer {
                output: Vec::new(),
                exit_code: 0,
                command: docker_command(kind, None).unwrap(),
                hang: true,
            },
        })
        .await;
        let started = std::time::Instant::now();
        let result = ssh_read_docker_resources(id, kind).await;
        let elapsed = started.elapsed();
        assert_eq!(result.unwrap_err().to_string(), "Docker 查询超时，请重试");
        assert!(
            elapsed < Duration::from_secs(11),
            "query reset its deadline after opening: {elapsed:?}"
        );
        assert!(SESSIONS.lock().await.contains_key(&id));
        ssh_disconnect(id).await.unwrap();
        task.abort();
    }

    #[tokio::test]
    async fn crontab_uses_ssh_stdin_and_keeps_the_terminal_untouched() {
        use crate::api::crontab::{ssh_read_crontab, ssh_write_crontab};
        const BEFORE: &str = "# 旧任务\n";
        const AFTER: &str = "# 旧任务\n@daily echo 'hello world'\n";

        struct CronServer(Vec<u8>);
        impl server::Handler for CronServer {
            type Error = russh::Error;

            async fn auth_password(
                &mut self,
                _: &str,
                _: &str,
            ) -> Result<server::Auth, Self::Error> {
                Ok(server::Auth::Accept)
            }

            async fn channel_open_session(
                &mut self,
                _: russh::Channel<server::Msg>,
                reply: server::ChannelOpenHandle,
                _: &mut server::Session,
            ) -> Result<(), Self::Error> {
                reply.accept().await;
                Ok(())
            }

            async fn exec_request(
                &mut self,
                id: russh::ChannelId,
                command: &[u8],
                session: &mut server::Session,
            ) -> Result<(), Self::Error> {
                let cmd = std::str::from_utf8(command).unwrap();
                assert!(!cmd.contains("旧任务") && !cmd.contains("hello world"));
                assert!(cmd.contains("crontab -l"));
                session.channel_success(id)?;
                if cmd.ends_with(" read") {
                    Self::reply(id, session, BEFORE)?;
                } else {
                    assert!(cmd.ends_with(&format!(" write {} {}", BEFORE.len(), AFTER.len())));
                }
                Ok(())
            }

            async fn data(
                &mut self,
                _: russh::ChannelId,
                data: &[u8],
                _: &mut server::Session,
            ) -> Result<(), Self::Error> {
                self.0.extend_from_slice(data);
                Ok(())
            }

            async fn channel_eof(
                &mut self,
                id: russh::ChannelId,
                session: &mut server::Session,
            ) -> Result<(), Self::Error> {
                if !self.0.is_empty() {
                    assert_eq!(self.0, [BEFORE, AFTER].concat().as_bytes());
                    Self::reply(id, session, AFTER)?;
                }
                Ok(())
            }
        }
        impl CronServer {
            fn reply(
                id: russh::ChannelId,
                session: &mut server::Session,
                content: &str,
            ) -> Result<(), russh::Error> {
                session.data(
                    id,
                    format!(
                        "PAGASHELL_CRON\tuser\t2026-02-01T09:00:00\tUTC +0000\t{}\n{content}",
                        content.len()
                    )
                    .into_bytes(),
                )?;
                session.exit_status_request(id, 0)?;
                session.eof(id)?;
                session.close(id)?;
                Ok(())
            }
        }
        let (id, task) = process_test_connection(CronServer(Vec::new())).await;
        let (tx, mut rx) = mpsc::channel(4);
        SESSIONS.lock().await.get_mut(&id).unwrap().shell_tx = Some(tx);
        let snapshot = ssh_read_crontab(id).await.unwrap();
        assert_eq!(snapshot.content, BEFORE);
        let saved = ssh_write_crontab(id, snapshot.content, AFTER.into())
            .await
            .unwrap();
        assert_eq!(saved.content, AFTER);
        assert!(rx.try_recv().is_err());
        ssh_disconnect(id).await.unwrap();
        task.abort();
    }

    #[tokio::test]
    async fn network_ports_use_separate_readonly_channels_and_sanitize_failures() {
        use crate::api::network_ports::ssh_read_network_ports;
        let frame = b"PAGA_NETWORK_PORTS_V1\nACCESS LIMITED\nSS4\nSS6\nEND_PORTS\n";
        for (code, output, error) in [
            (0, frame.to_vec(), None),
            (
                0,
                [b"server greeting\n".as_slice(), frame, b"session notice\n"].concat(),
                None,
            ),
            (
                0,
                b"server greeting\nPAGA_NETWORK_PORTS_V1\nACCESS LIMITED\nSS4\n".to_vec(),
                Some("网络端口数据格式无效，请重试"),
            ),
            (
                0,
                [frame.as_slice(), frame].concat(),
                Some("网络端口数据格式无效，请重试"),
            ),
            (
                64,
                b"private diagnostic".to_vec(),
                Some("网络端口仅支持 Linux 和 macOS"),
            ),
            (
                69,
                Vec::new(),
                Some("未找到端口采集工具，请安装 ss 或 lsof"),
            ),
            (
                77,
                b"private permission diagnostic".to_vec(),
                Some("没有权限读取网络端口"),
            ),
            (
                0,
                vec![b'x'; 2 * 1024 * 1024 + 1],
                Some("网络端口数据过大，无法读取"),
            ),
        ] {
            let (id, task) = process_test_connection(StatusServer {
                output,
                exit_code: code,
                command: server_status_command(include_str!("network_ports.sh")),
                hang: false,
            })
            .await;
            let (tx, mut rx) = mpsc::channel(4);
            SESSIONS.lock().await.get_mut(&id).unwrap().shell_tx = Some(tx);
            let result = ssh_read_network_ports(id).await;
            if let Some(message) = error {
                assert_eq!(result.err().unwrap().to_string(), message);
            } else {
                let sample = result.unwrap();
                assert!(sample.limited);
                assert_eq!(sample.count, 0);
            }
            assert!(rx.try_recv().is_err());
            ssh_write(id, b"echo shell-still-open\n".to_vec())
                .await
                .unwrap();
            assert!(matches!(rx.recv().await, Some(ShellCmd::Data(_))));
            ssh_disconnect(id).await.unwrap();
            task.abort();
        }
    }

    #[tokio::test(start_paused = true)]
    async fn network_ports_deadline_includes_the_session_registry_lock() {
        use crate::api::network_ports::ssh_read_network_ports;
        let registry = SESSIONS.lock().await;
        let ready = Arc::new(Notify::new());
        let started = ready.clone();
        let request = tokio::spawn(async move {
            started.notify_one();
            ssh_read_network_ports(u32::MAX).await
        });
        ready.notified().await;
        tokio::time::advance(Duration::from_secs(8)).await;
        assert_eq!(
            request.await.unwrap().err().unwrap().to_string(),
            "网络端口查询超时，请重试"
        );
        drop(registry);
    }

    #[tokio::test]
    async fn process_commands_use_separate_exec_channels_and_check_limits_and_exit_status() {
        for (terminate, output, code, error) in [
            (false, b"PAGA_PROCESSES_V1\nTIME 10\nMEMORY 8192\nPROCESSES\n42 root 1.5 1 0:01 Fri Nov 6 14:20:00 2026 worker\nPAGA_PROCESSES_END\n".to_vec(), 0, None),
            (false, b"PAGA_PROCESSES_V1\n".to_vec(), 0, Some("进程数据格式无效")),
            (
                false,
                b"private platform diagnostic".to_vec(),
                1,
                Some("无法读取进程列表，请检查远端系统及权限"),
            ),
            (
                false,
                vec![b'x'; 4 * 1024 * 1024 + 1],
                0,
                Some("进程数据过大"),
            ),
            (true, Vec::new(), 0, None),
            (true, Vec::new(), 65, Some("进程已退出，请刷新列表")),
            (true, Vec::new(), 66, Some("进程已变化，请刷新后重试")),
            (
                true,
                b"private stderr".to_vec(),
                67,
                Some("无法结束进程，进程可能已退出或权限不足"),
            ),
        ] {
            let start = "Fri Nov 6 14:20:00 2026";
            let command = if terminate {
                terminate_process_command(42, start).unwrap()
            } else {
                server_status_command(include_str!("processes.sh"))
            };
            let (id, task) = process_test_connection(StatusServer {
                output,
                exit_code: code,
                command,
                hang: false,
            })
            .await;
            let (tx, mut rx) = mpsc::channel(4);
            SESSIONS.lock().await.get_mut(&id).unwrap().shell_tx = Some(tx);
            let result = if terminate {
                ssh_terminate_process(id, 42, start.into()).await.map(|_| 0)
            } else {
                ssh_read_processes(id, None).await.map(|sample| sample.count)
            };
            if let Some(message) = error {
                assert_eq!(result.unwrap_err().to_string(), message);
            } else if terminate {
                assert!(result.is_ok());
            } else {
                assert_eq!(result.unwrap(), 1);
                assert_eq!(ssh_read_processes(id, None).await.unwrap().count, 1);
            }
            assert!(rx.try_recv().is_err());
            ssh_write(id, b"echo terminal-still-open\n".to_vec())
                .await
                .unwrap();
            assert!(matches!(rx.recv().await, Some(ShellCmd::Data(_))));
            ssh_disconnect(id).await.unwrap();
            task.abort();
        }
    }

    #[tokio::test]
    async fn process_details_use_a_separate_readonly_channel_and_report_target_errors() {
        let start = "Fri Nov 6 14:20:00 2026";
        for (code, expected_error) in [
            (0, None),
            (64, Some("进程管理仅支持 Linux 和 macOS")),
            (65, Some("进程已退出，请刷新列表")),
            (66, Some("进程已变化，请刷新后重试")),
            (68, Some("无法读取进程详情，请检查进程状态和读取权限")),
        ] {
            let output = b"PAGA_PROCESS_DETAILS_V1\n1 0 root 1.0 2.0 1024 2048 S 0 1:05 0:03 Fri Nov 6 14:20:00 2026 worker\nPAGA_PROCESS_PATH\0/bin/worker\0\nPAGA_PROCESS_DETAILS_END\n".to_vec();
            let (id, task) = process_test_connection(StatusServer {
                output: output.clone(),
                exit_code: code,
                command: process_target_command(include_str!("process_details.sh"), 1, start)
                    .unwrap(),
                hang: false,
            })
            .await;
            let (tx, mut rx) = mpsc::channel(4);
            SESSIONS.lock().await.get_mut(&id).unwrap().shell_tx = Some(tx);
            let result = ssh_read_process_details(id, 1, start.into()).await;
            if let Some(message) = expected_error {
                assert_eq!(result.unwrap_err().to_string(), message);
            } else {
                assert_eq!(
                    result.unwrap().executable_path.as_deref(),
                    Some("/bin/worker")
                );
            }
            assert!(rx.try_recv().is_err());
            assert!(SESSIONS.lock().await.contains_key(&id));
            ssh_disconnect(id).await.unwrap();
            task.abort();
        }
    }

    #[tokio::test]
    async fn process_channel_timeout_does_not_close_the_authenticated_session() {
        let (id, task) = process_test_connection(StatusServer {
            output: Vec::new(),
            exit_code: 0,
            command: server_status_command(include_str!("processes.sh")),
            hang: true,
        })
        .await;
        assert_eq!(
            ssh_read_processes(id, None)
                .await
                .err()
                .unwrap()
                .to_string(),
            "进程操作超时"
        );
        assert!(SESSIONS.lock().await.contains_key(&id));
        ssh_disconnect(id).await.unwrap();
        task.abort();
    }

    #[test]
    fn process_termination_rejects_groups_system_pid_and_shell_input() {
        let start = "Fri Nov 6 14:20:00 2026";
        for pid in [0, 1, u32::MAX] {
            assert!(terminate_process_command(pid, start).is_err());
        }
        for pid in [0, u32::MAX] {
            assert!(
                process_target_command(include_str!("process_details.sh"), pid, start).is_err()
            );
        }
        assert!(process_target_command(include_str!("process_details.sh"), 1, start).is_ok());
        for input in [
            "",
            "Fri Nov 6 14:20:00 2026;id",
            "$(id)",
            "Fri Nov 6 'x' 2026",
            "Fri Nov 6 14:20:00 2026\n",
        ] {
            assert!(terminate_process_command(42, input).is_err());
            assert!(process_target_command(include_str!("process_details.sh"), 42, input).is_err());
        }
    }

    #[cfg(unix)]
    #[test]
    fn process_termination_checks_start_time_before_signalling_only_the_target_child() {
        struct ChildGuard(std::process::Child);
        impl Drop for ChildGuard {
            fn drop(&mut self) {
                let _ = self.0.kill();
                let _ = self.0.wait();
            }
        }
        let mut child = ChildGuard(
            std::process::Command::new("sleep")
                .arg("30")
                .spawn()
                .unwrap(),
        );
        let pid = child.0.id();
        let output = std::process::Command::new("ps")
            .env("LC_ALL", "C")
            .args(["-p", &pid.to_string(), "-o", "lstart="])
            .output()
            .unwrap();
        let start = String::from_utf8(output.stdout)
            .unwrap()
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ");
        let wrong = terminate_process_command(pid, "Fri Nov 6 14:20:00 1900").unwrap();
        let details_wrong = process_target_command(
            include_str!("process_details.sh"),
            pid,
            "Fri Nov 6 14:20:00 1900",
        )
        .unwrap();
        let mismatch = std::process::Command::new("sh")
            .args(["-c", &details_wrong])
            .output()
            .unwrap();
        assert_eq!(mismatch.status.code(), Some(66));
        let details =
            process_target_command(include_str!("process_details.sh"), pid, &start).unwrap();
        let sampled = std::process::Command::new("sh")
            .args(["-c", &details])
            .output()
            .unwrap();
        assert!(sampled.status.success());
        assert!(sampled
            .stdout
            .windows(b"PAGA_PROCESS_PATH\0/".len())
            .any(|part| part == b"PAGA_PROCESS_PATH\0/"));
        assert!(child.0.try_wait().unwrap().is_none());
        let mismatch = std::process::Command::new("sh")
            .args(["-c", &wrong])
            .output()
            .unwrap();
        assert_eq!(mismatch.status.code(), Some(66));
        assert!(child.0.try_wait().unwrap().is_none());
        let correct = terminate_process_command(pid, &start).unwrap();
        assert!(std::process::Command::new("sh")
            .args(["-c", &correct])
            .status()
            .unwrap()
            .success());
        assert!(!child.0.wait().unwrap().success());
    }

    #[tokio::test]
    async fn docker_terminal_startup_errors_keep_reasons_with_both_outputs_or_only_exit_code() {
        for (stderr, code, diagnostic, message) in [
            (false, 126, "OCI runtime exec failed: exec: \"/bin/sh\": stat /bin/sh: no such file or directory", "容器中未找到可用的 bash 或 sh"),
            (true, 126, "OCI runtime exec failed: exec: \"/bin/sh\": stat /bin/sh: no such file or directory", "容器中未找到可用的 bash 或 sh"),
            (false, 127, "", "容器内命令未找到，无法启动 bash 或 sh（退出码 127）"),
            (true, 127, "private runtime failure", "容器内命令未找到，无法启动 bash 或 sh（退出码 127）"),
        ] {
            let (events, _events_rx) = mpsc::unbounded_channel();
            let allow_open = Arc::new(Notify::new());
            let (id, server_task) = process_test_connection(DockerTerminalServer {
                terminal: TerminalServer {
                    events,
                    allow_open: allow_open.clone(),
                },
                exit_code: code,
                startup_failure: Some((stderr, diagnostic.as_bytes().to_vec())),
            })
            .await;
            let (frames_tx, mut frames) = mpsc::unbounded_channel();
            let (errors_tx, mut errors) = mpsc::unbounded_channel();
            allow_open.notify_one();
            start_shell_program(
                id,
                80,
                24,
                ShellOutput {
                    core: Box::new(TerminalCore::new(80, 24, 100)),
                    emit: Box::new(move |frame| frames_tx.send(frame).is_ok()),
                },
                ShellProgram::Docker("fixed-docker-terminal-command".into(), Box::new(move |code, diagnostic| {
                    errors_tx
                        .send(super::super::docker::docker_terminal_exec_error(
                            code,
                            &diagnostic,
                        ))
                        .unwrap();
                })),
            )
            .await
            .unwrap();
            let mut saw_diagnostic = false;
            let diagnostic_prefix: String = diagnostic.chars().take(24).collect();
            tokio::time::timeout(Duration::from_secs(2), async {
                while let Some(frame) = frames.recv().await {
                    saw_diagnostic |= !diagnostic_prefix.is_empty() && frame_text(&frame).contains(&diagnostic_prefix);
                    ssh_terminal_ack(id, frame.frame_id);
                }
            })
            .await
            .unwrap();
            assert_eq!(saw_diagnostic, !diagnostic.is_empty());
            assert_eq!(
                errors.recv().await.as_deref(),
                Some(message)
            );
            assert!(errors.recv().await.is_none());
            ssh_disconnect(id).await.unwrap();
            server_task.abort();
        }
    }

    #[tokio::test]
    async fn docker_terminal_uses_pty_exec_and_preserves_frames_input_resize_and_exit_errors() {
        for exit_code in [0, 80] {
            let (events_tx, mut events) = mpsc::unbounded_channel();
            let allow_open = Arc::new(Notify::new());
            let (id, server_task) = process_test_connection(DockerTerminalServer {
                terminal: TerminalServer {
                    events: events_tx,
                    allow_open: allow_open.clone(),
                },
                exit_code,
                startup_failure: None,
            })
            .await;
            allow_open.notify_one();
            let command = super::super::docker::docker_terminal_command(id, "aabbccddeeff")
                .await
                .unwrap();
            assert_eq!(
                next_terminal_event(&mut events).await,
                TerminalEvent::Opening
            );
            let TerminalEvent::DockerExec(preflight) = next_terminal_event(&mut events).await
            else {
                panic!("expected a preflight exec");
            };
            assert!(preflight.contains("PAGA_DOCKER_TERMINAL_V1"));
            assert!(preflight.ends_with("paga-docker-terminal 'aabbccddeeff'"));
            let (output_tx, mut output) = mpsc::unbounded_channel();
            let (errors_tx, mut errors) = mpsc::unbounded_channel();
            allow_open.notify_one();
            start_shell_program(
                id,
                80,
                24,
                ShellOutput {
                    core: Box::new(TerminalCore::new(80, 24, 100)),
                    emit: Box::new(move |frame| output_tx.send(frame).is_ok()),
                },
                ShellProgram::Docker(
                    command.clone(),
                    Box::new(move |code, _diagnostic| {
                        errors_tx.send(code).unwrap();
                    }),
                ),
            )
            .await
            .unwrap();
            assert_eq!(
                next_terminal_event(&mut events).await,
                TerminalEvent::Opening
            );
            assert_eq!(
                next_terminal_event(&mut events).await,
                TerminalEvent::Pty(80, 24)
            );
            assert_eq!(
                next_terminal_event(&mut events).await,
                TerminalEvent::DockerExec(command)
            );
            tokio::time::timeout(Duration::from_secs(2), async {
                loop {
                    let frame = output.recv().await.unwrap();
                    ssh_terminal_ack(id, frame.frame_id);
                    if frame_text(&frame).contains("container$") {
                        break;
                    }
                }
            })
            .await
            .unwrap();
            let input = "中文\r\x03".as_bytes().to_vec();
            ssh_write(id, input.clone()).await.unwrap();
            assert_eq!(
                next_terminal_event(&mut events).await,
                TerminalEvent::Data(input)
            );
            tokio::time::timeout(Duration::from_secs(2), async {
                loop {
                    let frame = output.recv().await.unwrap();
                    ssh_terminal_ack(id, frame.frame_id);
                    if frame_has_char(&frame, '中') {
                        break;
                    }
                }
            })
            .await
            .unwrap();
            ssh_resize(id, 110, 35).await.unwrap();
            assert_eq!(
                next_terminal_event(&mut events).await,
                TerminalEvent::Resize(110, 35)
            );
            tokio::time::timeout(Duration::from_secs(2), async {
                loop {
                    let frame = output.recv().await.unwrap();
                    ssh_terminal_ack(id, frame.frame_id);
                    if (frame.columns, frame.rows) == (110, 35) {
                        break;
                    }
                }
            })
            .await
            .unwrap();
            ssh_write(id, b"\x04".to_vec()).await.unwrap();
            assert_eq!(
                next_terminal_event(&mut events).await,
                TerminalEvent::Data(b"\x04".to_vec())
            );
            tokio::time::timeout(Duration::from_secs(2), async {
                while let Some(frame) = output.recv().await {
                    ssh_terminal_ack(id, frame.frame_id);
                }
            })
            .await
            .unwrap();
            assert_eq!(
                errors.recv().await,
                if exit_code == 0 {
                    None
                } else {
                    Some(exit_code)
                }
            );
            assert!(
                events.try_recv().is_err(),
                "must never request a host shell"
            );
            ssh_disconnect(id).await.unwrap();
            server_task.abort();
        }
    }

    #[tokio::test]
    async fn rust_terminal_shell_parses_output_replies_resizes_and_closes() {
        let config = Arc::new(test_server_config(test_key(42)));
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let port = listener.local_addr().unwrap().port();
        let (events_tx, mut events) = mpsc::unbounded_channel();
        let allow_open = Arc::new(Notify::new());
        let handler = TerminalServer {
            events: events_tx,
            allow_open: allow_open.clone(),
        };
        let server_task = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let session = server::run_stream(config, socket, handler).await.unwrap();
            let _ = session.await;
        });
        let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        let id = ssh_authenticate(
            handshake.session_id,
            handshake.fingerprint,
            "test".into(),
            "test-only".into(),
        )
        .await
        .unwrap();
        let (output_tx, mut output) = mpsc::unbounded_channel();
        allow_open.notify_one();
        start_shell_output(
            id,
            80,
            24,
            ShellOutput {
                core: Box::new(TerminalCore::new(80, 24, 100)),
                emit: Box::new(move |frame| output_tx.send(frame).is_ok()),
            },
        )
        .await
        .unwrap();
        assert_eq!(
            next_terminal_event(&mut events).await,
            TerminalEvent::Opening
        );
        assert_eq!(
            next_terminal_event(&mut events).await,
            TerminalEvent::Pty(80, 24)
        );
        assert_eq!(next_terminal_event(&mut events).await, TerminalEvent::Shell);
        let prompt = tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                let frame = output.recv().await.unwrap();
                ssh_terminal_ack(id, frame.frame_id);
                if frame_has_char(&frame, '$') {
                    break frame;
                }
            }
        })
        .await
        .unwrap();
        assert_eq!(prompt.cursor_x, 6);
        let input = "\x1b[31m中文\x1b[0m".as_bytes().to_vec();
        ssh_write(id, input.clone()).await.unwrap();
        assert_eq!(
            next_terminal_event(&mut events).await,
            TerminalEvent::Data(input)
        );
        let frame = tokio::time::timeout(Duration::from_secs(2), output.recv())
            .await
            .unwrap()
            .unwrap();
        ssh_terminal_ack(id, frame.frame_id);
        assert!(frame_has_char(&frame, '中'));
        ssh_resize(id, 120, 40).await.unwrap();
        assert_eq!(
            next_terminal_event(&mut events).await,
            TerminalEvent::Resize(120, 40)
        );
        let resized = tokio::time::timeout(Duration::from_secs(2), output.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!((resized.columns, resized.rows), (120, 40));
        ssh_write(id, b"\x1b[6n".to_vec()).await.unwrap();
        assert_eq!(
            next_terminal_event(&mut events).await,
            TerminalEvent::Data(b"\x1b[6n".to_vec())
        );
        assert_eq!(
            next_terminal_event(&mut events).await,
            TerminalEvent::Data(b"\x1b[1;11R".to_vec())
        );
        allow_open.notify_one();
        assert!(ssh_read_server_status(id).await.unwrap().contains("Linux"));
        assert_eq!(
            next_terminal_event(&mut events).await,
            TerminalEvent::Opening
        );
        assert_eq!(next_terminal_event(&mut events).await, TerminalEvent::Exec);
        ssh_disconnect(id).await.unwrap();
        tokio::time::timeout(Duration::from_secs(2), async {
            while output.recv().await.is_some() {}
        })
        .await
        .unwrap();
        server_task.abort();
    }

    #[tokio::test]
    async fn terminal_frames_round_trip_before_and_after_status_collection_and_close_output() {
        let config = Arc::new(test_server_config(test_key(42)));
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let port = listener.local_addr().unwrap().port();
        let (events_tx, mut events) = mpsc::unbounded_channel();
        let allow_open = Arc::new(Notify::new());
        let handler = TerminalServer {
            events: events_tx,
            allow_open: allow_open.clone(),
        };
        let server_task = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let session = server::run_stream(config, socket, handler).await.unwrap();
            let _ = session.await;
        });
        let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        let id = ssh_authenticate(
            handshake.session_id,
            handshake.fingerprint,
            "test".into(),
            "test-only".into(),
        )
        .await
        .unwrap();
        let (output_tx, mut output) = mpsc::unbounded_channel();
        allow_open.notify_one();
        start_shell_output(
            id,
            80,
            24,
            ShellOutput {
                core: Box::new(TerminalCore::new(80, 24, 100)),
                emit: Box::new(move |frame| output_tx.send(frame).is_ok()),
            },
        )
        .await
        .unwrap();
        assert_eq!(
            next_terminal_event(&mut events).await,
            TerminalEvent::Opening
        );
        assert_eq!(
            next_terminal_event(&mut events).await,
            TerminalEvent::Pty(80, 24)
        );
        assert_eq!(next_terminal_event(&mut events).await, TerminalEvent::Shell);
        tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                let frame = output.recv().await.unwrap();
                let prompt = frame_text(&frame).contains("test$");
                ssh_terminal_ack(id, frame.frame_id);
                if prompt {
                    assert_eq!(frame.cursor_x, 6);
                    break;
                }
            }
        })
        .await
        .unwrap();

        let mut previous = None;
        for input in ["echo 中文", " after status"] {
            ssh_write(id, input.as_bytes().to_vec()).await.unwrap();
            assert_eq!(
                next_terminal_event(&mut events).await,
                TerminalEvent::Data(input.as_bytes().to_vec())
            );
            let frame = tokio::time::timeout(Duration::from_secs(2), output.recv())
                .await
                .unwrap()
                .unwrap();
            assert!(frame_text(&frame).contains(input));
            ssh_terminal_ack(id, frame.frame_id);
            allow_open.notify_one();
            let refresh = previous.is_some();
            let sample = ssh_read_status_sample(id, previous).await.unwrap();
            assert_eq!(sample.system, "Linux");
            assert_eq!(sample.architecture.as_deref(), Some("aarch64"));
            if refresh {
                assert_eq!(sample.cpu_fraction, Some(0.25));
                assert!(sample.storage.is_none());
            } else {
                assert!(sample.cpu_fraction.is_none());
                assert_eq!(sample.storage.unwrap().filesystems[0].mount, "/");
            }
            previous = Some(sample.baseline);
            assert_eq!(
                next_terminal_event(&mut events).await,
                TerminalEvent::Opening
            );
            assert_eq!(next_terminal_event(&mut events).await, TerminalEvent::Exec);
        }
        ssh_write(id, vec![3]).await.unwrap();
        assert_eq!(
            next_terminal_event(&mut events).await,
            TerminalEvent::Data(vec![3])
        );
        ssh_disconnect(id).await.unwrap();
        assert!(
            tokio::time::timeout(Duration::from_secs(1), output.recv())
                .await
                .unwrap()
                .is_none(),
            "disconnect must release the terminal output stream"
        );
        server_task.abort();
    }

    #[test]
    fn status_command_normalizes_windows_checkout_line_endings() {
        let lf = include_str!("server_status.sh").replace("\r\n", "\n");
        let command = server_status_command(&lf.replace('\n', "\r\n"));
        assert!(!command.contains('\r'));
        assert_eq!(command, server_status_command(&lf));
    }

    #[cfg(unix)]
    #[test]
    fn status_command_executes_crlf_script_and_preserves_shell_quotes() {
        let command = server_status_command("set -e\r\nprintf '%s\\n' \"it's 中文\"\r\n");
        let output = std::process::Command::new("sh")
            .args(["-c", &command])
            .output()
            .unwrap();
        assert!(output.status.success());
        assert_eq!(output.stdout, "it's 中文\n".as_bytes());
    }

    #[tokio::test]
    async fn disconnect_does_not_wait_for_status_channel_open_or_a_full_shell_queue() {
        let config = Arc::new(test_server_config(test_key(42)));
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let port = listener.local_addr().unwrap().port();
        let (events_tx, mut events) = mpsc::unbounded_channel();
        let handler = TerminalServer {
            events: events_tx,
            allow_open: Arc::new(Notify::new()),
        };
        let server_task = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let session = server::run_stream(config, socket, handler).await.unwrap();
            let _ = session.await;
        });
        let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        let id = ssh_authenticate(
            handshake.session_id,
            handshake.fingerprint,
            "test".into(),
            "test-only".into(),
        )
        .await
        .unwrap();
        let mut status = tokio::spawn(ssh_read_server_status(id));
        assert_eq!(
            next_terminal_event(&mut events).await,
            TerminalEvent::Opening
        );
        let result = tokio::time::timeout(Duration::from_secs(1), ssh_disconnect(id)).await;
        let status_result = tokio::time::timeout(Duration::from_secs(1), &mut status).await;
        status.abort();
        server_task.abort();
        assert!(
            result.is_ok(),
            "disconnect waited for the status channel to open"
        );
        assert!(
            status_result.is_ok(),
            "status collection outlived the disconnected session"
        );
        assert!(!SESSIONS.lock().await.contains_key(&id));

        let (port, fingerprint, _, server_task) = local_server().await;
        let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        let id = ssh_authenticate(
            handshake.session_id,
            fingerprint,
            "test".into(),
            "test-only".into(),
        )
        .await
        .unwrap();
        let (tx, _rx) = mpsc::channel(1);
        tx.send(ShellCmd::Data(vec![b'x'])).await.unwrap();
        let shell_task = tokio::spawn(std::future::pending::<()>());
        let shell_abort = shell_task.abort_handle();
        {
            let mut sessions = SESSIONS.lock().await;
            let entry = sessions.get_mut(&id).unwrap();
            entry.shell_tx = Some(tx);
            entry.shell_task = Some(shell_task);
        }
        let result = tokio::time::timeout(Duration::from_secs(1), ssh_disconnect(id)).await;
        server_task.abort();
        assert!(
            result.is_ok(),
            "disconnect waited for space in the shell queue"
        );
        assert!(shell_abort.is_finished());
        assert!(!SESSIONS.lock().await.contains_key(&id));
    }

    #[tokio::test]
    async fn terminal_frames_merge_until_matching_ack_and_cancel_while_waiting() {
        let config = Arc::new(test_server_config(test_key(42)));
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let port = listener.local_addr().unwrap().port();
        let (events_tx, mut events) = mpsc::unbounded_channel();
        let allow_open = Arc::new(Notify::new());
        let handler = TerminalServer {
            events: events_tx,
            allow_open: allow_open.clone(),
        };
        let server_task = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let session = server::run_stream(config, socket, handler).await.unwrap();
            let _ = session.await;
        });
        let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        let id = ssh_authenticate(
            handshake.session_id,
            handshake.fingerprint,
            "test".into(),
            "test-only".into(),
        )
        .await
        .unwrap();
        let (output_tx, mut output) = mpsc::unbounded_channel();
        allow_open.notify_one();
        start_shell_output(
            id,
            80,
            24,
            ShellOutput {
                core: Box::new(TerminalCore::new(80, 24, 10000)),
                emit: Box::new(move |frame| output_tx.send(frame).is_ok()),
            },
        )
        .await
        .unwrap();
        for _ in 0..3 {
            next_terminal_event(&mut events).await; // Opening, Pty, Shell
        }
        // 收到提示符帧后故意不 ack，进入等待状态。
        let prompt = tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                let frame = output.recv().await.unwrap();
                if frame_has_char(&frame, '$') {
                    break frame;
                }
                ssh_terminal_ack(id, frame.frame_id);
            }
        })
        .await
        .unwrap();

        // 等待 ack 期间的多次回显只在 Rust 内累积。
        for key in ["a", "b", "c"] {
            ssh_write(id, key.as_bytes().to_vec()).await.unwrap();
            assert_eq!(
                next_terminal_event(&mut events).await,
                TerminalEvent::Data(key.as_bytes().to_vec())
            );
        }
        tokio::time::sleep(Duration::from_millis(350)).await;
        assert!(output.try_recv().is_err(), "frame sent before ack");
        ssh_terminal_ack(id, prompt.frame_id);
        let merged = tokio::time::timeout(Duration::from_secs(2), output.recv())
            .await
            .unwrap()
            .unwrap();
        assert!(frame_text(&merged).contains("test$ abc"));
        assert_eq!(merged.cursor_x, 9);
        // 合并帧只重绘提示符行，行序不变。
        assert_eq!((merged.trim_front, merged.keep_rows), (0, 24));
        assert!(merged.append_rows.is_empty());
        assert_eq!(merged.lines.len(), 1);

        // 旧 ack 不得释放新帧；等待超过旧 250ms 超时仍没有下一帧。
        ssh_write(id, b"d".to_vec()).await.unwrap();
        assert_eq!(
            next_terminal_event(&mut events).await,
            TerminalEvent::Data(b"d".to_vec())
        );
        ssh_terminal_ack(id, prompt.frame_id);
        assert!(
            tokio::time::timeout(Duration::from_millis(350), output.recv())
                .await
                .is_err()
        );
        ssh_terminal_ack(id, merged.frame_id);
        let late = tokio::time::timeout(Duration::from_secs(2), output.recv())
            .await
            .unwrap()
            .unwrap();
        assert!(frame_text(&late).contains("test$ abcd"));

        ssh_write(id, b"e".to_vec()).await.unwrap();
        assert_eq!(
            next_terminal_event(&mut events).await,
            TerminalEvent::Data(b"e".to_vec())
        );
        assert!(
            tokio::time::timeout(Duration::from_millis(50), output.recv())
                .await
                .is_err()
        );
        let follow = b"tail -f test.log\r";
        ssh_write(id, follow.to_vec()).await.unwrap();
        assert_eq!(
            next_terminal_event(&mut events).await,
            TerminalEvent::Data(follow.to_vec())
        );
        // The cursor position reply proves the whole output burst was read
        // without waiting for Dart. The input path must also remain responsive.
        let reply = tokio::time::timeout(Duration::from_secs(2), events.recv())
            .await
            .expect("SSH output stopped draining while a frame awaited ack");
        assert_eq!(reply, Some(TerminalEvent::Data(b"\x1b[24;10R".to_vec())));
        ssh_write(id, b"\x03".to_vec()).await.unwrap();
        assert_eq!(
            next_terminal_event(&mut events).await,
            TerminalEvent::Data(vec![3])
        );
        assert!(output.try_recv().is_err(), "burst escaped the ack gate");
        ssh_terminal_ack(id, late.frame_id);
        let last = tokio::time::timeout(Duration::from_secs(3), output.recv())
            .await
            .unwrap()
            .unwrap();
        let text = frame_text(&last);
        assert!(
            text.contains("burst-end"),
            "first frame must show the latest output"
        );
        assert!(!text.contains("burst-start"));
        assert_eq!(last.trim_front, 24);
        assert_eq!(last.keep_rows, 0);
        assert_eq!(last.append_rows.len(), 10_000 + 24);
        let shell_abort = SESSIONS.lock().await[&id]
            .shell_task
            .as_ref()
            .unwrap()
            .abort_handle();
        tokio::time::timeout(Duration::from_secs(1), ssh_disconnect(id))
            .await
            .unwrap()
            .unwrap();
        assert!(shell_abort.is_finished());
        // 会话关闭后的迟到 ack 不报错。
        ssh_terminal_ack(id, last.frame_id);
        assert!(!TERMINAL_ACKS.read().unwrap().contains_key(&id));
        server_task.abort();
    }

    #[tokio::test]
    async fn terminal_channel_close_waits_for_ack_before_emitting_final_frame() {
        let config = Arc::new(test_server_config(test_key(43)));
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let port = listener.local_addr().unwrap().port();
        let (events_tx, mut events) = mpsc::unbounded_channel();
        let allow_open = Arc::new(Notify::new());
        let handler = TerminalServer {
            events: events_tx,
            allow_open: allow_open.clone(),
        };
        let server_task = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let session = server::run_stream(config, socket, handler).await.unwrap();
            let _ = session.await;
        });
        let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        let id = ssh_authenticate(
            handshake.session_id,
            handshake.fingerprint,
            "test".into(),
            "test-only".into(),
        )
        .await
        .unwrap();
        let (output_tx, mut output) = mpsc::unbounded_channel();
        allow_open.notify_one();
        start_shell_output(
            id,
            80,
            24,
            ShellOutput {
                core: Box::new(TerminalCore::new(80, 24, 100)),
                emit: Box::new(move |frame| output_tx.send(frame).is_ok()),
            },
        )
        .await
        .unwrap();
        for _ in 0..3 {
            next_terminal_event(&mut events).await;
        }
        let prompt = tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                let frame = output.recv().await.unwrap();
                if frame_has_char(&frame, '$') {
                    break frame;
                }
                ssh_terminal_ack(id, frame.frame_id);
            }
        })
        .await
        .unwrap();
        ssh_write(id, b"\x04".to_vec()).await.unwrap();
        assert_eq!(
            next_terminal_event(&mut events).await,
            TerminalEvent::Data(b"\x04".to_vec())
        );
        assert!(
            tokio::time::timeout(Duration::from_millis(350), output.recv())
                .await
                .is_err()
        );

        ssh_terminal_ack(id, prompt.frame_id);
        let final_frame = tokio::time::timeout(Duration::from_secs(2), output.recv())
            .await
            .unwrap()
            .unwrap();
        assert!(frame_text(&final_frame).contains("test$ -final"));
        assert_ne!(final_frame.frame_id, prompt.frame_id);
        assert!(tokio::time::timeout(Duration::from_secs(2), output.recv())
            .await
            .unwrap()
            .is_none());
        ssh_terminal_ack(id, final_frame.frame_id);
        ssh_disconnect(id).await.unwrap();
        server_task.abort();
    }

    #[tokio::test]
    async fn terminal_resize_before_and_during_shell_start_reaches_remote_pty() {
        let config = Arc::new(test_server_config(test_key(42)));
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let port = listener.local_addr().unwrap().port();
        let (events_tx, mut events) = mpsc::unbounded_channel();
        let allow_open = Arc::new(Notify::new());
        let handler = TerminalServer {
            events: events_tx,
            allow_open: allow_open.clone(),
        };
        let server_task = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let session = server::run_stream(config, socket, handler).await.unwrap();
            let _ = session.await;
        });
        let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        let id = ssh_authenticate(
            handshake.session_id,
            handshake.fingerprint,
            "test".into(),
            "test-only".into(),
        )
        .await
        .unwrap();

        // Flutter 布局与 FRB 的异步调度可能先于 shell 启动调用。
        ssh_resize(id, 100, 30).await.unwrap();
        ssh_resize(id, 120, 40).await.unwrap();
        let starting = tokio::spawn(start_shell_output(
            id,
            80,
            24,
            ShellOutput {
                core: Box::new(TerminalCore::new(80, 24, 100)),
                emit: Box::new(|_| true),
            },
        ));
        assert_eq!(
            next_terminal_event(&mut events).await,
            TerminalEvent::Opening
        );
        // 模拟慢速 SSH 通道建立期间的多次窗口变化。
        ssh_resize(id, 140, 45).await.unwrap();
        ssh_resize(id, 160, 50).await.unwrap();
        allow_open.notify_one();
        tokio::time::timeout(Duration::from_secs(2), starting)
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(
            next_terminal_event(&mut events).await,
            TerminalEvent::Pty(120, 40)
        );
        assert_eq!(next_terminal_event(&mut events).await, TerminalEvent::Shell);
        assert_eq!(
            next_terminal_event(&mut events).await,
            TerminalEvent::Resize(160, 50)
        );

        ssh_resize(id, 180, 60).await.unwrap();
        assert_eq!(
            next_terminal_event(&mut events).await,
            TerminalEvent::Resize(180, 60)
        );
        ssh_disconnect(id).await.unwrap();
        assert!(ssh_resize(id, 200, 70).await.is_err());
        server_task.abort();
    }

    #[cfg(unix)]
    pub(super) mod ssh_agent_auth {
        use super::*;
        use russh::keys::agent::{
            client::AgentClient,
            server::{serve, Agent, MessageType},
        };

        #[derive(Clone, Default)]
        struct Requests {
            lists: Arc<AtomicU32>,
            signs: Arc<AtomicU32>,
        }

        impl Agent for Requests {
            async fn confirm_request(&self, request: MessageType) -> bool {
                match request {
                    MessageType::RequestKeys => self.lists.fetch_add(1, Ordering::SeqCst),
                    MessageType::Sign => self.signs.fetch_add(1, Ordering::SeqCst),
                    _ => return true,
                };
                true
            }
        }

        pub(in crate::api::ssh) struct TestAgent {
            _directory: tempfile::TempDir,
            pub(in crate::api::ssh) endpoint: String,
            requests: Requests,
            task: tokio::task::JoinHandle<()>,
        }

        impl TestAgent {
            pub(in crate::api::ssh) fn signatures(&self) -> u32 {
                self.requests.signs.load(Ordering::SeqCst)
            }

            pub(in crate::api::ssh) async fn start(keys: &[PrivateKey]) -> Self {
                let directory = tempfile::tempdir().unwrap();
                let path = directory.path().join("agent");
                let listener = tokio::net::UnixListener::bind(&path).unwrap();
                let requests = Requests::default();
                let task = tokio::spawn({
                    let requests = requests.clone();
                    async move {
                        let streams = futures_util::stream::poll_fn(move |cx| {
                            listener
                                .poll_accept(cx)
                                .map(|result| Some(result.map(|(stream, _)| stream)))
                        });
                        serve(streams, requests).await.unwrap();
                    }
                });
                let mut client = AgentClient::connect_uds(&path).await.unwrap();
                for key in keys {
                    client.add_identity(key, &[]).await.unwrap();
                }
                Self {
                    _directory: directory,
                    endpoint: path.to_str().unwrap().into(),
                    requests,
                    task,
                }
            }
        }

        impl Drop for TestAgent {
            fn drop(&mut self) {
                self.task.abort();
            }
        }

        #[tokio::test]
        async fn lists_public_keys_and_signs_with_the_selected_key() {
            let authorized = test_key(7);
            let selected = authorized
                .public_key()
                .fingerprint(HashAlg::Sha256)
                .to_string();
            let agent = TestAgent::start(&[test_key(8), authorized]).await;
            let listed = ssh_list_agent_keys(Some(agent.endpoint.clone()))
                .await
                .unwrap();
            assert_eq!(listed.len(), 2);
            assert!(listed
                .iter()
                .any(|key| key.fingerprint == selected && key.algorithm == "ssh-ed25519"));
            assert_eq!(agent.requests.signs.load(Ordering::SeqCst), 0);

            let (port, host_fingerprint, authentications, server) = local_server().await;
            let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
            assert_eq!(authentications.load(Ordering::SeqCst), 0);
            let id = ssh_authenticate_agent(
                handshake.session_id,
                host_fingerprint,
                "test".into(),
                Some(agent.endpoint.clone()),
                Some(selected),
            )
            .await
            .unwrap();
            assert_eq!(id, handshake.session_id);
            assert_eq!(agent.requests.lists.load(Ordering::SeqCst), 2);
            assert_eq!(agent.requests.signs.load(Ordering::SeqCst), 1);
            assert_eq!(authentications.load(Ordering::SeqCst), 2);
            assert!(!PENDING_SESSIONS.lock().await.contains_key(&id));
            assert!(SESSIONS.lock().await.contains_key(&id));
            ssh_disconnect(id).await.unwrap();
            server.abort();
        }

        #[tokio::test]
        async fn missing_selected_key_does_not_try_other_keys() {
            let agent = TestAgent::start(&[test_key(7)]).await;
            let (port, host_fingerprint, authentications, server) = local_server().await;
            let id = ssh_handshake("127.0.0.1".into(), port)
                .await
                .unwrap()
                .session_id;
            let missing = test_key(8)
                .public_key()
                .fingerprint(HashAlg::Sha256)
                .to_string();
            let error = ssh_authenticate_agent(
                id,
                host_fingerprint,
                "test".into(),
                Some(agent.endpoint.clone()),
                Some(missing),
            )
            .await
            .unwrap_err();
            assert_eq!(error.to_string(), "SSH Agent 中找不到指定指纹的密钥");
            assert_eq!(agent.requests.lists.load(Ordering::SeqCst), 1);
            assert_eq!(agent.requests.signs.load(Ordering::SeqCst), 0);
            assert_eq!(authentications.load(Ordering::SeqCst), 0);
            assert!(!PENDING_SESSIONS.lock().await.contains_key(&id));
            assert!(!SESSIONS.lock().await.contains_key(&id));
            server.abort();
        }

        #[tokio::test]
        async fn mismatched_host_does_not_query_the_local_agent() {
            let agent = TestAgent::start(&[test_key(7)]).await;
            let (port, _, authentications, server) = local_server().await;
            let id = ssh_handshake("127.0.0.1".into(), port)
                .await
                .unwrap()
                .session_id;
            let error = ssh_authenticate_agent(
                id,
                "SHA256:wrong".into(),
                "test".into(),
                Some(agent.endpoint.clone()),
                None,
            )
            .await
            .unwrap_err();
            assert_eq!(error.to_string(), "主机指纹不匹配，已拒绝认证");
            assert_eq!(agent.requests.lists.load(Ordering::SeqCst), 0);
            assert_eq!(agent.requests.signs.load(Ordering::SeqCst), 0);
            assert_eq!(authentications.load(Ordering::SeqCst), 0);
            assert!(!PENDING_SESSIONS.lock().await.contains_key(&id));
            assert!(!SESSIONS.lock().await.contains_key(&id));
            server.abort();
        }
    }

    #[tokio::test]
    async fn encrypted_private_key_authenticates_with_a_signature_on_the_verified_connection() {
        let (port, fingerprint, authentications, task) = local_server().await;
        let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        assert_eq!(authentications.load(Ordering::SeqCst), 0);
        let id = ssh_authenticate_private_key(
            handshake.session_id,
            fingerprint,
            "test".into(),
            encrypted_openssh(&test_key(7)),
            Some("test-passphrase".into()),
        )
        .await
        .unwrap();
        assert_eq!(id, handshake.session_id);
        assert_eq!(authentications.load(Ordering::SeqCst), 2);
        assert!(!PENDING_SESSIONS.lock().await.contains_key(&id));
        assert!(SESSIONS.lock().await.contains_key(&id));
        ssh_disconnect(id).await.unwrap();
        task.abort();
    }

    #[tokio::test]
    async fn rejected_private_key_removes_the_connection_and_returns_a_safe_error() {
        let (port, fingerprint, authentications, task) = local_server().await;
        let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        let id = handshake.session_id;
        let error = ssh_authenticate_private_key(
            id,
            fingerprint,
            "test".into(),
            openssh(&test_key(8)),
            None,
        )
        .await
        .unwrap_err();
        assert_eq!(
            error.to_string(),
            "私钥认证失败，请检查用户名及服务器 authorized_keys 配置"
        );
        assert_eq!(authentications.load(Ordering::SeqCst), 2);
        assert!(!PENDING_SESSIONS.lock().await.contains_key(&id));
        assert!(!SESSIONS.lock().await.contains_key(&id));
        task.abort();
    }

    #[tokio::test]
    async fn wrong_fingerprint_rejects_private_key_auth_before_decoding_or_sending_any_key() {
        let (port, _, authentications, task) = local_server().await;
        let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        let id = handshake.session_id;
        let error = ssh_authenticate_private_key(
            id,
            "SHA256:wrong".into(),
            "test".into(),
            "invalid-sensitive-key".into(),
            None,
        )
        .await
        .unwrap_err();
        assert_eq!(error.to_string(), "主机指纹不匹配，已拒绝认证");
        assert_eq!(authentications.load(Ordering::SeqCst), 0);
        assert!(!PENDING_SESSIONS.lock().await.contains_key(&id));
        assert!(!SESSIONS.lock().await.contains_key(&id));
        task.abort();
    }

    #[tokio::test]
    async fn invalid_private_key_never_authenticates_and_removes_pending_connection() {
        let (port, fingerprint, authentications, task) = local_server().await;
        let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        let id = handshake.session_id;
        assert!(ssh_authenticate_private_key(
            id,
            fingerprint,
            "test".into(),
            "invalid-sensitive-key".into(),
            None
        )
        .await
        .is_err());
        assert_eq!(authentications.load(Ordering::SeqCst), 0);
        assert!(!PENDING_SESSIONS.lock().await.contains_key(&id));
        assert!(!SESSIONS.lock().await.contains_key(&id));
        task.abort();
    }

    #[tokio::test]
    async fn rsa_authentication_uses_sha2_and_refuses_legacy_sha1_only_servers() {
        let key =
            decode_secret_key(include_str!("../../tests/fixtures/rsa_test_key"), None).unwrap();
        for rsa_sha2 in [true, false] {
            let (port, fingerprint, authentications, task) =
                local_server_with_options(false, key.public_key().clone(), rsa_sha2).await;
            let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
            let id = handshake.session_id;
            let result =
                ssh_authenticate_private_key(id, fingerprint, "test".into(), openssh(&key), None)
                    .await;
            if rsa_sha2 {
                assert_eq!(result.unwrap(), id);
                assert_eq!(authentications.load(Ordering::SeqCst), 2);
                ssh_disconnect(id).await.unwrap();
            } else {
                assert_eq!(
                    result.unwrap_err().to_string(),
                    "服务器不支持 RSA SHA-2 签名，请使用 Ed25519 或 ECDSA 私钥"
                );
                assert_eq!(authentications.load(Ordering::SeqCst), 0);
            }
            assert!(!PENDING_SESSIONS.lock().await.contains_key(&id));
            assert!(!SESSIONS.lock().await.contains_key(&id));
            task.abort();
        }
    }

    #[tokio::test]
    async fn disconnect_cancels_signed_private_key_authentication_promptly() {
        let (port, fingerprint, authentications, task) = local_server_with_stalled_auth(true).await;
        let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        let id = handshake.session_id;
        let authentication = tokio::spawn(ssh_authenticate_private_key(
            id,
            fingerprint,
            "test".into(),
            openssh(&test_key(7)),
            None,
        ));
        tokio::time::timeout(Duration::from_secs(2), async {
            while authentications.load(Ordering::SeqCst) < 2 {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        })
        .await
        .unwrap();
        tokio::time::timeout(Duration::from_secs(1), ssh_disconnect(id))
            .await
            .unwrap()
            .unwrap();
        assert!(tokio::time::timeout(Duration::from_secs(1), authentication)
            .await
            .unwrap()
            .unwrap()
            .is_err());
        assert!(!PENDING_SESSIONS.lock().await.contains_key(&id));
        assert!(!SESSIONS.lock().await.contains_key(&id));
        task.abort();
    }

    #[tokio::test]
    async fn handshake_cannot_authenticate_or_open_channels_until_verified() {
        let (port, fingerprint, authentications, task) = local_server().await;
        let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        assert_eq!(handshake.fingerprint, fingerprint);
        assert_eq!(handshake.key_type, "ssh-ed25519");
        assert_eq!(authentications.load(Ordering::SeqCst), 0);
        assert!(open_sftp(handshake.session_id).await.is_err());

        let id = ssh_authenticate(
            handshake.session_id,
            fingerprint,
            "test".into(),
            "secret".into(),
        )
        .await
        .unwrap();
        assert_eq!(id, handshake.session_id);
        assert_eq!(authentications.load(Ordering::SeqCst), 1);
        assert!(!PENDING_SESSIONS.lock().await.contains_key(&id));
        assert!(SESSIONS.lock().await.contains_key(&id));
        ssh_disconnect(id).await.unwrap();
        task.abort();
    }

    #[tokio::test]
    async fn rekey_preserves_the_verified_connection() {
        let (port, fingerprint, authentications, task) = local_server().await;
        let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        let id = ssh_authenticate(
            handshake.session_id,
            fingerprint,
            "test".into(),
            "secret".into(),
        )
        .await
        .unwrap();
        let handle = SESSIONS.lock().await[&id].handle.clone();
        tokio::time::timeout(Duration::from_secs(5), async {
            let handle = handle.read().await;
            handle.rekey_soon().await.unwrap();
            handle.send_ping().await.unwrap();
        })
        .await
        .unwrap();
        assert_eq!(authentications.load(Ordering::SeqCst), 1);
        ssh_disconnect(id).await.unwrap();
        task.abort();
    }

    #[tokio::test]
    async fn sftp_modes_and_symlinks_use_single_path_metadata_requests() {
        let (port, fingerprint, _, server) = local_server().await;
        let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        let id = ssh_authenticate(
            handshake.session_id,
            fingerprint,
            "test".into(),
            "secret".into(),
        )
        .await
        .unwrap();
        let entries = sftp_list_dir(id, "/gateway-test".into()).await.unwrap();
        assert_eq!(entries[0].permissions, Some(0o644));
        assert!(entries[1].is_symlink && !entries[1].is_dir);
        assert_eq!(entries[1].symlink_target.as_deref(), Some("file"));
        for (name, expected) in [
            ("file", Some(false)),
            ("link", Some(false)),
            ("sub", Some(true)),
            ("missing", None),
            ("unsupported", Some(false)),
            ("unknown", Some(false)),
        ] {
            assert_eq!(
                sftp_target_is_dir(id, format!("/gateway-test/{name}"))
                    .await
                    .unwrap(),
                expected
            );
        }
        for name in ["denied", "missing/child"] {
            assert!(sftp_target_is_dir(id, format!("/gateway-test/{name}"))
                .await
                .is_err());
        }
        assert!(sftp_chmod(id, "/gateway-test/link".into(), 0o600)
            .await
            .is_err());
        assert!(sftp_chmod(id, "/gateway-test/file".into(), 0o100750)
            .await
            .is_err());
        sftp_chmod(id, "/gateway-test/file".into(), 0o750)
            .await
            .unwrap();
        let entries = sftp_list_dir(id, "/gateway-test".into()).await.unwrap();
        assert_eq!(entries[0].permissions, Some(0o750));
        assert_eq!(entries[1].permissions, Some(0o777));
        ssh_disconnect(id).await.unwrap();
        server.abort();
    }

    #[tokio::test]
    async fn sftp_closed_handle_reports_reconnect_and_fresh_connection_works() {
        let (port, fingerprint, _, server) = local_server().await;
        let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        let id = ssh_authenticate(
            handshake.session_id,
            fingerprint,
            "test".into(),
            "secret".into(),
        )
        .await
        .unwrap();
        assert_eq!(
            sftp_canonicalize(id, ".".into()).await.unwrap(),
            "/gateway-test"
        );
        let cache = SESSIONS.lock().await[&id].sftp_metadata.clone();
        let first = cache.lock().await.as_ref().unwrap().clone();
        assert_eq!(
            sftp_canonicalize(id, ".".into()).await.unwrap(),
            "/gateway-test"
        );
        assert!(Arc::ptr_eq(&first, cache.lock().await.as_ref().unwrap()));
        first.set_timeout(1);
        first.close().await.unwrap();
        assert!(sftp_canonicalize(id, ".".into()).await.is_err());
        assert!(cache.lock().await.is_none());
        assert_eq!(
            sftp_canonicalize(id, ".".into()).await.unwrap(),
            "/gateway-test"
        );
        assert!(!Arc::ptr_eq(&first, cache.lock().await.as_ref().unwrap()));
        // 模拟事件循环退出，但注册表仍持有原句柄的断线状态。
        let handle = SESSIONS.lock().await.get(&id).unwrap().handle.clone();
        handle
            .read()
            .await
            .disconnect(russh::Disconnect::ByApplication, "test", "en")
            .await
            .unwrap();
        tokio::time::timeout(Duration::from_secs(2), async {
            while !handle.read().await.is_closed() {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        })
        .await
        .unwrap();
        assert_eq!(
            sftp_canonicalize(id, ".".into())
                .await
                .unwrap_err()
                .to_string(),
            SSH_CONNECTION_CLOSED
        );
        ssh_disconnect(id).await.unwrap();
        assert!(!SESSIONS.lock().await.contains_key(&id));
        server.abort();

        let (port, fingerprint, _, server) = local_server().await;
        let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        let replacement = ssh_authenticate(
            handshake.session_id,
            fingerprint,
            "test".into(),
            "secret".into(),
        )
        .await
        .unwrap();
        assert_ne!(replacement, id);
        assert_eq!(
            sftp_canonicalize(replacement, ".".into()).await.unwrap(),
            "/gateway-test"
        );
        ssh_disconnect(replacement).await.unwrap();
        server.abort();
    }

    #[tokio::test]
    async fn wrong_fingerprint_never_sends_password_and_removes_pending_connection() {
        let (port, _, authentications, task) = local_server().await;
        let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        assert!(ssh_authenticate(
            handshake.session_id,
            "SHA256:wrong".into(),
            "test".into(),
            "secret".into()
        )
        .await
        .is_err());
        assert_eq!(authentications.load(Ordering::SeqCst), 0);
        assert!(!PENDING_SESSIONS
            .lock()
            .await
            .contains_key(&handshake.session_id));
        assert!(!SESSIONS.lock().await.contains_key(&handshake.session_id));
        task.abort();
    }

    #[tokio::test]
    async fn cancelled_handshake_cannot_be_authenticated() {
        let (port, fingerprint, authentications, task) = local_server().await;
        let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        ssh_disconnect(handshake.session_id).await.unwrap();
        assert!(ssh_authenticate(
            handshake.session_id,
            fingerprint,
            "test".into(),
            "secret".into()
        )
        .await
        .is_err());
        assert_eq!(authentications.load(Ordering::SeqCst), 0);
        task.abort();
    }

    #[tokio::test]
    async fn disconnect_cancels_in_flight_authentication_promptly() {
        let (port, fingerprint, authentications, task) = local_server_with_stalled_auth(true).await;
        let handshake = ssh_handshake("127.0.0.1".into(), port).await.unwrap();
        let id = handshake.session_id;
        let authentication = tokio::spawn(ssh_authenticate(
            id,
            fingerprint,
            "test".into(),
            "secret".into(),
        ));
        tokio::time::timeout(Duration::from_secs(2), async {
            while authentications.load(Ordering::SeqCst) == 0 {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        })
        .await
        .unwrap();
        tokio::time::timeout(Duration::from_secs(1), ssh_disconnect(id))
            .await
            .unwrap()
            .unwrap();
        assert!(tokio::time::timeout(Duration::from_secs(1), authentication)
            .await
            .unwrap()
            .unwrap()
            .is_err());
        assert!(!PENDING_SESSIONS.lock().await.contains_key(&id));
        assert!(!SESSIONS.lock().await.contains_key(&id));
        task.abort();
    }

    #[tokio::test]
    async fn pinning_cannot_replace_the_initial_server_key() {
        let initial = test_key(1).public_key().clone().into();
        let replacement = test_key(2).public_key().clone().into();
        let mut handler = PinningHandler {
            x11: Default::default(),
            copy_sockets: sftp_auth::Gate::new(),
            key: Arc::new(Mutex::new(None)),
            remote_forwards: Default::default(),
        };
        assert!(handler.check_server_key(&initial).await.unwrap());
        assert!(handler.check_server_key(&initial).await.unwrap());
        assert!(!handler.check_server_key(&replacement).await.unwrap());
        assert_eq!(
            handler.key.lock().await.as_ref(),
            Some(&initial.public_key())
        );
    }
}
