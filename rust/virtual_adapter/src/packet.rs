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
use tokio::sync::{mpsc, Mutex, Notify, Semaphore};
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

pub struct StackHandle {
    cancel: CancellationToken,
    tasks: Vec<JoinHandle<()>>,
}

impl StackHandle {
    pub async fn shutdown(self) {
        self.cancel.cancel();
        let wait_all = async {
            for task in self.tasks {
                let _ = task.await;
            }
        };
        let _ = timeout(Duration::from_secs(3), wait_all).await;
    }
}

type UdpSessionTable = Arc<Mutex<HashMap<(SocketAddr, SocketAddr), mpsc::Sender<Vec<u8>>>>>;

struct PacketRoutingState {
    plan: Plan,
    rules: Vec<IpNet>,
}

pub struct PacketPlane {
    pub cancel: CancellationToken,
    state: StdRwLock<PacketRoutingState>,
    pub dns: Arc<SplitDns>,
    direct: Arc<dyn DirectTransport>,
    slots: Arc<Semaphore>,
}

impl PacketPlane {
    pub fn new(plan: Plan, addresses: AddressSet, direct: Arc<dyn DirectTransport>) -> Arc<Self> {
        let rules = prefixes(&plan.routes);
        let dns = Arc::new(SplitDns::new(plan.clone(), addresses));
        Arc::new(Self {
            cancel: CancellationToken::new(),
            state: StdRwLock::new(PacketRoutingState { plan, rules }),
            dns,
            direct,
            slots: Arc::new(Semaphore::new(MAX_CONCURRENT_SLOTS)),
        })
    }

