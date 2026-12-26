//! A private socket pair carries only SCM_RIGHTS offers. The other child
//! pipes carry typed control packets. No socket path, network port or
//! persistent file containing pixels is visible to another session.
use std::{
    io::{self, IoSlice, IoSliceMut},
    mem::{size_of, MaybeUninit},
    os::{
        fd::{AsFd, AsRawFd, FromRawFd, OwnedFd, RawFd},
        unix::net::{UnixDatagram, UnixStream},
    },
    ptr::NonNull,
    sync::{
        atomic::{AtomicU32, AtomicU64, Ordering},
        Arc, OnceLock,
    },
};

use anyhow::{ensure, Context, Result};
use rustix::{
    fs::{self, Mode},
    mm::{self, MapFlags, ProtFlags},
    net::{
        recvmsg, sendmsg, RecvAncillaryBuffer, RecvAncillaryMessage, RecvFlags,
        SendAncillaryBuffer, SendAncillaryMessage, SendFlags,
    },
    shm,
};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    process::Command,
};

use super::wire::{MapOffer, MAX_FRAME_BYTES};

const OFFERS: RawFd = 3;
static RECEIVER: OnceLock<UnixDatagram> = OnceLock::new();

pub(crate) struct WorkerJob {
    sender: Option<UnixDatagram>,
    counter: AtomicU64,
}

impl WorkerJob {
    pub(crate) fn prepare(
        command: &mut Command,
        desktop: bool,
    ) -> io::Result<(Self, Option<UnixDatagram>)> {
        let (sender, receiver) = if desktop {
            let (sender, receiver) = UnixDatagram::pair()?;
            sender.set_nonblocking(true)?;
            receiver.set_nonblocking(true)?;
            let fd = receiver.as_raw_fd();
            // Only async-signal-safe operations after fork. The parent retains
            // CLOEXEC on both ends. No unrelated child inherits this channel.
            unsafe {
                command.pre_exec(move || {
                    if libc::dup2(fd, OFFERS) < 0 || libc::fcntl(OFFERS, libc::F_SETFD, 0) < 0 {
                        return Err(io::Error::last_os_error());
                    }
                    Ok(())
                });
            }
            (Some(sender), Some(receiver))
        } else {
            (None, None)
        };
        Ok((
            Self {
                sender,
                counter: AtomicU64::new(1),
            },
            receiver,
        ))
    }

    fn share(&self, file: &impl AsFd) -> Result<u64> {
        let socket = self.sender.as_ref().context("会话进程未连接")?;
        let tag = self.counter.fetch_add(1, Ordering::Relaxed);
        let fds = [file.as_fd()];
        let mut storage = [MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(1))];
        let mut control = SendAncillaryBuffer::new(&mut storage);
        ensure!(
            control.push(SendAncillaryMessage::ScmRights(&fds)),
            "无法共享会话句柄"
        );
        let sent = sendmsg(
            socket,
            &[IoSlice::new(&tag.to_le_bytes())],
            &mut control,
            SendFlags::empty(),
        )?;
        ensure!(sent == 8, "无法共享会话句柄");
        Ok(tag)
    }
}

pub(super) fn initialize() -> Result<()> {
    // Duplicate before Tokio opens any descriptors. A manually launched child
    // without the private socket must not acquire a descriptor from its runtime.
    let fd = unsafe { libc::fcntl(OFFERS, libc::F_DUPFD_CLOEXEC, 4) };
    ensure!(fd >= 0, "会话进程缺少句柄通道");
    let socket = unsafe { UnixDatagram::from_raw_fd(fd) };
    socket.peer_addr()?;
    unsafe { libc::close(OFFERS) };
    socket.set_nonblocking(true)?;
    RECEIVER
        .set(socket)
        .map_err(|_| anyhow::anyhow!("会话进程重复初始化"))
}

fn receive(socket: &UnixDatagram, tag: u64) -> Result<OwnedFd> {
    // Offers are sent before the request. A cancelled poll can leave an
    // older offer queued, which must be dropped rather than reused.
    loop {
        let mut bytes = [0; 8];
        let mut storage = [MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(1))];
        let mut control = RecvAncillaryBuffer::new(&mut storage);
        let msg = recvmsg(
            socket,
            &mut [IoSliceMut::new(&mut bytes)],
            &mut control,
            RecvFlags::empty(),
        )?;
        let mut fd = None;
        for item in control.drain() {
            if let RecvAncillaryMessage::ScmRights(mut fds) = item {
                if fd.is_none() {
                    fd = fds.next();
                }
            }
        }
        ensure!(msg.bytes == 8, "会话进程句柄无效");
        let fd = fd.context("会话进程句柄无效")?;
        let received = u64::from_le_bytes(bytes);
        ensure!(received <= tag, "会话进程句柄不匹配");
        if received == tag {
            rustix::io::fcntl_setfd(&fd, rustix::io::FdFlags::CLOEXEC)?;
            return Ok(fd);
        }
    }
}

