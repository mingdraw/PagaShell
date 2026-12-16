//! RFC 4254 §6.3. Only an explicitly requested, accepted interactive shell can
//! authorize incoming X11 channels. The local cookie never crosses the SSH link.
mod display;

use std::fmt::Write;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;

use ring::rand::{SecureRandom, SystemRandom};
use russh::{client, Channel, ChannelMsg, ChannelOpenFailure};
use subtle::ConstantTimeEq;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::Semaphore;
use tokio::time::timeout;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

use crate::api::ssh::SshX11Status as Status;
use display::LocalDisplay;

const MAGIC: &[u8; 18] = b"MIT-MAGIC-COOKIE-1";
const SETUP_LEN: usize = 12 + 20 + 16; // header + padded protocol + cookie
const MAX_CHANNELS: usize = 32;
const OPEN_TIMEOUT: Duration = Duration::from_secs(5);
const WRITE_TIMEOUT: Duration = Duration::from_secs(5);
static REJECTIONS: LazyLock<Semaphore> = LazyLock::new(|| Semaphore::new(64));
type Cookie = Zeroizing<[u8; 16]>;
type Report = Box<dyn Fn(Status) + Send + Sync>;

pub(crate) async fn probe() -> Status {
    match LocalDisplay::discover().await {
        Ok(_) => Status::Ready,
        Err(status) => status,
    }
}

pub(crate) struct Request {
    report: Report,
    #[cfg(test)]
    display: Option<Result<LocalDisplay, Status>>,
}

impl Request {
    pub(crate) fn new(report: impl Fn(Status) + Send + Sync + 'static) -> Self {
        Self {
            report: Box::new(report),
            #[cfg(test)]
            display: None,
        }
    }

    #[cfg(test)]
    pub(crate) fn for_test(
        display: Result<(std::net::SocketAddr, [u8; 16]), Status>,
        report: impl Fn(Status) + Send + Sync + 'static,
    ) -> Self {
        Self {
            report: Box::new(report),
            display: Some(
                display.map(|(address, cookie)| LocalDisplay::test_server(address, cookie)),
            ),
        }
    }

    async fn negotiate(
        &mut self,
        channel: &mut Channel<client::Msg>,
    ) -> Result<(LocalDisplay, Cookie), Status> {
        #[cfg(test)]
        let display = match self.display.take() {
            Some(display) => display?,
            None => LocalDisplay::discover().await?,
        };
        #[cfg(not(test))]
        let display = LocalDisplay::discover().await?;
        let mut token = Zeroizing::new([0u8; 16]);
        SystemRandom::new()
            .fill(token.as_mut())
            .map_err(|_| Status::Unavailable)?;
        let mut hex = String::with_capacity(32);
        for byte in token.iter() {
            write!(hex, "{byte:02x}").unwrap();
        }

        // This is the first request on the new channel, so a PTY reply cannot
        // be mistaken for an X11 acknowledgement. Do not wait on the SSH event loop.
        timeout(OPEN_TIMEOUT, async {
            channel
                .request_x11(true, false, "MIT-MAGIC-COOKIE-1", hex, display.screen())
                .await
                .map_err(|_| Status::Unavailable)?;
            loop {
                match channel.wait().await {
                    Some(ChannelMsg::Success) => return Ok(()),
                    Some(ChannelMsg::Failure) => return Err(Status::ServerRejected),
                    None | Some(ChannelMsg::Close | ChannelMsg::Eof) => {
                        return Err(Status::Unavailable)
                    }
                    _ => {}
                }
            }
        })
        .await
        .map_err(|_| Status::Timeout)??;
        Ok((display, token))
    }
}

/// A separate gate is created for every SSH transport, including each jump host.
/// Stopping it releases the display and cookie even if the SSH shell stays open.
#[derive(Clone, Default)]
pub(crate) struct Gate {
    grant: Arc<Mutex<Option<Arc<Grant>>>>,
    stop: CancellationToken,
}

struct Grant {
    display: LocalDisplay,
    token: Cookie,
    capacity: Arc<Semaphore>,
    report: Report,
    last: Mutex<Status>,
}

/// The shell task owns the lease, including while a disconnect aborts the task.
pub(crate) struct Lease(Gate);

impl Drop for Lease {
    fn drop(&mut self) {
        self.0.stop();
    }
}

impl Gate {
    pub(crate) fn stop(&self) {
        self.stop.cancel();
        self.grant.lock().unwrap().take();
    }

    pub(crate) async fn request(
        &self,
        channel: &mut Channel<client::Msg>,
        mut request: Request,
    ) -> Option<Lease> {
        let result = tokio::select! {
            biased;
            _ = self.stop.cancelled() => return None,
            result = request.negotiate(channel) => result,
        };
        let (display, token) = match result {
            Ok(result) => result,
            Err(status) => {
                (request.report)(status);
                return None;
            }
        };
        let grant = Arc::new(Grant {
            display,
            token,
            capacity: Arc::new(Semaphore::new(MAX_CHANNELS)),
            report: request.report,
            last: Mutex::new(Status::Ready),
        });
        {
            let mut active = self.grant.lock().unwrap();
            if self.stop.is_cancelled() || active.is_some() {
                return None;
            }
            *active = Some(grant.clone());
        }
        (grant.report)(Status::Ready);
        Some(Lease(self.clone()))
    }

