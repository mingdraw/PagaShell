use std::collections::HashMap;
use std::future::Future;
use std::io;
use std::net::{IpAddr, SocketAddr};
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, RwLock as StdRwLock};
use std::task::{Context, Poll};
use std::time::Duration;

use anyhow::Result;
use futures_util::future::BoxFuture;
use futures_util::{SinkExt, StreamExt};
use ipnet::IpNet;
use netstack_smoltcp::udp::UdpMsg;
use netstack_smoltcp::StackBuilder;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadBuf};
use tokio::net::TcpStream;
use tokio::sync::{mpsc, Mutex, Notify, OwnedSemaphorePermit, Semaphore};
use tokio::task::JoinHandle;
use tokio::time::timeout;
use tokio_util::sync::CancellationToken;
use tun_rs::AsyncDevice;

use crate::config::{prefixes, unmap_ip, AddressSet, Plan};
use crate::dns::{parse_dns_query, read_dns_frame, write_dns_frame, SplitDns};

const ADAPTER_ROUTE_HEADER: &str = "X-PagaShell-Adapter-Route";
const MAX_UDP: usize = 65507;
const MAX_CONNECT_HEADER: usize = 16 * 1024;
const MAX_CONCURRENT_SLOTS: usize = 512;
const UDP_QUEUE_BYTES: usize = 16 * 1024 * 1024;
const UDP_BURST: usize = 512;

fn buffer_full(err: &io::Error) -> bool {
    #[cfg(unix)]
    return err.raw_os_error() == Some(libc::ENOBUFS);
    #[cfg(windows)]
    return err.raw_os_error() == Some(windows_sys::Win32::Networking::WinSock::WSAENOBUFS);
}

fn bad_packet(err: &io::Error) -> bool {
    #[cfg(unix)]
    let too_large = libc::EMSGSIZE;
    #[cfg(windows)]
    let too_large = windows_sys::Win32::Networking::WinSock::WSAEMSGSIZE;
    matches!(
        err.kind(),
        io::ErrorKind::InvalidInput | io::ErrorKind::InvalidData
    ) || err.raw_os_error() == Some(too_large)
}

// A packet socket reports ENOBUFS without consuming the datagram. Retry only
// that case (or EINTR), never a partial stream write, and never indefinitely.
pub(crate) async fn send_packet<F: Future<Output = io::Result<usize>>>(
    mut send: impl FnMut() -> F,
) -> io::Result<usize> {
    for delay in [1, 2, 4] {
        match send().await {
            Err(err) if buffer_full(&err) || err.kind() == io::ErrorKind::Interrupted => {
                tokio::time::sleep(Duration::from_millis(delay)).await;
            }
            result => return result,
        }
    }
    send().await
}

pub trait AsyncStream: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> AsyncStream for T {}

pub type BoxStream = Box<dyn AsyncStream>;

pub trait DatagramConn: Send + Sync {
    fn send<'a>(&'a self, data: &'a [u8]) -> BoxFuture<'a, Result<usize>>;
    fn recv<'a>(&'a self, buf: &'a mut [u8]) -> BoxFuture<'a, Result<usize>>;
}

pub trait DirectTransport: Send + Sync + 'static {
    fn dial_tcp(&self, target: SocketAddr) -> BoxFuture<'static, Result<BoxStream>>;
    fn dial_udp(&self, target: SocketAddr) -> BoxFuture<'static, Result<Arc<dyn DatagramConn>>>;
}

enum ConnectError {
    UseOriginalNetwork,
    Other(anyhow::Error),
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ConnectMode {
    Select,
    Gateway,
    Udp,
}

// The local listener and Page relay preserve UDP message boundaries with a
// two-byte network-order length. No payload is sent before the UDP handshake.
struct GatewayDatagrams {
    read: Mutex<tokio::io::ReadHalf<BoxStream>>,
    write: Mutex<(tokio::io::WriteHalf<BoxStream>, Vec<u8>)>,
}

impl GatewayDatagrams {
    async fn connect(port: u16, authority: &str) -> Result<Arc<dyn DatagramConn>> {
        let stream = open_connect(port, authority, ConnectMode::Udp)
            .await
            .map_err(|_| anyhow::anyhow!("UDP gateway unavailable"))?;
        let (read, write) = tokio::io::split(stream);
        Ok(Arc::new(Self {
            read: Mutex::new(read),
            write: Mutex::new((write, Vec::with_capacity(2048))),
        }))
    }
}

impl DatagramConn for GatewayDatagrams {
    fn send<'a>(&'a self, data: &'a [u8]) -> BoxFuture<'a, Result<usize>> {
        Box::pin(async move {
            anyhow::ensure!(data.len() <= MAX_UDP);
            let mut guard = self.write.lock().await;
            let (writer, frame) = &mut *guard;
            frame.clear();
            frame.reserve(2 + data.len());
            frame.extend_from_slice(&(data.len() as u16).to_be_bytes());
            frame.extend_from_slice(data);
            writer.write_all(frame).await?;
            Ok(data.len())
        })
    }

    fn recv<'a>(&'a self, buf: &'a mut [u8]) -> BoxFuture<'a, Result<usize>> {
        Box::pin(async move {
            let mut reader = self.read.lock().await;
            let len = usize::from(reader.read_u16().await?);
            anyhow::ensure!(len <= MAX_UDP && len <= buf.len());
            reader.read_exact(&mut buf[..len]).await?;
            Ok(len)
        })
    }
}

struct BufferedStream {
    stream: TcpStream,
    buffered: Vec<u8>,
    offset: usize,
}

impl AsyncRead for BufferedStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        if self.offset < self.buffered.len() {
            let remaining = &self.buffered[self.offset..];
            let n = remaining.len().min(buf.remaining());
            buf.put_slice(&remaining[..n]);
            self.offset += n;
            if self.offset >= self.buffered.len() {
                self.buffered.clear();
                self.offset = 0;
            }
            return Poll::Ready(Ok(()));
        }
        Pin::new(&mut self.stream).poll_read(cx, buf)
    }
}

impl AsyncWrite for BufferedStream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.stream).poll_write(cx, buf)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_shutdown(cx)
    }
}

struct CancelOnDrop(CancellationToken);

impl Drop for CancelOnDrop {
    fn drop(&mut self) {
        self.0.cancel();
    }
}

pub struct StackHandle {
    cancel: CancellationToken,
    tasks: Vec<JoinHandle<()>>,
}

impl StackHandle {
    pub async fn shutdown(mut self) {
        self.cancel.cancel();
        let wait_all = async {
            for task in &mut self.tasks {
                let _ = task.await;
            }
        };
        if timeout(Duration::from_secs(3), wait_all).await.is_err() {
            for task in &self.tasks {
                task.abort();
            }
        }
        self.tasks.clear();
    }
}

impl Drop for StackHandle {
    fn drop(&mut self) {
        self.cancel.cancel();
        for task in &self.tasks {
            task.abort();
        }
    }
}

type QueuedDatagram = (Vec<u8>, OwnedSemaphorePermit);

struct UdpSession {
    tx: mpsc::Sender<QueuedDatagram>,
    cancel: CancellationToken,
    via_gateway: bool,
}

struct PacketRoutingState {
    plan: Plan,
    rules: Vec<IpNet>,
    pending_routes: Vec<IpNet>,
    sessions: HashMap<(SocketAddr, SocketAddr), UdpSession>,
}

impl PacketRoutingState {
    fn matches_ip(&self, ip: IpAddr) -> bool {
        self.rules
            .iter()
            .chain(&self.pending_routes)
            .any(|rule| rule.contains(&ip))
    }

    // Never send a cached synthetic address to an upstream or the underlay
    // after its rule is withdrawn. Re-enabling the rule reuses the mapping.
    fn gateway_target(&self, dns: &SplitDns, target: SocketAddr) -> Option<(u16, String)> {
        let port = self.plan.port_u16();
        let (name, fake) = dns.name_for(target.ip());
        if fake {
            let name = name.filter(|name| self.plan.matches_name(name))?;
            return Some((port, format_host_port(&name, target.port())));
        }
        (self.plan.global || self.matches_ip(target.ip())).then(|| (port, target.to_string()))
    }
}

pub struct PacketPlane {
    pub cancel: CancellationToken,
    state: StdRwLock<PacketRoutingState>,
    pub dns: Arc<SplitDns>,
    direct: Arc<dyn DirectTransport>,
    slots: Arc<Semaphore>,
    udp_budget: Arc<Semaphore>,
}

/// The helper serializes reconfigurations. Keep new prefixes gateway-only
/// while the OS installs and verifies them, including during rollback.
pub struct PendingRoutes<'a>(&'a PacketPlane);

impl Drop for PendingRoutes<'_> {
    fn drop(&mut self) {
        let mut state = self.0.state.write().expect("packet routing lock");
        state.pending_routes.clear();
        if !state.plan.global {
            // A datagram can start a gateway session during verification or
            // rollback. It cannot outlive a withdrawn provisional prefix.
            let PacketRoutingState {
                rules, sessions, ..
            } = &mut *state;
            sessions.retain(|(_, destination), session| {
                let ip = unmap_ip(destination.ip());
                if session.via_gateway
                    && !self.0.dns.in_fake_range(ip)
                    && !rules.iter().any(|r| r.contains(&ip))
                {
                    session.cancel.cancel();
                    return false;
                }
                true
            });
        }
    }
}

impl PacketPlane {
    pub fn new(plan: Plan, addresses: AddressSet, direct: Arc<dyn DirectTransport>) -> Arc<Self> {
        let rules = prefixes(&plan.routes);
        let dns = Arc::new(SplitDns::new(plan.clone(), addresses));
        Arc::new(Self {
            cancel: CancellationToken::new(),
            state: StdRwLock::new(PacketRoutingState {
                plan,
                rules,
                pending_routes: Vec::new(),
                sessions: HashMap::new(),
            }),
            dns,
            direct,
            slots: Arc::new(Semaphore::new(MAX_CONCURRENT_SLOTS)),
            udp_budget: Arc::new(Semaphore::new(UDP_QUEUE_BYTES)),
        })
    }