fn take(tag: u64) -> Result<OwnedFd> {
    receive(RECEIVER.get().context("会话进程未连接")?, tag)
}

pub(super) struct PendingTunnel {
    job: Arc<WorkerJob>,
    remote: UnixStream,
}

impl PendingTunnel {
    pub(super) fn share(self) -> Result<u64> {
        self.job.share(&self.remote)
    }
}

pub(super) struct PendingMapOffer {
    job: Arc<WorkerJob>,
    fd: Arc<OwnedFd>,
    capacity: usize,
}

impl PendingMapOffer {
    pub(super) fn share(self) -> Result<MapOffer> {
        Ok(MapOffer {
            handle: self.job.share(&*self.fd)?,
            capacity: self.capacity as u32,
        })
    }
}

pub(super) struct TunnelPipe(UnixStream, UnixStream);

impl TunnelPipe {
    pub(super) fn create() -> io::Result<Self> {
        let (local, remote) = UnixStream::pair()?;
        local.set_nonblocking(true)?;
        remote.set_nonblocking(true)?;
        Ok(Self(local, remote))
    }

    pub(super) async fn bridge(
        self,
        job: &Arc<WorkerJob>,
        mut upstream: impl AsyncRead + AsyncWrite + Unpin + Send + 'static,
    ) -> Result<(PendingTunnel, tokio::task::JoinHandle<()>)> {
        let mut local = tokio::net::UnixStream::from_std(self.0)?;
        let task = tokio::spawn(async move {
            let _ = tokio::io::copy_bidirectional(&mut upstream, &mut local).await;
        });
        Ok((
            PendingTunnel {
                job: Arc::clone(job),
                remote: self.1,
            },
            task,
        ))
    }
}

pub(super) fn accept_tunnel(tag: u64) -> Result<tokio::net::UnixStream> {
    Ok(tokio::net::UnixStream::from_std(UnixStream::from(take(
        tag,
    )?))?)
}

const HEADER: usize = size_of::<AtomicU32>();

struct Mapping {
    base: NonNull<u8>,
    capacity: usize,
}

// The frame mutex owns this view. A new poll starts only after the previous
// upload has finished, or after the old mapping has been retired.
unsafe impl Send for Mapping {}

impl Mapping {
    fn map(fd: &OwnedFd, capacity: usize) -> Result<Self> {
        ensure!(
            (1..=MAX_FRAME_BYTES).contains(&capacity),
            "桌面会话进程帧缓冲超限"
        );
        ensure!(
            fs::fstat(fd)?.st_size >= (HEADER + capacity) as i64,
            "桌面会话进程帧缓冲不足"
        );
        // The private unlinked object has a fixed length for its lifetime.
        let ptr = unsafe {
            mm::mmap(
                std::ptr::null_mut(),
                HEADER + capacity,
                ProtFlags::READ | ProtFlags::WRITE,
                MapFlags::SHARED,
                fd,
                0,
            )?
        };
        let base = NonNull::new(ptr.cast()).context("无法映射桌面会话帧缓冲")?;
        Ok(Self { base, capacity })
    }

    fn sequence(&self) -> &AtomicU32 {
        // mmap is page aligned and the header is always accessed atomically.
        unsafe { AtomicU32::from_ptr(self.base.as_ptr().cast()) }
    }

    fn pixels(&self) -> *mut u8 {
        unsafe { self.base.as_ptr().add(HEADER) }
    }
}

impl Drop for Mapping {
    fn drop(&mut self) {
        let _ = unsafe { mm::munmap(self.base.as_ptr().cast(), HEADER + self.capacity) };
    }
}

pub(super) struct FrameReader {
    fd: Arc<OwnedFd>,
    view: Mapping,
}

impl FrameReader {
    pub(super) fn new(capacity: usize) -> Result<Self> {
        ensure!(
            (1..=MAX_FRAME_BYTES).contains(&capacity),
            "桌面会话进程帧缓冲超限"
        );
        // Stay below macOS's short shm name limit. Unlink before resizing or
        // writing the first byte. Only the two private descriptors survive.
        let name = format!(
            "/paga{:016x}",
            getrandom::u64().map_err(|_| anyhow::anyhow!("无法创建帧缓冲"))?
        );
        let fd = shm::open(
            name.as_str(),
            shm::OFlags::CREATE | shm::OFlags::EXCL | shm::OFlags::RDWR,
            Mode::RUSR | Mode::WUSR,
        )?;
        shm::unlink(name.as_str())?;
        fs::ftruncate(&fd, (HEADER + capacity) as u64)?;
        let view = Mapping::map(&fd, capacity)?;
        Ok(Self {
            fd: Arc::new(fd),
            view,
        })
    }

    pub(super) fn capacity(&self) -> usize {
        self.view.capacity
    }