    pub(crate) fn incoming(&self, channel: Channel<client::Msg>, reply: client::ChannelOpenHandle) {
        let grant = self.grant.lock().unwrap().clone();
        let Some(grant) = grant.filter(|_| !self.stop.is_cancelled()) else {
            reject(reply, ChannelOpenFailure::AdministrativelyProhibited);
            return;
        };
        let Ok(slot) = grant.capacity.clone().try_acquire_owned() else {
            reject(reply, ChannelOpenFailure::ResourceShortage);
            return;
        };
        // The handler runs inside russh's shared event loop. Never wait here for
        // a setup packet, local socket, or X application to finish.
        let stop = self.stop.clone();
        tokio::spawn(async move {
            let _slot = slot;
            tokio::select! {
                biased;
                _ = stop.cancelled() => return,
                result = timeout(OPEN_TIMEOUT, reply.accept()) => {
                    if result.is_err() { return; }
                }
            }
            let mut peer = channel.into_stream();
            tokio::select! {
                biased;
                _ = stop.cancelled() => {}
                _ = grant.relay(&mut peer) => {}
            }
        });
    }
}

// russh also consumes the bounded reply queue on the handler's event loop.
// Never wait for that queue from inside a handler. At capacity the handle's
// Drop implementation makes a final nonblocking administrative rejection.
fn reject(reply: client::ChannelOpenHandle, reason: ChannelOpenFailure) {
    if let Ok(slot) = REJECTIONS.try_acquire() {
        tokio::spawn(async move {
            let _slot = slot;
            let _ = timeout(OPEN_TIMEOUT, reply.reject(reason)).await;
        });
    }
}

impl Grant {
    fn status(&self, next: Status) {
        let mut last = self.last.lock().unwrap();
        if *last != next {
            *last = next;
            (self.report)(next);
        }
    }

    async fn relay(&self, peer: &mut (impl AsyncRead + AsyncWrite + Unpin)) {
        // Do not contact any local service until the entire fixed-size setup
        // and the per-shell token have been verified. No peer-controlled lengths.
        let mut setup = Zeroizing::new([0u8; SETUP_LEN]);
        if !matches!(
            timeout(OPEN_TIMEOUT, peer.read_exact(setup.as_mut())).await,
            Ok(Ok(_))
        ) || !valid_setup(&setup, &self.token)
        {
            return;
        }
        let (mut socket, response) =
            match timeout(OPEN_TIMEOUT, self.display.connect(&mut setup)).await {
                Ok(Ok(connection)) => connection,
                _ => {
                    self.status(Status::Interrupted);
                    return;
                }
            };
        drop(setup);
        self.status(Status::Ready);
        if !matches!(
            timeout(OPEN_TIMEOUT, peer.write_all(&response)).await,
            Ok(Ok(()))
        ) {
            return;
        }
        let (peer_read, peer_write) = tokio::io::split(peer);
        let (local_read, local_write) = tokio::io::split(&mut socket);
        let _ = tokio::try_join!(
            relay_data(peer_read, local_write),
            relay_data(local_read, peer_write),
        );
    }
}

// Leave idle applications alone, but release a stalled channel before its
// unread packets can indefinitely block other work on the SSH connection.
async fn relay_data(
    mut reader: impl AsyncRead + Unpin,
    mut writer: impl AsyncWrite + Unpin,
) -> std::io::Result<()> {
    let mut buffer = vec![0; 32 * 1024];
    loop {
        let count = reader.read(&mut buffer).await?;
        if count == 0 {
            return timeout(WRITE_TIMEOUT, writer.shutdown()).await?;
        }
        timeout(WRITE_TIMEOUT, writer.write_all(&buffer[..count])).await??;
    }
}

fn valid_setup(packet: &[u8; SETUP_LEN], token: &[u8; 16]) -> bool {
    let decode = match packet[0] {
        b'l' => u16::from_le_bytes,
        b'B' => u16::from_be_bytes,
        _ => return false,
    };
    let word = |i: usize| decode([packet[i], packet[i + 1]]);
    word(2) == 11
        && word(4) == 0
        && usize::from(word(6)) == MAGIC.len()
        && word(8) == 16
        && &packet[12..12 + MAGIC.len()] == MAGIC
        && bool::from(packet[SETUP_LEN - 16..].ct_eq(token))
}

#[cfg(test)]
#[tokio::test(start_paused = true)]
async fn x11_stalled_writes_expire_but_idle_windows_stay_open() {
    let (mut source, input) = tokio::io::duplex(64);
    let (output, mut sink) = tokio::io::duplex(1);
    let task = tokio::spawn(relay_data(input, output));
    tokio::time::sleep(WRITE_TIMEOUT * 2).await;
    source.write_all(b"hello").await.unwrap();
    let mut first = [0; 1];
    sink.read_exact(&mut first).await.unwrap();
    assert_eq!(first, [b'h']);
    assert_eq!(
        task.await.unwrap().unwrap_err().kind(),
        std::io::ErrorKind::TimedOut
    );
}