    pub fn stage_routes(&self, added: &[String]) -> Option<PendingRoutes<'_>> {
        if added.is_empty() {
            return None;
        }
        let pending = prefixes(added);
        let mut state = self.state.write().expect("packet routing lock");
        debug_assert!(state.pending_routes.is_empty());
        state.sessions.retain(|(_, destination), session| {
            let ip = unmap_ip(destination.ip());
            if !session.via_gateway && pending.iter().any(|r| r.contains(&ip)) {
                session.cancel.cancel();
                return false;
            }
            true
        });
        state.pending_routes = pending;
        Some(PendingRoutes(self))
    }

    pub fn update_plan(&self, plan: Plan) {
        let rules = prefixes(&plan.routes);
        let mut state = self.state.write().expect("packet routing lock");
        let changed = state.plan.global != plan.global
            || state.rules != rules
            || state.plan.dns_signature() != plan.dns_signature()
            || state.plan.port != plan.port;
        if changed {
            // A new rule must not inherit an old direct socket. Keep unrelated
            // direct transfers alive across gateway toggles and DNS refreshes.
            state.sessions.retain(|(_, destination), session| {
                let ip = unmap_ip(destination.ip());
                if session.via_gateway || plan.global || rules.iter().any(|r| r.contains(&ip)) {
                    session.cancel.cancel();
                    false
                } else {
                    true
                }
            });
        }
        self.dns.update_plan(plan.clone());
        state.rules = rules;
        state.plan = plan;
    }

    pub fn attach_device(self: Arc<Self>, device: Arc<AsyncDevice>) -> Result<StackHandle> {
        let (stack, runner, udp_socket, tcp_listener) = StackBuilder::default()
            .mtu(1500)
            .enable_tcp(true)
            .enable_udp(true)
            // Never answer ICMP echo requests pretending to be a remote host.
            .enable_icmp(false)
            .stack_buffer_size(1024)
            .tcp_buffer_size(512)
            .udp_buffer_size(512)
            .build()?;

        let (mut stack_sink, mut stack_stream) = stack.split();
        let cancel_rx = self.cancel.clone();
        let dev_rx = device.clone();
        let tun_to_stack = tokio::spawn(async move {
            let _cancel_on_exit = CancelOnDrop(cancel_rx.clone());
            let mut buf = vec![0u8; 65536];
            loop {
                let n = tokio::select! {
                    biased;
                    _ = cancel_rx.cancelled() => break,
                    res = dev_rx.recv(&mut buf) => match res {
                        Ok(n) if n > 0 => n,
                        Ok(_) => continue,
                        Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
                        Err(err) if buffer_full(&err) || bad_packet(&err) => {
                            tokio::time::sleep(Duration::from_millis(1)).await;
                            continue;
                        }
                        Err(_) => break,
                    }
                };
                let send_res = tokio::select! {
                    biased;
                    _ = cancel_rx.cancelled() => break,
                    res = stack_sink.send(buf[..n].to_vec()) => res,
                };
                match send_res {
                    Ok(()) => {}
                    Err(err) if err.kind() == io::ErrorKind::InvalidInput => continue,
                    Err(_) => break,
                }
            }
        });

        let cancel_tx = self.cancel.clone();
        let dev_tx = device;
        let stack_to_tun = tokio::spawn(async move {
            let _cancel_on_exit = CancelOnDrop(cancel_tx.clone());
            loop {
                let pkt = tokio::select! {
                    biased;
                    _ = cancel_tx.cancelled() => break,
                    item = stack_stream.next() => match item {
                        Some(Ok(pkt)) => pkt,
                        _ => break,
                    }
                };
                let send_res = tokio::select! {
                    biased;
                    _ = cancel_tx.cancelled() => break,
                    res = send_packet(|| dev_tx.send(&pkt)) => res,
                };
                match send_res {
                    Ok(_) => {}
                    // Drop a single bad packet, never the entire device pump.
                    Err(err)
                        if buffer_full(&err)
                            || bad_packet(&err)
                            || err.kind() == io::ErrorKind::Interrupted =>
                    {
                        continue
                    }
                    Err(_) => break,
                }
            }
        });

        Ok(self.spawn_stack_tasks(
            runner.expect("tcp runner enabled"),
            tcp_listener.expect("tcp listener enabled"),
            udp_socket.expect("udp socket enabled"),
            vec![tun_to_stack, stack_to_tun],
        ))
    }

    #[cfg(test)]
    pub fn attach_channels(
        self: Arc<Self>,
        mut rx: mpsc::Receiver<Vec<u8>>,
        tx: mpsc::Sender<Vec<u8>>,
    ) -> Result<StackHandle> {
        let (stack, runner, udp_socket, tcp_listener) = StackBuilder::default()
            .mtu(1500)
            .enable_tcp(true)
            .enable_udp(true)
            .enable_icmp(false)
            .stack_buffer_size(1024)
            .tcp_buffer_size(512)
            .udp_buffer_size(512)
            .build()?;

        let (mut stack_sink, mut stack_stream) = stack.split();
        let cancel_rx = self.cancel.clone();
        let chan_to_stack = tokio::spawn(async move {
            let _cancel_on_exit = CancelOnDrop(cancel_rx.clone());
            loop {
                let pkt = tokio::select! {
                    biased;
                    _ = cancel_rx.cancelled() => break,
                    item = rx.recv() => match item {
                        Some(pkt) => pkt,
                        None => break,
                    }
                };
                let send_res = tokio::select! {
                    biased;
                    _ = cancel_rx.cancelled() => break,
                    res = stack_sink.send(pkt) => res,
                };
                match send_res {
                    Ok(()) => {}
                    Err(err) if err.kind() == io::ErrorKind::InvalidInput => continue,
                    Err(_) => break,
                }
            }
        });

        let cancel_tx = self.cancel.clone();
        let stack_to_chan = tokio::spawn(async move {
            let _cancel_on_exit = CancelOnDrop(cancel_tx.clone());
            loop {
                let pkt = tokio::select! {
                    biased;
                    _ = cancel_tx.cancelled() => break,
                    item = stack_stream.next() => match item {
                        Some(Ok(pkt)) => pkt,
                        _ => break,
                    }
                };
                let send_res = tokio::select! {
                    biased;
                    _ = cancel_tx.cancelled() => break,
                    res = tx.send(pkt) => res,
                };
                if send_res.is_err() {
                    break;
                }
            }
        });

        Ok(self.spawn_stack_tasks(
            runner.expect("tcp runner enabled"),
            tcp_listener.expect("tcp listener enabled"),
            udp_socket.expect("udp socket enabled"),
            vec![chan_to_stack, stack_to_chan],
        ))
    }

    fn spawn_stack_tasks(
        self: Arc<Self>,
        runner: netstack_smoltcp::Runner,
        mut tcp_listener: netstack_smoltcp::TcpListener,
        udp_socket: netstack_smoltcp::UdpSocket,
        mut tasks: Vec<JoinHandle<()>>,
    ) -> StackHandle {
        let cancel_runner = self.cancel.clone();
        tasks.push(tokio::spawn(async move {
            let _cancel_on_exit = CancelOnDrop(cancel_runner.clone());
            tokio::select! {
                biased;
                _ = cancel_runner.cancelled() => {}
                _ = runner => {}
            }
        }));

        let plane_tcp = self.clone();
        tasks.push(tokio::spawn(async move {
            let _cancel_on_exit = CancelOnDrop(plane_tcp.cancel.clone());
            loop {
                let item = tokio::select! {
                    biased;
                    _ = plane_tcp.cancel.cancelled() => break,
                    item = tcp_listener.next() => item,
                };
                let Some((stream, _src_addr, dst_addr)) = item else {
                    break;
                };
                let Ok(permit) = plane_tcp.slots.clone().try_acquire_owned() else {
                    drop(stream);
                    continue;
                };
                let plane = plane_tcp.clone();
                let target = SocketAddr::new(unmap_ip(dst_addr.ip()), dst_addr.port());
                tokio::spawn(async move {
                    let _permit = permit;
                    plane.serve_tcp(Box::new(stream), target).await;
                });
            }
        }));

        let (mut udp_rx, mut udp_sink) = udp_socket.split();
        let (udp_out_tx, mut udp_out_rx) = mpsc::channel::<UdpMsg>(512);
        let cancel_udp_tx = self.cancel.clone();
        tasks.push(tokio::spawn(async move {
            let _cancel_on_exit = CancelOnDrop(cancel_udp_tx.clone());
            loop {
                let msg = tokio::select! {
                    biased;
                    _ = cancel_udp_tx.cancelled() => break,
                    msg = udp_out_rx.recv() => match msg {
                        Some(m) => m,
                        None => break,
                    }
                };
                let send_res = tokio::select! {
                    biased;
                    _ = cancel_udp_tx.cancelled() => break,
                    res = udp_sink.send(msg) => res,
                };
                match send_res {
                    Ok(()) => {}
                    Err(err)
                        if matches!(
                            err.kind(),
                            io::ErrorKind::InvalidInput | io::ErrorKind::InvalidData
                        ) =>
                    {
                        continue;
                    }
                    Err(_) => break,
                }
            }
        }));

        let plane_udp = self.clone();
        tasks.push(tokio::spawn(async move {
            let _cancel_on_exit = CancelOnDrop(plane_udp.cancel.clone());
            loop {
                let item = tokio::select! {
                    biased;
                    _ = plane_udp.cancel.cancelled() => break,
                    item = udp_rx.next() => item,
                };
                let Some((payload, src_addr, dst_addr)) = item else {
                    break;
                };
                plane_udp
                    .handle_udp_packet(payload, src_addr, dst_addr, &udp_out_tx)
                    .await;
            }
        }));

        StackHandle {
            cancel: self.cancel.clone(),
            tasks,
        }
    }

    pub async fn serve_tcp(&self, client: BoxStream, target: SocketAddr) {
        if target.port() == 53 && !self.dns.in_fake_range(target.ip()) {
            self.serve_dns_tcp(client, target).await;
            return;
        }
        let route = {
            let state = self.state.read().expect("packet routing lock");
            match state.gateway_target(&self.dns, target) {
                Some((port, authority)) => Some((port, authority, ConnectMode::Gateway)),
                None if self.dns.in_fake_range(target.ip()) => return,
                None if state.plan.standalone_rules => None,
                None => Some((
                    state.plan.port_u16(),
                    target.to_string(),
                    ConnectMode::Select,
                )),
            }
        };

        let dial_fut = async {
            let Some((port, authority, mode)) = route else {
                return self.direct.dial_tcp(target).await;
            };
            match open_connect(port, &authority, mode).await {
                Ok(stream) => Ok(stream),
                Err(ConnectError::UseOriginalNetwork) => self.direct.dial_tcp(target).await,
                Err(ConnectError::Other(err)) => Err(err),
            }
        };

        let out = tokio::select! {
            biased;
            _ = self.cancel.cancelled() => return,
            res = timeout(Duration::from_secs(9), dial_fut) => match res {
                Ok(Ok(stream)) => stream,
                _ => return,
            }
        };

        bridge_tcp(client, out, self.cancel.clone()).await;
    }

    async fn handle_udp_packet(
        self: &Arc<Self>,
        payload: Vec<u8>,
        src_addr: SocketAddr,
        dst_addr: SocketAddr,
        udp_out_tx: &mpsc::Sender<UdpMsg>,
    ) {
        let target = SocketAddr::new(unmap_ip(dst_addr.ip()), dst_addr.port());
        if target.port() == 53 && !self.dns.in_fake_range(target.ip()) {
            let Ok(permit) = self.slots.clone().try_acquire_owned() else {
                return;
            };
            let plane = self.clone();
            let out_tx = udp_out_tx.clone();
            tokio::spawn(async move {
                let _permit = permit;
                let Some(query) = parse_dns_query(&payload) else {
                    return; // port 53 is reserved for well-formed DNS in the adapter
                };
                let synthetic = target.ip() == plane.dns.server;
                let answer = match plane.dns.answer_query(&query, synthetic) {
                    Some(reply) => Some(reply),
                    None if !synthetic => plane.relay_dns_udp(target, &payload).await,
                    None => None,
                };
                if let Some(reply) = answer {
                    let _ = out_tx.send((reply, dst_addr, src_addr)).await;
                }
            });
            return;
        }

        if payload.len() > MAX_UDP {
            return;
        }
        // Bound the entire dispatch queue in bytes, including a small charge
        // for empty datagrams. A slow dial must not stall DNS or other flows.
        let Ok(bytes) = self
            .udp_budget
            .clone()
            .try_acquire_many_owned(payload.len().max(128) as u32)
        else {
            return;
        };
        let key = (src_addr, dst_addr);
        {
            let state = self.state.read().expect("packet routing lock");
            if let Some(existing) = state.sessions.get(&key) {
                let _ = existing.tx.try_send((payload, bytes));
                return;
            }
        }
        let (gateway, cancel, permit, pkt_tx, mut pkt_rx) = {
            let mut state = self.state.write().expect("packet routing lock");
            if let Some(existing) = state.sessions.get(&key) {
                let _ = existing.tx.try_send((payload, bytes));
                return;
            }
            let gateway = state.gateway_target(&self.dns, target);
            if gateway.is_none() && self.dns.in_fake_range(target.ip()) {
                return;
            }
            let Ok(permit) = self.slots.clone().try_acquire_owned() else {
                return;
            };
            let (tx, rx) = mpsc::channel(UDP_BURST);
            let _ = tx.try_send((payload, bytes));
            let cancel = self.cancel.child_token();
            state.sessions.insert(
                key,
                UdpSession {
                    tx: tx.clone(),
                    cancel: cancel.clone(),
                    via_gateway: gateway.is_some(),
                },
            );
            (gateway, cancel, permit, tx, rx)
        };
        let plane = self.clone();
        let out_tx = udp_out_tx.clone();
        tokio::spawn(async move {
            let _permit = permit;
            let direct = gateway.is_none();
            let dial = async {
                match gateway {
                    Some((port, authority)) => GatewayDatagrams::connect(port, &authority).await,
                    None => plane.direct.dial_udp(target).await,
                }
            };
            let relay = async {
                let Ok(Ok(conn)) = timeout(Duration::from_secs(9), dial).await else {
                    return;
                };
                // Poll both directions independently, with one idle timeout. A
                // one-way upload must keep its source port even without replies.
                let activity = Notify::new();
                let upload = async {
                    while let Some((data, _budget)) = pkt_rx.recv().await {
                        let sent = timeout(Duration::from_secs(10), conn.send(&data)).await;
                        match sent {
                            Ok(Ok(n)) if n == data.len() => activity.notify_one(),
                            // The kernel rejected one direct datagram. Keep the
                            // socket and queued packets for a smaller retry.
                            // A partial Page frame always closes its stream.
                            Ok(Err(err))
                                if direct
                                    && err.downcast_ref::<io::Error>().is_some_and(|e| {
                                        bad_packet(e)
                                            || buffer_full(e)
                                            || e.kind() == io::ErrorKind::Interrupted
                                    }) =>
                            {
                                continue
                            }
                            _ => break,
                        }
                    }
                };
                let download = async {
                    // IPv6 can deliver a slightly larger datagram. A short
                    // receive buffer would silently turn it into a valid but
                    // truncated message on Unix.
                    let mut buf = vec![0u8; MAX_UDP + 1];
                    while let Ok(n) = conn.recv(&mut buf).await {
                        if n > MAX_UDP {
                            continue;
                        }
                        let reply = (buf[..n].to_vec(), dst_addr, src_addr);
                        if out_tx
                            .send_timeout(reply, Duration::from_secs(10))
                            .await
                            .is_err()
                        {
                            break;
                        }
                        activity.notify_one();
                    }
                };
                let idle = async {
                    while timeout(Duration::from_secs(90), activity.notified())
                        .await
                        .is_ok()
                    {}
                };
                tokio::select! {
                    _ = upload => {},
                    _ = download => {},
                    _ = idle => {},
                }
            };
            tokio::select! {
                biased;
                _ = cancel.cancelled() => {},
                _ = relay => {},
            }
            let mut state = plane.state.write().expect("packet routing lock");
            if state
                .sessions
                .get(&key)
                .is_some_and(|s| s.tx.same_channel(&pkt_tx))
            {
                state.sessions.remove(&key);
            }
        });
    }

    async fn serve_dns_tcp(&self, mut client: BoxStream, target: SocketAddr) {
        let synthetic = target.ip() == self.dns.server;
        loop {
            let data = tokio::select! {
                biased;
                _ = self.cancel.cancelled() => return,
                res = timeout(Duration::from_secs(12), read_dns_frame(&mut client, 65535)) => match res {
                    Ok(Ok(d)) => d,
                    _ => return,
                }
            };
            let Some(query) = parse_dns_query(&data) else {
                return; // port 53 is reserved for well-formed DNS in the adapter
            };
            let answer = match self.dns.answer_query(&query, synthetic) {
                Some(reply) => Some(reply),
                None if !synthetic => self.relay_dns_tcp(target, &data).await,
                None => None,
            };
            let Some(reply) = answer else {
                return;
            };
            let wrote = tokio::select! {
                biased;
                _ = self.cancel.cancelled() => return,
                res = timeout(Duration::from_secs(12), write_dns_frame(&mut client, &reply)) => res,
            };
            if !matches!(wrote, Ok(Ok(()))) {
                return;
            }
        }
    }

    async fn relay_dns_udp(&self, target: SocketAddr, data: &[u8]) -> Option<Vec<u8>> {
        let gateway = self
            .state
            .read()
            .expect("packet routing lock")
            .gateway_target(&self.dns, target);
        let work = async {
            let conn = match gateway {
                Some((port, authority)) => {
                    GatewayDatagrams::connect(port, &authority).await.ok()?
                }
                None => self.direct.dial_udp(target).await.ok()?,
            };
            conn.send(data).await.ok()?;
            let mut buf = vec![0u8; MAX_UDP];
            let n = conn.recv(&mut buf).await.ok()?;
            buf.truncate(n);
            Some(buf)
        };
        tokio::select! {
            biased;
            _ = self.cancel.cancelled() => None,
            res = timeout(Duration::from_secs(5), work) => res.ok().flatten(),
        }
    }

    async fn relay_dns_tcp(&self, target: SocketAddr, data: &[u8]) -> Option<Vec<u8>> {
        let gateway = self
            .state
            .read()
            .expect("packet routing lock")
            .gateway_target(&self.dns, target);
        let work = async {
            let mut conn = match gateway {
                Some((port, authority)) => open_connect(port, &authority, ConnectMode::Gateway)
                    .await
                    .ok()?,
                None => self.direct.dial_tcp(target).await.ok()?,
            };
            write_dns_frame(&mut conn, data).await.ok()?;
            read_dns_frame(&mut conn, 65535).await.ok()
        };
        tokio::select! {
            biased;
            _ = self.cancel.cancelled() => None,
            res = timeout(Duration::from_secs(5), work) => res.ok().flatten(),
        }
    }
}