    pub fn update_plan(&self, plan: Plan) {
        self.dns.update_plan(plan.clone());
        let rules = prefixes(&plan.routes);
        *self.state.write().expect("packet routing lock") = PacketRoutingState { plan, rules };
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
            let mut buf = vec![0u8; 65536];
            loop {
                let n = tokio::select! {
                    biased;
                    _ = cancel_rx.cancelled() => break,
                    res = dev_rx.recv(&mut buf) => match res {
                        Ok(n) if n > 0 => n,
                        Ok(_) => continue,
                        Err(_) => break,
                    }
                };
                match stack_sink.send(buf[..n].to_vec()).await {
                    Ok(()) => {}
                    Err(err) if err.kind() == io::ErrorKind::InvalidInput => continue,
                    Err(_) => break,
                }
            }
        });

        let cancel_tx = self.cancel.clone();
        let dev_tx = device;
        let stack_to_tun = tokio::spawn(async move {
            loop {
                let pkt = tokio::select! {
                    biased;
                    _ = cancel_tx.cancelled() => break,
                    item = stack_stream.next() => match item {
                        Some(Ok(pkt)) => pkt,
                        _ => break,
                    }
                };
                match dev_tx.send(&pkt).await {
                    Ok(_) => {}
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
            loop {
                let pkt = tokio::select! {
                    biased;
                    _ = cancel_rx.cancelled() => break,
                    item = rx.recv() => match item {
                        Some(pkt) => pkt,
                        None => break,
                    }
                };
                match stack_sink.send(pkt).await {
                    Ok(()) => {}
                    Err(err) if err.kind() == io::ErrorKind::InvalidInput => continue,
                    Err(_) => break,
                }
            }
        });

        let cancel_tx = self.cancel.clone();
        let stack_to_chan = tokio::spawn(async move {
            loop {
                let pkt = tokio::select! {
                    biased;
                    _ = cancel_tx.cancelled() => break,
                    item = stack_stream.next() => match item {
                        Some(Ok(pkt)) => pkt,
                        _ => break,
                    }
                };
                if tx.send(pkt).await.is_err() {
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
            tokio::select! {
                biased;
                _ = cancel_runner.cancelled() => {}
                _ = runner => {}
            }
        }));

        let plane_tcp = self.clone();
        tasks.push(tokio::spawn(async move {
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
            loop {
                let msg = tokio::select! {
                    biased;
                    _ = cancel_udp_tx.cancelled() => break,
                    msg = udp_out_rx.recv() => match msg {
                        Some(m) => m,
                        None => break,
                    }
                };
                match udp_sink.send(msg).await {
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
        let udp_sessions: UdpSessionTable = Arc::new(Mutex::new(HashMap::new()));
        tasks.push(tokio::spawn(async move {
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
                    .handle_udp_packet(payload, src_addr, dst_addr, &udp_out_tx, &udp_sessions)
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
        let (name, fake) = self.dns.name_for(target.ip());
        if fake && name.is_none() {
            return; // expired or unowned synthetic address
        }
        let (global, port, ip_matched) = self.routing_snapshot(target.ip());
        let matched = global || fake || ip_matched;
        let authority = match name {
            Some(host) => format_host_port(&host, target.port()),
            None => target.to_string(),
        };

        let dial_fut = async {
            match open_connect(port, &authority, !matched).await {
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
        sessions: &UdpSessionTable,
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

        let (_, fake) = self.dns.name_for(target.ip());
        let (global, _, ip_matched) = self.routing_snapshot(target.ip());
        if fake || global || ip_matched {
            // Matched or synthetic UDP is dropped rather than leaking directly.
            return;
        }

        let key = (src_addr, dst_addr);
        if let Some(existing) = sessions.lock().await.get(&key).cloned() {
            let _ = existing.try_send(payload);
            return;
        }

        let Ok(permit) = self.slots.clone().try_acquire_owned() else {
            return;
        };
        let (pkt_tx, mut pkt_rx) = mpsc::channel::<Vec<u8>>(64);
        let _ = pkt_tx.try_send(payload);
        sessions.lock().await.insert(key, pkt_tx);

        let plane = self.clone();
        let out_tx = udp_out_tx.clone();
        let sessions = sessions.clone();
        tokio::spawn(async move {
            let _permit = permit;
            let dial_res = tokio::select! {
                biased;
                _ = plane.cancel.cancelled() => None,
                res = timeout(Duration::from_secs(9), plane.direct.dial_udp(target)) => res.ok().and_then(|r| r.ok()),
            };
            let Some(conn) = dial_res else {
                sessions.lock().await.remove(&key);
                return;
            };

            let send_conn = conn.clone();
            let send_cancel = plane.cancel.clone();
            let send_task = tokio::spawn(async move {
                loop {
                    let data = tokio::select! {
                        biased;
                        _ = send_cancel.cancelled() => break,
                        res = timeout(Duration::from_secs(90), pkt_rx.recv()) => match res {
                            Ok(Some(d)) => d,
                            _ => break,
                        }
                    };
                    if timeout(Duration::from_secs(10), send_conn.send(&data))
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
            });

            let mut buf = vec![0u8; MAX_UDP];
            loop {
                let n = tokio::select! {
                    biased;
                    _ = plane.cancel.cancelled() => break,
                    res = timeout(Duration::from_secs(90), conn.recv(&mut buf)) => match res {
                        Ok(Ok(n)) if n > 0 => n,
                        _ => break,
                    }
                };
                if timeout(
                    Duration::from_secs(10),
                    out_tx.send((buf[..n].to_vec(), dst_addr, src_addr)),
                )
                .await
                .is_err()
                {
                    break;
                }
            }

            send_task.abort();
            sessions.lock().await.remove(&key);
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
        if self.matches_ip(target.ip()) {
            return None;
        }
        let work = async {
            let conn = self.direct.dial_udp(target).await.ok()?;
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
        let (_, port, matched) = self.routing_snapshot(target.ip());
        let work = async {
            let mut conn: BoxStream = if !matched {
                self.direct.dial_tcp(target).await.ok()?
            } else {
                open_connect(port, &target.to_string(), false).await.ok()?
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

    fn matches_ip(&self, ip: IpAddr) -> bool {
        self.state
            .read()
            .expect("packet routing lock")
            .rules
            .iter()
            .any(|rule| rule.contains(&ip))
    }

    fn routing_snapshot(&self, ip: IpAddr) -> (bool, u16, bool) {
        let state = self.state.read().expect("packet routing lock");
        (
            state.plan.global,
            state.plan.port_u16(),
            state.rules.iter().any(|rule| rule.contains(&ip)),
        )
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
    select_route: bool,
) -> std::result::Result<BoxStream, ConnectError> {
    let mut stream = TcpStream::connect(("127.0.0.1", port))
        .await
        .map_err(|e| ConnectError::Other(e.into()))?;
    let _ = stream.set_nodelay(true);

    let extra = if select_route {
        format!("{ADAPTER_ROUTE_HEADER}: select\r\n")
    } else {
        String::new()
    };
    let request = format!("CONNECT {authority} HTTP/1.1\r\nHost: {authority}\r\n{extra}\r\n");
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

    if select_route && status_code == 409 && route_header.as_deref() == Some("direct") {
        return Err(ConnectError::UseOriginalNetwork);
    }
    if status_code != 200 {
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
            r = tokio::io::copy(&mut client_read, &mut out_write) => r,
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
            r = tokio::io::copy(&mut out_read, &mut client_write) => r,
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

        let mut sent = send_bytes.is_none();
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
            if !sent && sock.can_send() {
                if let Some(payload) = send_bytes {
                    sock.send_slice(payload).unwrap();
                    sent = true;
                }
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
                bail!("client timed out (state={:?})", sock.state());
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
    async fn unmatched_traffic_uses_original_exit_and_matched_udp_is_rejected() {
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

        // An explicitly matched UDP target must not use the direct exit.
        let (udp_out_tx, _udp_out_rx) = mpsc::channel(4);
        let sessions: UdpSessionTable = Arc::new(Mutex::new(HashMap::new()));
        let src = SocketAddr::from_str("198.19.252.1:50000").unwrap();
        let dst = SocketAddr::from_str("10.110.167.11:443").unwrap();
        plane
            .handle_udp_packet(b"hello".to_vec(), src, dst, &udp_out_tx, &sessions)
            .await;
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(
            !udp_called.load(Ordering::SeqCst),
            "matched UDP fell back to the original route"
        );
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

    #[tokio::test]
    async fn unmatched_udp_relays_datagrams_and_icmp_is_ignored() {
        struct EchoUdp;
        impl DatagramConn for EchoUdp {
            fn send<'a>(&'a self, data: &'a [u8]) -> BoxFuture<'a, Result<usize>> {
                Box::pin(async move { Ok(data.len()) })
            }
            fn recv<'a>(&'a self, buf: &'a mut [u8]) -> BoxFuture<'a, Result<usize>> {
                Box::pin(async move {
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
            udp: Some(Arc::new(|_| {
                Box::pin(async { Ok(Arc::new(EchoUdp) as Arc<dyn DatagramConn>) })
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
}