    pub(super) fn pending_offer(&self, job: &Arc<WorkerJob>) -> PendingMapOffer {
        PendingMapOffer {
            job: Arc::clone(job),
            fd: Arc::clone(&self.fd),
            capacity: self.capacity(),
        }
    }

    #[cfg(test)]
    pub(super) fn offer(&self, job: &WorkerJob) -> Result<MapOffer> {
        Ok(MapOffer {
            handle: job.share(&*self.fd)?,
            capacity: self.capacity() as u32,
        })
    }

    pub(super) fn pixels(&self, len: usize, sequence: u32) -> Result<&[u8]> {
        ensure!(
            len <= self.capacity() && sequence != 0,
            "桌面会话进程画面无效"
        );
        if len == 0 {
            return Ok(&[]);
        }
        ensure!(
            self.view.sequence().load(Ordering::Acquire) == sequence,
            "桌面会话进程画面未就绪"
        );
        // The caller holds the slot until this borrow ends. Cancellation
        // retires the complete mapping instead of reusing the buffer.
        Ok(unsafe { std::slice::from_raw_parts(self.view.pixels(), len) })
    }
}

pub(super) struct FrameWriter(Arc<std::sync::Mutex<Mapping>>);

struct SharedFrameDestination {
    mapping: Arc<std::sync::Mutex<Mapping>>,
    capacity: usize,
}

impl crate::desktop_frame::FrameDestination for SharedFrameDestination {
    fn capacity(&self) -> usize {
        self.capacity
    }

    fn publish_with(
        &mut self,
        len: usize,
        sequence: u32,
        write: &mut dyn FnMut(&mut [u8]),
    ) -> bool {
        if len > self.capacity {
            return false;
        }
        let guard = self.mapping.lock().unwrap_or_else(|e| e.into_inner());
        if len > 0 {
            let slice = unsafe { std::slice::from_raw_parts_mut(guard.pixels(), len) };
            write(slice);
            guard.sequence().store(sequence, Ordering::Release);
        }
        true
    }
}

impl FrameWriter {
    pub(super) fn accept(offer: MapOffer) -> Result<Self> {
        Ok(Self(Arc::new(std::sync::Mutex::new(Mapping::map(
            &take(offer.handle)?,
            offer.capacity as usize,
        )?))))
    }

    pub(super) fn capacity(&self) -> usize {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).capacity
    }

    pub(super) fn destination(&self) -> Box<dyn crate::desktop_frame::FrameDestination> {
        let capacity = self.capacity();
        Box::new(SharedFrameDestination {
            mapping: Arc::clone(&self.0),
            capacity,
        })
    }

    pub(super) fn publish(&mut self, bytes: &[u8], sequence: u32) {
        let guard = self.0.lock().unwrap_or_else(|e| e.into_inner());
        assert!(bytes.len() <= guard.capacity);
        if !bytes.is_empty() {
            // Only the worker writes, and only when granted a frame credit.
            unsafe { std::ptr::copy_nonoverlapping(bytes.as_ptr(), guard.pixels(), bytes.len()) };
            guard.sequence().store(sequence, Ordering::Release);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[test]
    fn cancelled_offer_is_retired_and_pixels_require_the_matching_sequence() -> Result<()> {
        let (job, socket) = WorkerJob::prepare(&mut Command::new("unused"), true)?;
        let first = FrameReader::new(4096)?;
        let second = FrameReader::new(4096)?;
        first.offer(&job)?;
        let offer = second.offer(&job)?;
        let fd = receive(&socket.unwrap(), offer.handle)?;
        let mut writer = FrameWriter(Arc::new(std::sync::Mutex::new(Mapping::map(
            &fd,
            offer.capacity as usize,
        )?)));
        writer.publish(&[1, 2, 3, 4], 1);
        assert_eq!(second.pixels(4, 1)?, [1, 2, 3, 4]);
        assert!(second.pixels(4, 2).is_err());
        assert!(first.pixels(4, 1).is_err());
        assert!(second.pixels(4097, 1).is_err());
        Ok(())
    }

    #[tokio::test]
    async fn tunnel_is_private_full_duplex_and_closes_on_peer_exit() -> Result<()> {
        let (job, socket) = WorkerJob::prepare(&mut Command::new("unused"), true)?;
        let job = Arc::new(job);
        let (mut peer, upstream) = tokio::io::duplex(64);
        let (pending, bridge) = TunnelPipe::create()?.bridge(&job, upstream).await?;
        let id = pending.share()?;
        let mut remote =
            tokio::net::UnixStream::from_std(UnixStream::from(receive(&socket.unwrap(), id)?))?;
        peer.write_all(b"ping").await?;
        assert_eq!(remote.read_u32().await?, u32::from_be_bytes(*b"ping"));
        remote.write_all(b"pong").await?;
        assert_eq!(peer.read_u32().await?, u32::from_be_bytes(*b"pong"));
        drop(remote);
        drop(peer);
        bridge.await?;
        Ok(())
    }
}