fn format_host_port(host: &str, port: u16) -> String {
    if host.contains(':') {
        format!("[{host}]:{port}")
    } else {
        format!("{host}:{port}")
    }
}

async fn open_connect(
    port: u16,
    authority: &str,
    mode: ConnectMode,
) -> std::result::Result<BoxStream, ConnectError> {
    let mut stream = TcpStream::connect(("127.0.0.1", port))
        .await
        .map_err(|e| ConnectError::Other(e.into()))?;
    let _ = stream.set_nodelay(true);

    let route = match mode {
        ConnectMode::Select => "select",
        ConnectMode::Gateway => "gateway",
        ConnectMode::Udp => "udp",
    };
    let request = format!("CONNECT {authority} HTTP/1.1\r\nHost: {authority}\r\n{ADAPTER_ROUTE_HEADER}: {route}\r\n\r\n");
    stream
        .write_all(request.as_bytes())
        .await
        .map_err(|e| ConnectError::Other(e.into()))?;

    let mut raw = Vec::with_capacity(512);
    let mut chunk = [0u8; 1024];
    let header_end = loop {
        if let Some(pos) = find_header_end(&raw) {
            break pos;
        }
        if raw.len() >= MAX_CONNECT_HEADER {
            return Err(ConnectError::Other(anyhow::anyhow!(
                "CONNECT response headers too large"
            )));
        }
        let n = stream
            .read(&mut chunk)
            .await
            .map_err(|e| ConnectError::Other(e.into()))?;
        if n == 0 {
            return Err(ConnectError::Other(anyhow::anyhow!(
                "unexpected EOF reading CONNECT response"
            )));
        }
        raw.extend_from_slice(&chunk[..n]);
    };

    let head =
        std::str::from_utf8(&raw[..header_end]).map_err(|e| ConnectError::Other(e.into()))?;
    let mut lines = head.split("\r\n");
    let status_line = lines
        .next()
        .ok_or_else(|| ConnectError::Other(anyhow::anyhow!("empty CONNECT response")))?;
    let status_code: u16 = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| ConnectError::Other(anyhow::anyhow!("invalid CONNECT status line")))?;

    let mut route_header: Option<String> = None;
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            if name.trim().eq_ignore_ascii_case(ADAPTER_ROUTE_HEADER) {
                route_header = Some(value.trim().to_string());
            }
        }
    }

    if mode == ConnectMode::Select
        && status_code == 409
        && route_header.as_deref() == Some("direct")
    {
        return Err(ConnectError::UseOriginalNetwork);
    }
    if status_code != 200 || (mode == ConnectMode::Udp && route_header.as_deref() != Some("udp")) {
        return Err(ConnectError::Other(anyhow::anyhow!(
            "gateway rejected CONNECT"
        )));
    }

    let leftover = raw.split_off(header_end + 4);
    Ok(Box::new(BufferedStream {
        stream,
        buffered: leftover,
        offset: 0,
    }))
}

fn find_header_end(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|w| w == b"\r\n\r\n")
}

async fn copy_64k<R: AsyncRead + Unpin, W: AsyncWrite + Unpin>(
    reader: &mut R,
    writer: &mut W,
) -> io::Result<u64> {
    let mut buf = tokio::io::BufReader::with_capacity(64 * 1024, reader);
    tokio::io::copy_buf(&mut buf, writer).await
}

async fn bridge_tcp(client: BoxStream, out: BoxStream, cancel: CancellationToken) {
    let (mut client_read, mut client_write) = tokio::io::split(client);
    let (mut out_read, mut out_write) = tokio::io::split(out);

    let abort = cancel.child_token();
    let c2o_finished = Arc::new(AtomicBool::new(false));
    let c2o_notify = Arc::new(Notify::new());

    let abort_c2o = abort.clone();
    let c2o_finished_flag = c2o_finished.clone();
    let c2o_notify_tx = c2o_notify.clone();
    let c2o = async move {
        let res = tokio::select! {
            biased;
            _ = abort_c2o.cancelled() => Err(io::Error::new(io::ErrorKind::Interrupted, "aborted")),
            r = copy_64k(&mut client_read, &mut out_write) => r,
        };
        match res {
            Ok(_) => {
                let _ = out_write.shutdown().await;
            }
            Err(_) => {
                abort_c2o.cancel();
            }
        }
        c2o_finished_flag.store(true, Ordering::Release);
        c2o_notify_tx.notify_one();
    };

    let abort_o2c = abort.clone();
    let o2c = async move {
        let res = tokio::select! {
            biased;
            _ = abort_o2c.cancelled() => Err(io::Error::new(io::ErrorKind::Interrupted, "aborted")),
            r = copy_64k(&mut out_read, &mut client_write) => r,
        };
        match res {
            Ok(_) => {
                // `netstack_smoltcp::TcpStream::poll_shutdown` transitions the
                // write half to `Close` on the very first poll (flushing any
                // buffered bytes and emitting FIN), then remains Pending until
                // smoltcp leaves TIME_WAIT. Wait for the peer read half (c2o)
                // to finish instead of blocking for smoltcp's 10s TIME_WAIT.
                let shutdown = client_write.shutdown();
                tokio::pin!(shutdown);
                let mut done = false;
                let _ = futures_util::future::poll_fn(|cx| {
                    if shutdown.as_mut().poll(cx).is_ready() {
                        done = true;
                    }
                    Poll::Ready(())
                })
                .await;
                if !done {
                    let wait_peer = async {
                        while !c2o_finished.load(Ordering::Acquire) {
                            c2o_notify.notified().await;
                        }
                        // Allow a brief grace period for passive-close LastAck -> Closed.
                        tokio::time::sleep(Duration::from_millis(25)).await;
                    };
                    tokio::select! {
                        biased;
                        _ = abort_o2c.cancelled() => {}
                        _ = &mut shutdown => {}
                        _ = wait_peer => {}
                    }
                }
            }
            Err(_) => {
                abort_o2c.cancel();
            }
        }
    };

    tokio::join!(c2o, o2c);
}

#[cfg(test)]
mod tests {
    use std::net::{Ipv4Addr, SocketAddrV4};
    use std::str::FromStr;

    use anyhow::bail;
    use smoltcp::iface::{Config as InterfaceConfig, Interface, SocketSet};
    use smoltcp::phy::{Device, DeviceCapabilities, Medium, RxToken, TxToken};
    use smoltcp::socket::tcp::{Socket as SmolTcpSocket, SocketBuffer};
    use smoltcp::time::Instant as SmolInstant;
    use smoltcp::wire::{HardwareAddress, IpAddress, IpCidr, Ipv4Address};
    use tokio::net::TcpListener as TokioTcpListener;

    use super::*;
    use crate::config::ADDRESS_SETS;
    use crate::dns::{extract_first_answer_ip, pack_dns_query, DNS_TYPE_A, DNS_TYPE_AAAA};

    const TEST_ID: &str = "1234567890abcdef1234567890abcdef1234567890abcdef";

    type TcpDialFn = Arc<dyn Fn(SocketAddr) -> BoxFuture<'static, Result<BoxStream>> + Send + Sync>;
    type UdpDialFn =
        Arc<dyn Fn(SocketAddr) -> BoxFuture<'static, Result<Arc<dyn DatagramConn>>> + Send + Sync>;

    struct MockDirect {
        tcp: Option<TcpDialFn>,
        udp: Option<UdpDialFn>,
    }

    #[tokio::test(start_paused = true)]
    async fn stop_interrupts_route_verification_after_removing_the_last_rule() {
        use crate::{capture_routes, route_delta, wait_for_routes, ActiveState};
        use futures_util::FutureExt;

        let next = Plan {
            id: TEST_ID.into(),
            port: 18080,
            ..Plan::default()
        };
        let plan = Plan {
            routes: vec!["10.88.0.0/16".into()],
            ..next.clone()
        };
        let addresses = ADDRESS_SETS[0];
        let applied_routes = capture_routes(&plan, addresses, &[]).unwrap();
        let next_routes = capture_routes(&next, addresses, &[]).unwrap();
        // Stop at the first wait before any platform command can run.
        assert_eq!(
            route_delta(&applied_routes, &next_routes),
            (vec![], plan.routes.clone())
        );
        let state = ActiveState {
            plane: PacketPlane::new(
                plan.clone(),
                addresses,
                Arc::new(MockDirect {
                    tcp: None,
                    udp: None,
                }),
            ),
            plan,
            addresses,
            applied_routes,
            iface: "test-only".into(),
        };
        let stop = CancellationToken::new();
        let controls = Default::default();
        let update = stop.run_until_cancelled(wait_for_routes(
            &state,
            &next,
            &next_routes,
            &state.applied_routes,
            &controls,
            Duration::from_secs(3),
        ));
        tokio::pin!(update);
        assert!(update.as_mut().now_or_never().is_none());
        stop.cancel();
        assert!(matches!(update.now_or_never(), Some(None)));
    }

    impl DirectTransport for MockDirect {
        fn dial_tcp(&self, target: SocketAddr) -> BoxFuture<'static, Result<BoxStream>> {
            match &self.tcp {
                Some(f) => f(target),
                None => Box::pin(async { bail!("no direct TCP expected") }),
            }
        }

        fn dial_udp(
            &self,
            target: SocketAddr,
        ) -> BoxFuture<'static, Result<Arc<dyn DatagramConn>>> {
            match &self.udp {
                Some(f) => f(target),
                None => Box::pin(async { bail!("no direct UDP expected") }),
            }
        }
    }

    struct ChannelDevice {
        rx_queue: std::collections::VecDeque<Vec<u8>>,
        tx_out: Vec<Vec<u8>>,
    }

    struct MemRxToken(Vec<u8>);
    impl RxToken for MemRxToken {
        fn consume<R, F>(self, f: F) -> R
        where
            F: FnOnce(&[u8]) -> R,
        {
            f(&self.0)
        }
    }

    struct MemTxToken<'a>(&'a mut Vec<Vec<u8>>);
    impl TxToken for MemTxToken<'_> {
        fn consume<R, F>(self, len: usize, f: F) -> R
        where
            F: FnOnce(&mut [u8]) -> R,
        {
            let mut buf = vec![0u8; len];
            let res = f(&mut buf);
            self.0.push(buf);
            res
        }
    }

    impl Device for ChannelDevice {
        type RxToken<'a> = MemRxToken;
        type TxToken<'a> = MemTxToken<'a>;

        fn receive(
            &mut self,
            _timestamp: SmolInstant,
        ) -> Option<(Self::RxToken<'_>, Self::TxToken<'_>)> {
            let pkt = self.rx_queue.pop_front()?;
            Some((MemRxToken(pkt), MemTxToken(&mut self.tx_out)))
        }

        fn transmit(&mut self, _timestamp: SmolInstant) -> Option<Self::TxToken<'_>> {
            Some(MemTxToken(&mut self.tx_out))
        }

        fn capabilities(&self) -> DeviceCapabilities {
            let mut caps = DeviceCapabilities::default();
            caps.medium = Medium::Ip;
            caps.max_transmission_unit = 1500;
            caps
        }
    }

    async fn run_smoltcp_client(
        to_plane: mpsc::Sender<Vec<u8>>,
        mut from_plane: mpsc::Receiver<Vec<u8>>,
        remote_ip: Ipv4Addr,
        remote_port: u16,
        send_bytes: Option<&[u8]>,
    ) -> Result<Vec<u8>> {
        let mut dev = ChannelDevice {
            rx_queue: std::collections::VecDeque::new(),
            tx_out: Vec::new(),
        };
        let mut config = InterfaceConfig::new(HardwareAddress::Ip);
        config.random_seed = 0x1234_5678;
        let mut iface = Interface::new(config, &mut dev, SmolInstant::now());
        iface.update_ip_addrs(|addrs| {
            addrs
                .push(IpCidr::new(IpAddress::v4(198, 19, 252, 1), 32))
                .unwrap();
        });
        iface
            .routes_mut()
            .add_default_ipv4_route(Ipv4Address::new(198, 19, 252, 2))
            .unwrap();

        let mut sockets = SocketSet::new(vec![]);
        let tcp = SmolTcpSocket::new(
            SocketBuffer::new(vec![0u8; 65536]),
            SocketBuffer::new(vec![0u8; 65536]),
        );
        let handle = sockets.add(tcp);
        {
            let sock = sockets.get_mut::<SmolTcpSocket>(handle);
            let oct = remote_ip.octets();
            sock.connect(
                iface.context(),
                (IpAddress::v4(oct[0], oct[1], oct[2], oct[3]), remote_port),
                40000,
            )
            .unwrap();
        }

        let mut pending = send_bytes.unwrap_or_default();
        let mut received = Vec::new();
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        loop {
            while let Ok(pkt) = from_plane.try_recv() {
                dev.rx_queue.push_back(pkt);
            }
            let now = SmolInstant::now();
            iface.poll(now, &mut dev, &mut sockets);
            for pkt in dev.tx_out.drain(..) {
                let _ = to_plane.send(pkt).await;
            }
            let sock = sockets.get_mut::<SmolTcpSocket>(handle);
            if !pending.is_empty() && sock.can_send() {
                let sent = sock.send_slice(pending).unwrap();
                pending = &pending[sent..];
            }
            if sock.can_recv() {
                let _ = sock.recv(|data| {
                    received.extend_from_slice(data);
                    (data.len(), ())
                });
            }
            if !sock.may_recv() && sock.state() != smoltcp::socket::tcp::State::SynSent {
                sock.close();
                iface.poll(SmolInstant::now(), &mut dev, &mut sockets);
                for pkt in dev.tx_out.drain(..) {
                    let _ = to_plane.send(pkt).await;
                }
                return Ok(received);
            }
            if tokio::time::Instant::now() >= deadline {
                bail!(
                    "client timed out (state={:?}, unsent={})",
                    sock.state(),
                    pending.len()
                );
            }
            tokio::select! {
                pkt = from_plane.recv() => {
                    if let Some(pkt) = pkt {
                        dev.rx_queue.push_back(pkt);
                    }
                }
                _ = tokio::time::sleep(Duration::from_millis(5)) => {}
            }
        }
    }

    #[tokio::test]
    async fn fake_dns_and_tcp_packets_reach_connect_with_original_name() {
        let listener = TokioTcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let (req_tx, mut req_rx) = mpsc::channel::<String>(4);
        tokio::spawn(async move {
            while let Ok((mut sock, _)) = listener.accept().await {
                let req_tx = req_tx.clone();
                tokio::spawn(async move {
                    let mut buf = vec![0u8; 4096];
                    if let Ok(n) = sock.read(&mut buf).await {
                        let head = String::from_utf8_lossy(&buf[..n]);
                        if let Some(first) = head.lines().next() {
                            let parts: Vec<&str> = first.split_whitespace().collect();
                            if parts.len() >= 2 {
                                let _ = req_tx.send(format!("{} {}", parts[0], parts[1])).await;
                            }
                        }
                    }
                    let _ = sock
                        .write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
                        .await;
                });
            }
        });

        let plan = Plan {
            id: TEST_ID.to_string(),
            port: i32::from(port),
            suffix: vec!["gateway.test".to_string()],
            control_hosts: vec!["ssh.gateway.test".to_string()],
            ..Default::default()
        };
        let fallback_called = Arc::new(AtomicBool::new(false));
        let fallback_flag = fallback_called.clone();
        let direct = Arc::new(MockDirect {
            tcp: Some(Arc::new(move |_| {
                fallback_flag.store(true, Ordering::SeqCst);
                Box::pin(async { bail!("no direct exit expected") })
            })),
            udp: None,
        });
        let plane = PacketPlane::new(plan, ADDRESS_SETS[0], direct);

        assert!(plane
            .dns
            .answer(&pack_dns_query(1, "ssh.gateway.test.", DNS_TYPE_A), false)
            .is_none());

        let raw_v4 = plane
            .dns
            .answer(&pack_dns_query(2, "git.gateway.test.", DNS_TYPE_A), true)
            .expect("v4 DNS answer");
        let IpAddr::V4(remote_v4) = extract_first_answer_ip(&raw_v4).expect("A record") else {
            panic!("expected IPv4 answer");
        };

        let raw_v6 = plane
            .dns
            .answer(&pack_dns_query(3, "git.gateway.test.", DNS_TYPE_AAAA), true)
            .expect("v6 DNS answer");
        let remote_v6 = extract_first_answer_ip(&raw_v6).expect("AAAA record");
        assert_eq!(
            plane.dns.name_for(remote_v6),
            (Some("git.gateway.test".to_string()), true)
        );

        let (to_plane_tx, to_plane_rx) = mpsc::channel(64);
        let (from_plane_tx, from_plane_rx) = mpsc::channel(64);
        let handle = plane
            .clone()
            .attach_channels(to_plane_rx, from_plane_tx)
            .unwrap();

        let received = run_smoltcp_client(to_plane_tx, from_plane_rx, remote_v4, 443, None)
            .await
            .expect("rejected connection should close cleanly");
        assert!(received.is_empty(), "broken gateway reported data");

        let authority = timeout(Duration::from_secs(2), req_rx.recv())
            .await
            .expect("timed out")
            .expect("missing request");
        assert_eq!(authority, "CONNECT git.gateway.test:443");
        assert!(
            !fallback_called.load(Ordering::SeqCst),
            "a matched connection tried the original network"
        );

        handle.shutdown().await;
    }

    #[tokio::test]
    async fn tcp_roundtrip_transfers_ping_pong_and_closes_promptly() {
        let listener = TokioTcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            while let Ok((mut sock, _)) = listener.accept().await {
                tokio::spawn(async move {
                    let mut buf = vec![0u8; 4096];
                    let _ = sock.read(&mut buf).await;
                    let _ = sock
                        .write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                        .await;
                    let mut ping = [0u8; 4];
                    if sock.read_exact(&mut ping).await.is_ok() && &ping == b"ping" {
                        let _ = sock.write_all(b"pong").await;
                    }
                    let _ = sock.shutdown().await;
                });
            }
        });

        let plan = Plan {
            id: TEST_ID.to_string(),
            port: i32::from(port),
            global: true,
            ..Default::default()
        };
        let direct = Arc::new(MockDirect {
            tcp: None,
            udp: None,
        });
        let plane = PacketPlane::new(plan, ADDRESS_SETS[0], direct);
        let (to_plane_tx, to_plane_rx) = mpsc::channel(64);
        let (from_plane_tx, from_plane_rx) = mpsc::channel(64);
        let handle = plane
            .clone()
            .attach_channels(to_plane_rx, from_plane_tx)
            .unwrap();

        let started = tokio::time::Instant::now();
        let received = run_smoltcp_client(
            to_plane_tx,
            from_plane_rx,
            Ipv4Addr::new(192, 0, 2, 17),
            443,
            Some(b"ping"),
        )
        .await
        .expect("roundtrip succeeded");
        assert_eq!(received, b"pong");
        assert!(
            started.elapsed() < Duration::from_secs(3),
            "TCP close stalled in TIME_WAIT: {:?}",
            started.elapsed()
        );

        handle.shutdown().await;
    }

    #[tokio::test]
    async fn unmatched_tcp_upload_crosses_multiple_windows_without_truncation() {
        let listener = TokioTcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let route = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = Vec::new();
            while !request.ends_with(b"\r\n\r\n") {
                request.push(socket.read_u8().await.unwrap());
            }
            assert!(String::from_utf8_lossy(&request).contains("X-PagaShell-Adapter-Route: select"));
            socket
                .write_all(b"HTTP/1.1 409 Conflict\r\nX-PagaShell-Adapter-Route: direct\r\n\r\n")
                .await
                .unwrap();
        });
        let upload = (0..2 * 1024 * 1024 + 79)
            .map(|i| (i % 251) as u8)
            .collect::<Vec<_>>();
        let expected_len = upload.len();
        let (received_tx, mut received_rx) = mpsc::channel(1);
        let direct = Arc::new(MockDirect {
            tcp: Some(Arc::new(move |target| {
                assert_eq!(target, "192.0.2.17:443".parse().unwrap());
                let tx = received_tx.clone();
                Box::pin(async move {
                    let (local, mut remote) = tokio::io::duplex(8192);
                    tokio::spawn(async move {
                        let mut data = vec![0; expected_len];
                        remote.read_exact(&mut data).await.unwrap();
                        tx.send(data).await.unwrap();
                        remote.write_all(b"ok").await.unwrap();
                    });
                    Ok(Box::new(local) as BoxStream)
                })
            })),
            udp: None,
        });
        let plan = Plan {
            port: i32::from(port),
            ..Default::default()
        };
        let plane = PacketPlane::new(plan, ADDRESS_SETS[0], direct);
        let (to_stack, input) = mpsc::channel(64);
        let (output, from_stack) = mpsc::channel(64);
        let handle = plane.attach_channels(input, output).unwrap();
        let reply = run_smoltcp_client(
            to_stack,
            from_stack,
            Ipv4Addr::new(192, 0, 2, 17),
            443,
            Some(&upload),
        )
        .await
        .unwrap();
        assert_eq!(reply, b"ok");
        assert!(received_rx.recv().await.unwrap() == upload);
        route.await.unwrap();
        handle.shutdown().await;
    }

    #[tokio::test]
    async fn unmatched_traffic_uses_original_exit_and_rejected_udp_never_falls_back() {
        let listener = TokioTcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            while let Ok((mut sock, _)) = listener.accept().await {
                tokio::spawn(async move {
                    let mut buf = vec![0u8; 4096];
                    if let Ok(n) = sock.read(&mut buf).await {
                        let head = String::from_utf8_lossy(&buf[..n]);
                        if head.contains("X-PagaShell-Adapter-Route: select") {
                            let _ = sock
                                .write_all(
                                    b"HTTP/1.1 409 Conflict\r\nX-PagaShell-Adapter-Route: direct\r\nContent-Length: 0\r\n\r\n",
                                )
                                .await;
                            return;
                        }
                    }
                    let _ = sock
                        .write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
                        .await;
                });
            }
        });

        let (selected_tx, mut selected_rx) = mpsc::channel::<SocketAddr>(1);
        let udp_called = Arc::new(AtomicBool::new(false));
        let udp_flag = udp_called.clone();
        let plan = Plan {
            id: TEST_ID.to_string(),
            port: i32::from(port),
            routes: vec!["10.110.167.11/32".to_string()],
            ..Default::default()
        };
        let direct = Arc::new(MockDirect {
            tcp: Some(Arc::new(move |dest| {
                let selected_tx = selected_tx.clone();
                Box::pin(async move {
                    let _ = selected_tx.send(dest).await;
                    let (local, mut outside) = tokio::io::duplex(64);
                    tokio::spawn(async move {
                        let _ = outside.write_all(b"direct").await;
                        let _ = outside.shutdown().await;
                    });
                    Ok(Box::new(local) as BoxStream)
                })
            })),
            udp: Some(Arc::new(move |_| {
                udp_flag.store(true, Ordering::SeqCst);
                Box::pin(async { bail!("matched UDP escaped") })
            })),
        });
        let plane = PacketPlane::new(plan, ADDRESS_SETS[0], direct);

        let (mut client, server) = tokio::io::duplex(64);
        let want = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::new(192, 0, 2, 17), 443));
        let serve_plane = plane.clone();
        let task = tokio::spawn(async move {
            serve_plane.serve_tcp(Box::new(server), want).await;
        });
        let mut body = [0u8; 6];
        client.read_exact(&mut body).await.unwrap();
        assert_eq!(&body, b"direct");
        drop(client);
        assert_eq!(selected_rx.recv().await, Some(want));
        let _ = task.await;

        // Neither an explicit rule, a synthetic address nor a global route
        // may silently use the original network for UDP.
        let (udp_out_tx, _udp_out_rx) = mpsc::channel(4);
        let src = SocketAddr::from_str("198.19.252.1:50000").unwrap();
        for dst in ["10.110.167.11:443", "198.19.0.10:443"] {
            plane
                .handle_udp_packet(b"hello".to_vec(), src, dst.parse().unwrap(), &udp_out_tx)
                .await;
        }
        plane.update_plan(Plan {
            global: true,
            port: i32::from(port),
            ..Default::default()
        });
        plane
            .handle_udp_packet(b"hello".to_vec(), src, want, &udp_out_tx)
            .await;
        timeout(Duration::from_secs(1), async {
            while !plane.state.read().unwrap().sessions.is_empty() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("rejected UDP session retained");
        assert!(
            !udp_called.load(Ordering::SeqCst),
            "matched UDP fell back to the original route"
        );
    }

    #[tokio::test]
    async fn newly_installed_prefix_cannot_use_direct_exit_before_commit_or_on_rollback() {
        let (tx, mut rx) = mpsc::channel(2);
        let direct = Arc::new(MockDirect {
            tcp: Some(Arc::new(move |_| {
                panic!("new TCP rule used the old direct exit")
            })),
            udp: Some(Arc::new(move |target| {
                tx.try_send(target).unwrap();
                Box::pin(std::future::pending())
            })),
        });
        let old = Plan {
            standalone_rules: true,
            ..Default::default()
        };
        let plane = PacketPlane::new(old.clone(), ADDRESS_SETS[0], direct);
        let source = "198.19.252.1:50001".parse().unwrap();
        let target = "192.0.2.17:443".parse().unwrap();
        let other = "192.0.2.18:443".parse().unwrap();
        let (out, _replies) = mpsc::channel(1);
        plane.handle_udp_packet(vec![1], source, target, &out).await;
        assert_eq!(rx.recv().await, Some(target));
        let previous = plane.state.read().unwrap().sessions[&(source, target)]
            .tx
            .clone();
        let new = Plan {
            routes: vec!["192.0.2.17/32".into(), "2001:db8:1::/48".into()],
            ..old.clone()
        };
        let captured = |addr| {
            plane
                .state
                .read()
                .unwrap()
                .gateway_target(&plane.dns, addr)
                .is_some()
        };
        {
            let _pending = plane.stage_routes(&new.routes);
            timeout(Duration::from_secs(1), previous.closed())
                .await
                .unwrap();
            assert!(captured(target));
            assert!(captured("[2001:db8:1::42]:53".parse().unwrap()));
            assert!(!captured(other));
            plane.serve_tcp(Box::new(tokio::io::empty()), target).await;
            plane.handle_udp_packet(vec![2], source, target, &out).await;
            plane.update_plan(new.clone());
            plane.update_plan(old);
            assert!(
                captured(target),
                "protect additions until OS rollback completes"
            );
            assert!(rx.try_recv().is_err());
            plane.handle_udp_packet(vec![3], source, target, &out).await;
            assert!(plane.state.read().unwrap().sessions[&(source, target)].via_gateway);
        }
        assert!(!captured(target));
        assert!(!plane
            .state
            .read()
            .unwrap()
            .sessions
            .contains_key(&(source, target)));
        {
            let _pending = plane.stage_routes(&new.routes);
            plane.update_plan(new);
        }
        assert!(captured(target));
        assert!(!captured(other));
        plane.cancel.cancel();
    }

    #[tokio::test]
    async fn standalone_tcp_never_sends_unmatched_traffic_to_the_local_proxy() {
        let (tx, mut rx) = mpsc::channel(1);
        let direct = Arc::new(MockDirect {
            tcp: Some(Arc::new(move |target| {
                tx.try_send(target).unwrap();
                Box::pin(async { bail!("test exit") })
            })),
            udp: None,
        });
        let plan = Plan {
            port: 0, // There is intentionally no proxy listener.
            standalone_rules: true,
            suffix: vec!["office.test".into()],
            routes: vec!["192.0.2.1/32".into()],
            ..Default::default()
        };
        let plane = PacketPlane::new(plan.clone(), ADDRESS_SETS[0], direct);
        let fake = plane.dns.address("git.office.test", false).unwrap();
        let direct = "192.0.2.2:80".parse().unwrap();
        for target in [
            direct,
            "192.0.2.1:443".parse().unwrap(),
            SocketAddr::new(fake, 443),
        ] {
            plane.serve_tcp(Box::new(tokio::io::empty()), target).await;
        }
        plane.update_plan(Plan {
            suffix: vec![],
            ..plan
        });
        plane
            .serve_tcp(Box::new(tokio::io::empty()), SocketAddr::new(fake, 443))
            .await;
        assert_eq!(rx.try_recv().unwrap(), direct);
        assert!(rx.try_recv().is_err());
    }

    #[cfg(unix)]
    #[tokio::test(start_paused = true)]
    async fn transient_buffer_pressure_retries_only_the_current_packet() {
        let mut attempts = 0;
        let output = send_packet(|| {
            attempts += 1;
            std::future::ready(if attempts < 3 {
                Err(io::Error::from_raw_os_error(libc::ENOBUFS))
            } else {
                Ok(1350)
            })
        })
        .await
        .unwrap();
        assert_eq!((output, attempts), (1350, 3));
        for (errno, expected) in [(libc::ENOBUFS, 4), (libc::EMSGSIZE, 1), (libc::EBADF, 1)] {
            let mut count = 0;
            let error = send_packet(|| {
                count += 1;
                std::future::ready(Err(io::Error::from_raw_os_error(errno)))
            })
            .await
            .unwrap_err();
            assert_eq!(expected, count);
            assert_eq!(
                bad_packet(&error) || buffer_full(&error),
                errno != libc::EBADF
            );
        }
    }

    #[tokio::test]
    async fn udp_reclassifies_live_sockets_and_keeps_domain_and_message_boundaries() {
        let listener = TokioTcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = i32::from(listener.local_addr().unwrap().port());
        let (dial, mut attempts) = mpsc::channel(2);
        let direct = Arc::new(MockDirect {
            tcp: None,
            udp: Some(Arc::new(move |target| {
                dial.try_send(target).unwrap();
                Box::pin(std::future::pending())
            })),
        });
        let plan = Plan {
            port,
            standalone_rules: true,
            ..Default::default()
        };
        let matched = Plan {
            suffix: vec!["office.test".into()],
            routes: vec!["192.0.2.17/32".into()],
            ..plan.clone()
        };
        let plane = PacketPlane::new(plan.clone(), ADDRESS_SETS[0], direct);
        let src = "198.19.252.1:50001".parse().unwrap();
        let dst = "192.0.2.17:443".parse().unwrap();
        let fake = SocketAddr::new(plane.dns.address("git.office.test", false).unwrap(), 443);
        let (out, mut replies) = mpsc::channel(2);
        let send = |data, target| plane.handle_udp_packet(data, src, target, &out);
        let transfer = async {
            send(vec![1], dst).await;
            assert_eq!(attempts.recv().await, Some(dst));
            let old = plane.state.read().unwrap().sessions[&(src, dst)].tx.clone();
            plane.update_plan(matched.clone());
            for (target, host) in [
                (dst, "192.0.2.17"),
                (fake, "git.office.test"),
                (fake, "git.office.test"),
            ] {
                send(vec![2], target).await;
                let (mut peer, _) = listener.accept().await.unwrap();
                let mut request = vec![];
                while !request.ends_with(b"\r\n\r\n") {
                    request.push(peer.read_u8().await.unwrap());
                }
                let header = String::from_utf8(request).unwrap();
                assert!(header.starts_with(&format!("CONNECT {host}:443 HTTP/1.1\r\n")));
                assert!(header.contains("X-PagaShell-Adapter-Route: udp\r\n"));
                peer.write_all(
                    b"HTTP/1.1 200 OK\r\nX-PagaShell-Adapter-Route: udp\r\n\r\n\x00\x01\x03",
                )
                .await
                .unwrap();
                assert_eq!(replies.recv().await.unwrap(), (vec![3], target, src));
                old.closed().await;
                assert_eq!(peer.read_u16().await.unwrap(), 1);
                assert_eq!(peer.read_u8().await.unwrap(), 2);
                for len in [0, 1350, MAX_UDP] {
                    let data = vec![0x42; len];
                    send(data.clone(), target).await;
                    assert_eq!(peer.read_u16().await.unwrap() as usize, len);
                    let mut buf = vec![0; len];
                    peer.read_exact(&mut buf).await.unwrap();
                    assert_eq!(buf, data);
                    peer.write_u16(len as u16).await.unwrap();
                    peer.write_all(&buf).await.unwrap();
                    assert_eq!(replies.recv().await.unwrap(), (data, target, src));
                }
                plane.update_plan(plan.clone());
                assert_eq!(peer.read(&mut [0; 1]).await.unwrap(), 0);
                send(vec![4], fake).await;
                assert!(plane.state.read().unwrap().sessions.is_empty());
                plane.update_plan(matched.clone());
            }
            assert!(attempts.try_recv().is_err());
            plane.update_plan(plan);
            send(vec![5], dst).await;
            assert_eq!(attempts.recv().await, Some(dst));
            plane.cancel.cancel();
        };
        timeout(Duration::from_secs(4), transfer)
            .await
            .expect("UDP reconfiguration stalled");
    }

    #[tokio::test]
    async fn refused_proxy_closes_client_connection_cleanly() {
        // Bind and immediately drop a listener to obtain a closed port.
        let closed_port = {
            let l = TokioTcpListener::bind("127.0.0.1:0").await.unwrap();
            l.local_addr().unwrap().port()
        };
        let plan = Plan {
            id: TEST_ID.to_string(),
            port: i32::from(closed_port),
            global: true,
            ..Default::default()
        };
        let direct = Arc::new(MockDirect {
            tcp: None,
            udp: None,
        });
        let plane = PacketPlane::new(plan, ADDRESS_SETS[0], direct);
        let (to_plane_tx, to_plane_rx) = mpsc::channel(64);
        let (from_plane_tx, from_plane_rx) = mpsc::channel(64);
        let handle = plane
            .clone()
            .attach_channels(to_plane_rx, from_plane_tx)
            .unwrap();

        let received = run_smoltcp_client(
            to_plane_tx,
            from_plane_rx,
            Ipv4Addr::new(192, 0, 2, 17),
            443,
            None,
        )
        .await
        .expect("refused proxy should close client cleanly");
        assert!(received.is_empty());
        handle.shutdown().await;
    }

    #[tokio::test(start_paused = true)]
    async fn unmatched_udp_upload_keeps_its_socket_until_idle_or_send_failure() {
        struct Upload(mpsc::UnboundedSender<usize>, Arc<Notify>);
        impl DatagramConn for Upload {
            fn send<'a>(&'a self, data: &'a [u8]) -> BoxFuture<'a, Result<usize>> {
                Box::pin(async move {
                    if data.is_empty() {
                        bail!("simulated socket failure");
                    }
                    if data.len() == MAX_UDP {
                        return Err(io::Error::from(io::ErrorKind::InvalidInput).into());
                    }
                    self.0.send(data.len())?;
                    Ok(data.len())
                })
            }

            fn recv<'a>(&'a self, buf: &'a mut [u8]) -> BoxFuture<'a, Result<usize>> {
                Box::pin(async move {
                    self.1.notified().await;
                    buf[0] = 42;
                    Ok(1)
                })
            }
        }
        let (sent, mut uploads) = mpsc::unbounded_channel();
        let reply = Arc::new(Notify::new());
        let reply_signal = reply.clone();
        let direct = Arc::new(MockDirect {
            tcp: None,
            udp: Some(Arc::new(move |_| {
                let conn = Upload(sent.clone(), reply_signal.clone());
                Box::pin(async move { Ok(Arc::new(conn) as Arc<dyn DatagramConn>) })
            })),
        });
        let plane = PacketPlane::new(Plan::default(), ADDRESS_SETS[0], direct);
        let (out, mut rx) = mpsc::channel(1);
        let src = "198.19.252.1:50000".parse().unwrap();
        let dst = "203.0.113.19:443".parse().unwrap();
        let send = |data| plane.handle_udp_packet(data, src, dst, &out);
        async fn next_upload(uploads: &mut mpsc::UnboundedReceiver<usize>) -> usize {
            timeout(Duration::from_secs(1), uploads.recv())
                .await
                .expect("upload stalled")
                .unwrap()
        }

        // A full burst arriving before the dial completes must fit in memory.
        for _ in 0..UDP_BURST {
            send(vec![1; 1350]).await;
        }
        for _ in 0..UDP_BURST {
            assert_eq!(next_upload(&mut uploads).await, 1350);
        }
        let first = plane.state.read().unwrap().sessions[&(src, dst)].tx.clone();
        send(vec![4; MAX_UDP]).await;
        send(vec![5; 1199]).await;
        assert_eq!(next_upload(&mut uploads).await, 1199);
        assert!(first.same_channel(&plane.state.read().unwrap().sessions[&(src, dst)].tx));
        plane.update_plan(Plan {
            routes: vec!["192.0.2.17/32".into()],
            ..Default::default()
        });
        for _ in 0..2 {
            tokio::time::sleep(Duration::from_secs(60)).await;
            send(vec![2; 1200]).await;
            assert_eq!(next_upload(&mut uploads).await, 1200);
            assert!(first.same_channel(&plane.state.read().unwrap().sessions[&(src, dst)].tx));
        }
        // A full reply queue must not stall outgoing datagrams.
        out.try_send((vec![0], dst, src)).unwrap();
        reply.notify_one();
        tokio::time::sleep(Duration::from_millis(1)).await;
        send(vec![3; 1300]).await;
        assert_eq!(next_upload(&mut uploads).await, 1300);
        assert_eq!(rx.recv().await.unwrap().0, vec![0]);
        assert_eq!(rx.recv().await.unwrap(), (vec![42], dst, src));

        send(vec![]).await;
        timeout(Duration::from_secs(1), first.closed())
            .await
            .unwrap();
        assert!(
            plane.state.read().unwrap().sessions.is_empty(),
            "failed socket retained"
        );
        send(vec![3; 1350]).await;
        assert_eq!(next_upload(&mut uploads).await, 1350);
        tokio::time::sleep(Duration::from_secs(91)).await;
        assert!(
            plane.state.read().unwrap().sessions.is_empty(),
            "idle socket retained"
        );
        assert_eq!(plane.udp_budget.available_permits(), UDP_QUEUE_BYTES);
    }

    fn udp_fragments(src: SocketAddr, dst: SocketAddr, data: &[u8]) -> Vec<Vec<u8>> {
        use smoltcp::wire::{IpProtocol, Ipv4Packet, Ipv6Packet, UdpPacket};

        let mut datagram = vec![0; 8 + data.len()];
        let mut udp = UdpPacket::new_unchecked(&mut datagram[..]);
        udp.set_src_port(src.port());
        udp.set_dst_port(dst.port());
        udp.set_len((8 + data.len()) as u16);
        udp.payload_mut().copy_from_slice(data);
        udp.fill_checksum(&src.ip().into(), &dst.ip().into());
        let mut fragments = Vec::new();
        for (i, chunk) in datagram.chunks(1440).enumerate() {
            let offset = (i * 1440) as u16;
            let more = offset as usize + chunk.len() < datagram.len();
            let frame = match (src.ip(), dst.ip()) {
                (IpAddr::V4(src), IpAddr::V4(dst)) => {
                    let len = 20 + chunk.len();
                    let mut ip = Ipv4Packet::new_unchecked(vec![0; len]);
                    ip.set_version(4);
                    ip.set_header_len(20);
                    ip.set_total_len(len as u16);
                    ip.set_ident(23);
                    ip.set_more_frags(more);
                    ip.set_frag_offset(offset);
                    ip.set_hop_limit(64);
                    ip.set_next_header(IpProtocol::Udp);
                    ip.set_src_addr(src);
                    ip.set_dst_addr(dst);
                    ip.fill_checksum();
                    ip.payload_mut().copy_from_slice(chunk);
                    ip.into_inner()
                }
                (IpAddr::V6(src), IpAddr::V6(dst)) => {
                    let mut ip = Ipv6Packet::new_unchecked(vec![0; 48 + chunk.len()]);
                    ip.set_version(6);
                    ip.set_payload_len((8 + chunk.len()) as u16);
                    ip.set_next_header(IpProtocol::Ipv6Frag);
                    ip.set_hop_limit(64);
                    ip.set_src_addr(src);
                    ip.set_dst_addr(dst);
                    let frag = ip.payload_mut();
                    frag[0] = 17;
                    frag[2..4].copy_from_slice(&(offset | u16::from(more)).to_be_bytes());
                    frag[4..8].copy_from_slice(&23u32.to_be_bytes());
                    frag[8..].copy_from_slice(chunk);
                    ip.into_inner()
                }
                _ => unreachable!(),
            };
            fragments.push(frame);
        }
        fragments
    }

    #[tokio::test]
    async fn udp_replies_fit_adapter_mtu_and_reassemble_even_with_a_full_output_queue() {
        use futures_util::FutureExt;
        use smoltcp::wire::Ipv4Packet;
        for (src, dst, threshold) in [
            ("192.0.2.17:443", "198.19.252.1:50001", 1472),
            ("[2001:db8::17]:443", "[fdac:198:19:ffff::1]:50001", 1452),
        ] {
            let src: SocketAddr = src.parse().unwrap();
            let dst: SocketAddr = dst.parse().unwrap();
            let (mut stack, _, udp, _) = StackBuilder::default()
                .mtu(1500)
                .stack_buffer_size(1)
                .enable_udp(true)
                .build()
                .unwrap();
            let (mut reader, mut writer) = udp.unwrap().split();
            for len in [threshold, threshold + 1, 4096, MAX_UDP, 1, 0] {
                let data: Vec<_> = (0..len).map(|i| (i % 251) as u8).collect();
                let send = writer.send((data.clone(), src, dst));
                let receive = async {
                    let mut count = 0;
                    loop {
                        let frame = stack.next().await.unwrap().unwrap();
                        assert!(frame.len() <= 1500, "oversized reply: {}", frame.len());
                        if src.is_ipv4() {
                            assert!(Ipv4Packet::new_checked(&frame[..])
                                .unwrap()
                                .verify_checksum());
                        }
                        count += 1;
                        stack.send(frame).await.unwrap();
                        if let Some(Some((result, source, destination))) =
                            reader.next().now_or_never()
                        {
                            assert_eq!((source, destination), (src, dst));
                            assert_eq!(result, data);
                            assert_eq!(count > 1, len > threshold);
                            break;
                        }
                    }
                };
                timeout(Duration::from_secs(2), async {
                    let (result, _) = tokio::join!(send, receive);
                    result.unwrap();
                })
                .await
                .expect("fragmentation stalled");
            }
        }
    }

    #[tokio::test]
    async fn fragmented_udp_upload_is_routed_once_after_reassembly() {
        struct Upload(SocketAddr, mpsc::UnboundedSender<(SocketAddr, Vec<u8>)>);
        impl DatagramConn for Upload {
            fn send<'a>(&'a self, data: &'a [u8]) -> BoxFuture<'a, Result<usize>> {
                Box::pin(async move {
                    self.1.send((self.0, data.to_vec()))?;
                    Ok(data.len())
                })
            }

            fn recv<'a>(&'a self, _: &'a mut [u8]) -> BoxFuture<'a, Result<usize>> {
                Box::pin(std::future::pending())
            }
        }
        let (sent, mut uploaded) = mpsc::unbounded_channel();
        let direct = Arc::new(MockDirect {
            tcp: None,
            udp: Some(Arc::new(move |target| {
                let conn = Upload(target, sent.clone());
                Box::pin(async move { Ok(Arc::new(conn) as Arc<dyn DatagramConn>) })
            })),
        });
        let plan = Plan {
            routes: vec!["10.110.167.11/32".into()],
            ..Default::default()
        };
        let plane = PacketPlane::new(plan, ADDRESS_SETS[0], direct);
        let (to_plane, input) = mpsc::channel(64);
        let (output, _from_plane) = mpsc::channel(64);
        let handle = plane.attach_channels(input, output).unwrap();
        let mut payload = vec![0x5a; 4096];
        // Data at the start of a continuation can look like another UDP header.
        payload[1432..1440].copy_from_slice(&[0x12, 0x34, 0, 80, 0, 12, 0, 0]);
        for (src, dst, matched) in [
            ("198.19.252.1:50001", "10.110.167.11:443", true),
            ("198.19.252.1:50001", "192.0.2.17:443", false),
            ("[fdac:198:19:ffff::1]:50001", "[2001:db8::17]:443", false),
        ] {
            let dst = dst.parse().unwrap();
            for frame in udp_fragments(src.parse().unwrap(), dst, &payload)
                .into_iter()
                .rev()
            {
                to_plane.send(frame).await.unwrap();
            }
            if matched {
                continue;
            }
            let (target, data) = timeout(Duration::from_secs(1), uploaded.recv())
                .await
                .expect("fragmented upload lost")
                .unwrap();
            assert_eq!(target, dst);
            assert_eq!(data.len(), payload.len());
            assert_eq!(data, payload);
        }
        assert!(uploaded.try_recv().is_err());
        handle.shutdown().await;
    }

    #[tokio::test(start_paused = true)]
    async fn udp_reassembly_rejects_overlap_corruption_and_expired_fragments() {
        use futures_util::FutureExt;

        let (mut stack, _, udp, _) = StackBuilder::default().enable_udp(true).build().unwrap();
        let (mut reader, _writer) = udp.unwrap().split();
        let src = "198.19.252.1:50001".parse().unwrap();
        let dst = "192.0.2.17:443".parse().unwrap();
        let data = vec![0x42; 2000];
        let fragments = udp_fragments(src, dst, &data);
        // An overlapping fragment invalidates the previous assembly.
        for i in [0, 0, 1] {
            stack.send(fragments[i].clone()).await.unwrap();
            assert!(reader.next().now_or_never().is_none());
        }
        // The stale tail must not complete a new datagram with the same ID.
        tokio::time::advance(Duration::from_secs(16)).await;
        stack.send(fragments[0].clone()).await.unwrap();
        assert!(reader.next().now_or_never().is_none());
        let mut corrupt = fragments[1].clone();
        *corrupt.last_mut().unwrap() ^= 1;
        stack.send(corrupt).await.unwrap();
        assert!(reader.next().now_or_never().is_none());
        for frame in fragments {
            stack.send(frame).await.unwrap();
        }
        assert_eq!(
            reader.next().now_or_never().flatten(),
            Some((data, src, dst))
        );
    }

    #[tokio::test]
    async fn udp_fragment_checksum_can_be_omitted_only_for_ipv4() {
        use futures_util::FutureExt;

        let (mut stack, _, udp, _) = StackBuilder::default().enable_udp(true).build().unwrap();
        let (mut reader, _writer) = udp.unwrap().split();
        for (src, dst, len, header_len) in [
            ("198.19.252.1:50001", "192.0.2.17:443", 2000, 20),
            (
                "[fdac:198:19:ffff::1]:50001",
                "[2001:db8::17]:443",
                2000,
                48,
            ),
            ("[fdac:198:19:ffff::1]:50001", "[2001:db8::17]:443", 100, 48),
        ] {
            let src: SocketAddr = src.parse().unwrap();
            let dst = dst.parse().unwrap();
            let data = vec![0x42; len];
            let mut frames = udp_fragments(src, dst, &data);
            frames[0][header_len + 6..header_len + 8].fill(0);
            for frame in frames {
                stack.send(frame).await.unwrap();
            }
            assert_eq!(
                reader.next().now_or_never(),
                src.is_ipv4().then_some(Some((data, src, dst)))
            );
        }
    }

    #[tokio::test]
    async fn unmatched_udp_relays_datagrams_and_icmp_is_ignored() {
        struct EchoUdp(Notify);
        impl DatagramConn for EchoUdp {
            fn send<'a>(&'a self, data: &'a [u8]) -> BoxFuture<'a, Result<usize>> {
                Box::pin(async move {
                    assert_eq!(data, b"udp-ping");
                    self.0.notify_one();
                    Ok(data.len())
                })
            }
            fn recv<'a>(&'a self, buf: &'a mut [u8]) -> BoxFuture<'a, Result<usize>> {
                Box::pin(async move {
                    self.0.notified().await;
                    let reply = b"udp-pong";
                    buf[..reply.len()].copy_from_slice(reply);
                    Ok(reply.len())
                })
            }
        }

        let plan = Plan {
            id: TEST_ID.to_string(),
            port: 18080,
            routes: vec!["10.110.167.11/32".to_string()],
            ..Default::default()
        };
        let direct = Arc::new(MockDirect {
            tcp: None,
            udp: Some(Arc::new(|target| {
                assert_eq!(target, "192.0.2.17:443".parse().unwrap());
                Box::pin(async { Ok(Arc::new(EchoUdp(Notify::new())) as Arc<dyn DatagramConn>) })
            })),
        });
        let plane = PacketPlane::new(plan, ADDRESS_SETS[0], direct);
        let (to_plane_tx, to_plane_rx) = mpsc::channel(64);
        let (from_plane_tx, mut from_plane_rx) = mpsc::channel(64);
        let handle = plane
            .clone()
            .attach_channels(to_plane_rx, from_plane_tx)
            .unwrap();

        // Send a raw IPv4 ICMP Echo Request and verify zero reply packets are emitted.
        let mut icmp_pkt = vec![
            0x45, 0x00, 0x00, 0x1c, 0x00, 0x01, 0x00, 0x00, 64, 1, 0x00, 0x00, 198, 19, 252, 1,
            192, 0, 2, 17, 8, 0, 0xf7, 0xff, 0x00, 0x00, 0x00, 0x00,
        ];
        // Compute IPv4 header checksum.
        let ip_sum: u32 = icmp_pkt[..20]
            .as_chunks::<2>()
            .0
            .iter()
            .map(|c| u32::from(u16::from_be_bytes(*c)))
            .sum();
        let ip_sum = (ip_sum & 0xffff) + (ip_sum >> 16);
        let ip_csum = !(ip_sum as u16);
        icmp_pkt[10..12].copy_from_slice(&ip_csum.to_be_bytes());
        to_plane_tx.send(icmp_pkt).await.unwrap();
        assert!(
            timeout(Duration::from_millis(120), from_plane_rx.recv())
                .await
                .is_err(),
            "adapter must not answer ICMP echo requests"
        );

        // Send a raw IPv4 UDP packet to an unmatched IP and expect the direct relay reply.
        let payload = b"udp-ping";
        let udp_len = (8 + payload.len()) as u16;
        let total_len = 20 + udp_len;
        let mut udp_pkt = vec![
            0x45,
            0x00,
            (total_len >> 8) as u8,
            total_len as u8,
            0x00,
            0x02,
            0x00,
            0x00,
            64,
            17,
            0x00,
            0x00,
            198,
            19,
            252,
            1,
            192,
            0,
            2,
            17,
            (50001u16 >> 8) as u8,
            50001u16 as u8,
            (443u16 >> 8) as u8,
            443u16 as u8,
            (udp_len >> 8) as u8,
            udp_len as u8,
            0x00,
            0x00,
        ];
        udp_pkt.extend_from_slice(payload);
        let ip_sum: u32 = udp_pkt[..20]
            .as_chunks::<2>()
            .0
            .iter()
            .map(|c| u32::from(u16::from_be_bytes(*c)))
            .sum();
        let ip_sum = (ip_sum & 0xffff) + (ip_sum >> 16);
        let ip_csum = !(ip_sum as u16);
        udp_pkt[10..12].copy_from_slice(&ip_csum.to_be_bytes());
        to_plane_tx.send(udp_pkt).await.unwrap();

        let reply = timeout(Duration::from_secs(2), from_plane_rx.recv())
            .await
            .expect("timed out waiting for UDP reply")
            .expect("UDP reply missing");
        assert!(reply.len() >= 28 + 8);
        assert_eq!(&reply[28..], b"udp-pong");

        handle.shutdown().await;
    }

    #[tokio::test]
    async fn malformed_ip_and_udp_frames_do_not_stop_dns_processing() {
        let plan = Plan {
            id: TEST_ID.to_string(),
            port: 18080,
            suffix: vec!["corp.test".to_string()],
            ..Default::default()
        };
        let direct = Arc::new(MockDirect {
            tcp: None,
            udp: None,
        });
        let plane = PacketPlane::new(plan, ADDRESS_SETS[0], direct);
        let (to_plane_tx, to_plane_rx) = mpsc::channel(64);
        let (from_plane_tx, mut from_plane_rx) = mpsc::channel(64);
        let handle = plane
            .clone()
            .attach_channels(to_plane_rx, from_plane_tx)
            .unwrap();

        // 1. Completely invalid IP header (triggers Stack::start_send InvalidInput).
        to_plane_tx.send(vec![0xff, 0x00, 0x01]).await.unwrap();

        // 2. Valid IPv4 header carrying a truncated 4-byte UDP payload (triggers
        //    UdpPacket::new_checked failure inside netstack-smoltcp UDP ReadHalf).
        let mut bad_udp = vec![
            0x45, 0x00, 0x00, 0x18, 0x00, 0x03, 0x00, 0x00, 64, 17, 0x00, 0x00, 198, 19, 252, 1,
            198, 19, 252, 2, 0x00, 0x35, 0x00, 0x35,
        ];
        let sum: u32 = bad_udp[..20]
            .as_chunks::<2>()
            .0
            .iter()
            .map(|c| u32::from(u16::from_be_bytes(*c)))
            .sum();
        let sum = (sum & 0xffff) + (sum >> 16);
        let csum = !(sum as u16);
        bad_udp[10..12].copy_from_slice(&csum.to_be_bytes());
        to_plane_tx.send(bad_udp).await.unwrap();

        // 3. Follow with a valid DNS UDP query to the virtual DNS IP and verify a reply arrives.
        let dns_query = pack_dns_query(0x1337, "app.corp.test.", DNS_TYPE_A);
        let udp_len = (8 + dns_query.len()) as u16;
        let total_len = 20 + udp_len;
        let mut dns_pkt = vec![
            0x45,
            0x00,
            (total_len >> 8) as u8,
            total_len as u8,
            0x00,
            0x04,
            0x00,
            0x00,
            64,
            17,
            0x00,
            0x00,
            198,
            19,
            252,
            1,
            198,
            19,
            252,
            2,
            (54321u16 >> 8) as u8,
            54321u16 as u8,
            0x00,
            0x35,
            (udp_len >> 8) as u8,
            udp_len as u8,
            0x00,
            0x00,
        ];
        dns_pkt.extend_from_slice(&dns_query);
        let sum: u32 = dns_pkt[..20]
            .as_chunks::<2>()
            .0
            .iter()
            .map(|c| u32::from(u16::from_be_bytes(*c)))
            .sum();
        let sum = (sum & 0xffff) + (sum >> 16);
        let csum = !(sum as u16);
        dns_pkt[10..12].copy_from_slice(&csum.to_be_bytes());
        to_plane_tx.send(dns_pkt).await.unwrap();

        let reply = timeout(Duration::from_secs(2), from_plane_rx.recv())
            .await
            .expect("DNS query after malformed frames should still get a reply")
            .expect("DNS reply missing");
        assert!(reply.len() > 28);
        let answer_ip =
            extract_first_answer_ip(&reply[28..]).expect("DNS reply should carry FakeIP A record");
        let fake4 = IpNet::from_str(ADDRESS_SETS[0].fake4).unwrap();
        assert!(fake4.contains(&answer_ip));

        handle.shutdown().await;
    }

    #[tokio::test]
    async fn fatal_data_plane_exit_and_stack_drop_cancel_packet_plane() {
        let direct = Arc::new(MockDirect {
            tcp: None,
            udp: None,
        });

        let plane1 = PacketPlane::new(Plan::default(), ADDRESS_SETS[0], direct.clone());
        let (to_plane_tx, to_plane_rx) = mpsc::channel(8);
        let (from_plane_tx, _from_plane_rx) = mpsc::channel(8);
        let handle1 = plane1
            .clone()
            .attach_channels(to_plane_rx, from_plane_tx)
            .unwrap();
        assert!(!plane1.cancel.is_cancelled());
        drop(to_plane_tx);
        timeout(Duration::from_secs(1), plane1.cancel.cancelled())
            .await
            .expect("fatal channel close should cancel packet plane");
        handle1.shutdown().await;

        let plane2 = PacketPlane::new(Plan::default(), ADDRESS_SETS[0], direct);
        let (_to_plane_tx, to_plane_rx2) = mpsc::channel(8);
        let (from_plane_tx2, _from_plane_rx2) = mpsc::channel(8);
        let handle2 = plane2
            .clone()
            .attach_channels(to_plane_rx2, from_plane_tx2)
            .unwrap();
        assert!(!plane2.cancel.is_cancelled());
        drop(handle2);
        assert!(
            plane2.cancel.is_cancelled(),
            "dropping StackHandle must cancel packet plane"
        );
    }
}
