//! Mosh transport lifecycle. One owner keeps the cipher and packet counter
//! alive across UDP port changes. Socket errors after attachment are transient.
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::time::Duration;

use anyhow::{anyhow, bail, Result};
use tokio::net::UdpSocket;
use tokio::sync::watch;
use tokio::time::{sleep_until, timeout, Instant};
use zeroize::Zeroizing;

use super::input::Input;
use super::packet::{Packets, CHUNK, MAX_PACKET};
use super::protocol::{Dimensions, Update, END, VERSION};
use super::screen::Screen;
use super::Bootstrap;

const ATTACH_TIMEOUT: Duration = Duration::from_secs(12);
const KEEPALIVE: Duration = Duration::from_secs(3);
const INTERRUPT: Duration = Duration::from_secs(6);
const REBIND: Duration = Duration::from_secs(9);
const INPUT_DELAY: Duration = Duration::from_millis(8);
const ACK_DELAY: Duration = Duration::from_millis(30);
const NO_TIME: u16 = u16::MAX;
const NEGOTIATION_FAILED: &str = "Mosh 协议协商失败，请检查 mosh-server 版本";

pub(crate) struct Session {
    peer: SocketAddr,
    socket: UdpSocket,
    packets: Packets,
    input: Input,
    screen: Screen,
    clock: Clock,
    last_seen: Instant,
    rebind_at: Instant,
    send_at: Instant,
    retries: u32,
    group: u64,
    cached: Option<Transmission>,
    pub(crate) interrupted: watch::Sender<bool>,
    pub(crate) output: Option<Vec<u8>>,
}

struct Transmission {
    // A retry may reuse compressed fragments, never the encrypted packets.
    states: (u64, u64, u64),
    bytes: Zeroizing<Vec<u8>>,
}

async fn socket(peer: SocketAddr) -> std::io::Result<UdpSocket> {
    let bind_ip = match peer {
        SocketAddr::V4(_) => IpAddr::V4(Ipv4Addr::UNSPECIFIED),
        SocketAddr::V6(_) => IpAddr::V6(Ipv6Addr::UNSPECIFIED),
    };
    let udp = UdpSocket::bind((bind_ip, 0)).await?;
    udp.connect(peer).await?;
    Ok(udp)
}

impl Session {
    async fn bind(bootstrap: Bootstrap, cols: u16, rows: u16) -> Result<Self> {
        let peer = bootstrap.server_addr();
        let socket = socket(peer)
            .await
            .map_err(|_| anyhow!("无法创建 Mosh UDP 连接，请检查本机网络"))?;
        let now = Instant::now();
        let mut client = Self {
            peer,
            socket,
            packets: Packets::new(&bootstrap.key),
            input: Input::default(),
            screen: Screen::new(cols, rows),
            clock: Clock::new(now),
            last_seen: now,
            rebind_at: now + REBIND,
            send_at: now,
            retries: 0,
            group: 0,
            cached: None,
            interrupted: watch::channel(false).0,
            output: None,
        };
        drop(bootstrap);
        client.resize(cols, rows);
        Ok(client)
    }

    pub(crate) async fn connect(
        bootstrap: Bootstrap,
        cols: u16,
        rows: u16,
        cancelled: impl std::future::Future<Output = ()>,
    ) -> Result<Self> {
        let mut client = Self::bind(bootstrap, cols, rows).await?;
        // Binding a UDP socket is not proof of a working Mosh session.
        let attached = tokio::select! {
            biased;
            _ = cancelled => Err(anyhow!("连接已取消")),
            _ = tokio::time::sleep(ATTACH_TIMEOUT) =>
                Err(anyhow!("Mosh 无法连接，请检查服务器 UDP 端口和防火墙")),
            result = async {
                while client.screen.current == 0 {
                    client.step().await?;
                }
                Ok(())
            } => result,
        };
        if let Err(error) = attached {
            // In one-way loss the server may already consider us connected.
            // Send END with the same key and counter before dropping the socket.
            let _ = timeout(Duration::from_millis(400), client.shutdown()).await;
            return Err(error);
        }
        Ok(client)
    }

    pub(crate) fn can_read_input(&self) -> bool {
        self.input.can_read()
    }

    pub(crate) fn type_bytes(&mut self, bytes: Vec<u8>) {
        self.input.type_bytes(Zeroizing::new(bytes));
        self.schedule_input();
    }

    pub(crate) fn resize(&mut self, cols: u16, rows: u16) {
        self.input.resize(Dimensions::new(cols, rows));
        self.schedule_input();
    }

    fn schedule_input(&mut self) {
        if self.input.ready() {
            self.send_at = self.send_at.min(Instant::now() + INPUT_DELAY);
        }
    }

    pub(crate) fn finished(&self) -> bool {
        self.screen.current == END
    }

    fn deadline(&self) -> Instant {
        let probe = if *self.interrupted.borrow() {
            self.rebind_at
        } else {
            self.last_seen + INTERRUPT
        };
        self.send_at.min(probe)
    }

    /// Run one transport event. The terminal driver can concurrently wait for
    /// local I/O without another task owning a socket or an unbounded queue.
    pub(crate) async fn step(&mut self) -> Result<()> {
        let mut buffer = [0; MAX_PACKET + 1];
        let deadline = self.deadline();
        tokio::select! {
            biased;
            _ = sleep_until(deadline) => self.tick().await?,
            received = self.socket.recv(&mut buffer) => {
                match received {
                    Ok(n) => self.receive(&buffer[..n])?,
                    // A connected UDP socket may report ICMP asynchronously.
                    Err(_) => sleep_until(deadline.min(Instant::now() + Duration::from_millis(50))).await,
                }
            }
        }
        Ok(())
    }

    fn receive(&mut self, bytes: &[u8]) -> Result<()> {
        let now = Instant::now();
        let Some(packet) = self.packets.open(bytes, now) else {
            return Ok(());
        };
        self.clock.receive(now, packet.timestamp, packet.reply);
        self.last_seen = now;
        self.rebind_at = now + REBIND;
        if *self.interrupted.borrow() {
            self.interrupted.send_replace(false);
        }
        let Some(update) = packet.update else {
            return Ok(());
        };
        if update.version != VERSION {
            bail!(NEGOTIATION_FAILED);
        }
        if update.ack > self.input.acknowledged && update.ack <= self.input.last_sent {
            self.input.acknowledge(update.ack);
            self.cached = None;
            self.retries = 0;
            self.schedule_input();
        }
        if !update.delta.is_empty() || update.base != self.screen.current || update.target == END {
            self.send_at = self.send_at.min(now + ACK_DELAY);
        }
        // Freeze the advertised screen number when the renderer can't consume
        // more. The peer can then supply one cumulative update when we resume.
        if self.output.is_none() {
            self.output = self.screen.accept(update).filter(|data| !data.is_empty());
        }
        Ok(())
    }

    async fn tick(&mut self) -> Result<()> {
        let now = Instant::now();
        if now >= self.last_seen + INTERRUPT && !*self.interrupted.borrow() {
            self.interrupted.send_replace(true);
        }
        if now >= self.rebind_at {
            self.rebind_at = now + REBIND;
            if let Ok(next) = socket(self.peer).await {
                self.socket = next;
                self.send_at = now;
            }
        }
        if now < self.send_at {
            return Ok(());
        }
        let fresh_input = self.input.ready();
        self.input.prepare();
        self.send_at = now
            + if self.input.waiting_for_ack() {
                self.retries = if fresh_input {
                    0
                } else {
                    (self.retries + 1).min(5)
                };
                (self.clock.retry() * (1 << self.retries)).min(Duration::from_secs(1))
            } else if *self.interrupted.borrow() {
                Duration::from_secs(1)
            } else {
                KEEPALIVE
            };
        self.transmit(false).await
    }

    async fn transmit(&mut self, closing: bool) -> Result<()> {
        let target = if closing { END } else { self.input.last_sent };
        let states = (self.input.acknowledged, target, self.screen.current);
        if self.cached.as_ref().is_none_or(|t| t.states != states) {
            let update = if closing {
                Update {
                    version: VERSION,
                    base: states.0,
                    target,
                    ack: states.2,
                    discard_before: states.0,
                    ..Default::default()
                }
            } else {
                self.input.update(self.screen.current)
            };
            self.group += 1;
            let bytes = update
                .compress()
                .ok_or_else(|| anyhow!(NEGOTIATION_FAILED))?;
            self.cached = Some(Transmission { states, bytes });
        }
        let compressed = &self.cached.as_ref().unwrap().bytes;
        let chunks = compressed.chunks(CHUNK);
        let count = chunks.len();
        for (i, fragment) in chunks.enumerate() {
            let clocks = self.clock.send(Instant::now());
            let packet = self
                .packets
                .seal(self.group, i as u16, i + 1 == count, clocks, fragment)
                .ok_or_else(|| anyhow!(NEGOTIATION_FAILED))?;
            if self.socket.send(&packet).await.is_err() {
                break;
            }
        }
        Ok(())
    }

    /// END in the target requests shutdown, END in the ACK confirms it. Bound
    /// retries so closing an offline terminal cannot keep the app alive.
    pub(crate) async fn shutdown(&mut self) {
        let _ = timeout(Duration::from_secs(2), async {
            let mut buffer = [0; MAX_PACKET + 1];
            for attempt in 0..10 {
                if self.transmit(true).await.is_err() {
                    return;
                }
                let until = Instant::now() + Duration::from_millis(180);
                loop {
                    tokio::select! {
                        biased;
                        _ = sleep_until(until) => break,
                        result = self.socket.recv(&mut buffer) => {
                            let Ok(n) = result else { sleep_until(until).await; break };
                            let Some(update) = self.packets.open(&buffer[..n], Instant::now())
                                .and_then(|packet| packet.update) else { continue };
                            if update.version != VERSION { continue; }
                            if update.ack == END { return; }
                            if update.target == END {
                                self.screen.current = END;
                                let _ = self.transmit(true).await;
                                return;
                            }
                        }
                    }
                }
                if self.finished() && attempt >= 2 {
                    return;
                }
            }
        })
        .await;
    }
}

/// Echo the peer's millisecond clock after subtracting local ACK delay from
/// the measured round trip. Clocks wrap independently every 65.536 seconds.
struct Clock {
    start: Instant,
    echo: Option<(Instant, u16)>,
    estimate: Option<(f64, f64)>,
}

impl Clock {
    fn new(start: Instant) -> Self {
        Self {
            start,
            echo: None,
            estimate: None,
        }
    }

    fn stamp(&self, now: Instant) -> u16 {
        (now.duration_since(self.start).as_millis() as u16).min(NO_TIME - 1)
    }

    fn receive(&mut self, now: Instant, stamp: u16, echo: u16) {
        if stamp != NO_TIME {
            self.echo = Some((now, stamp));
        }
        let elapsed = self.stamp(now).wrapping_sub(echo);
        if echo == NO_TIME || elapsed > 5000 {
            return;
        }
        let sample = f64::from(elapsed.max(1));
        self.estimate = Some(match self.estimate {
            None => (sample, sample / 2.0),
            Some((avg, deviation)) => (
                avg * 0.875 + sample * 0.125,
                deviation * 0.75 + (avg - sample).abs() * 0.25,
            ),
        });
    }

    fn send(&mut self, now: Instant) -> (u16, u16) {
        let reply = self.echo.take().and_then(|(when, stamp)| {
            let elapsed = now.duration_since(when).as_millis();
            (elapsed < 1000).then_some(stamp.wrapping_add(elapsed as u16))
        });
        (self.stamp(now), reply.unwrap_or(NO_TIME))
    }

    fn retry(&self) -> Duration {
        let ms = self.estimate.map_or(300., |(avg, dev)| avg + 4. * dev);
        Duration::from_millis(ms.clamp(80., 1000.) as u64)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mosh::packet::tests::{incoming, outgoing};
    use tokio::time::advance;

    async fn fixture() -> (UdpSocket, Bootstrap) {
        fixture_on(Ipv4Addr::LOCALHOST.into()).await
    }

    async fn fixture_on(ip: IpAddr) -> (UdpSocket, Bootstrap) {
        let server = UdpSocket::bind((ip, 0)).await.unwrap();
        let peer = server.local_addr().unwrap();
        (
            server,
            Bootstrap {
                peer,
                key: Zeroizing::new([42; 16]),
            },
        )
    }

    #[test]
    fn clocks_handle_rollover_and_compensate_for_delayed_ack() {
        let start = Instant::now();
        let mut clock = Clock::new(start);
        let then = start + Duration::from_millis(65530);
        let sent = clock.send(then);
        assert_eq!(sent, (65530, NO_TIME));
        let received = then + Duration::from_millis(40);
        clock.receive(received, 65520, sent.0);
        assert_eq!(clock.retry(), Duration::from_millis(120));
        let later = received + Duration::from_millis(20);
        assert_eq!(clock.send(later).1, 4);
        assert_eq!(clock.send(later).1, NO_TIME);
        clock.receive(later, 42, NO_TIME);
        assert_eq!(clock.send(later + KEEPALIVE).1, NO_TIME);
    }

    #[tokio::test(start_paused = true)]
    async fn blackholed_bootstrap_times_out_without_exposing_a_terminal() {
        let (_server, bootstrap) = fixture().await;
        let started = Instant::now();
        let error = Session::connect(bootstrap, 80, 24, std::future::pending())
            .await
            .err()
            .unwrap();
        assert!(error.to_string().contains("防火墙"));
        assert!(started.elapsed() >= ATTACH_TIMEOUT);
        assert!(started.elapsed() < ATTACH_TIMEOUT + Duration::from_secs(1));
    }

    #[tokio::test(start_paused = true)]
    async fn roaming_changes_port_but_never_reuses_an_encryption_nonce() {
        for ip in [
            IpAddr::V4(Ipv4Addr::LOCALHOST),
            IpAddr::V6(Ipv6Addr::LOCALHOST),
        ] {
            check_roaming(ip).await;
        }
    }

    async fn check_roaming(ip: IpAddr) {
        let (server, bootstrap) = fixture_on(ip).await;
        let mut session = Session::bind(bootstrap, 80, 24).await.unwrap();
        let mut bytes = [0; MAX_PACKET];
        session.tick().await.unwrap();
        let (n, addr) = server.recv_from(&mut bytes).await.unwrap();
        let (sequence, initial) = outgoing(&bytes[..n]);
        assert_eq!((initial.base, initial.target), (0, 1));
        advance(INTERRUPT).await;
        session.tick().await.unwrap();
        assert!(*session.interrupted.borrow());
        server.recv_from(&mut bytes).await.unwrap();
        advance(REBIND - INTERRUPT).await;
        session.tick().await.unwrap();
        let (n, next_addr) = server.recv_from(&mut bytes).await.unwrap();
        let (next, retry) = outgoing(&bytes[..n]);
        assert_eq!(addr.ip(), ip);
        assert_eq!(next_addr.ip(), ip);
        assert_ne!(addr.port(), next_addr.port());
        assert!(next > sequence);
        assert_eq!(initial, retry);
        let ack = Update {
            version: VERSION,
            target: 1,
            ack: 1,
            ..Default::default()
        };
        let packet = incoming(1, 0x8000, &ack.compress().unwrap());
        let mut forged = packet.clone();
        forged[10] ^= 1;
        session.receive(&forged).unwrap();
        assert!(*session.interrupted.borrow());
        session.receive(&packet).unwrap();
        assert!(!*session.interrupted.borrow());
        assert!(!session.input.waiting_for_ack());
        assert_eq!(session.screen.current, 1);
    }

    #[tokio::test(start_paused = true)]
    async fn closing_an_offline_session_does_not_replay_queued_commands() {
        let (server, bootstrap) = fixture().await;
        let mut session = Session::bind(bootstrap, 80, 24).await.unwrap();
        advance(INTERRUPT).await;
        session.type_bytes(vec![b'a'; 65536]);
        assert!(!session.can_read_input());
        let start = Instant::now();
        session.shutdown().await;
        assert!(start.elapsed() <= Duration::from_millis(2010));
        let mut bytes = [0; MAX_PACKET];
        let mut previous = 0;
        for _ in 0..2 {
            let (n, _) = server.recv_from(&mut bytes).await.unwrap();
            let (seq, close) = outgoing(&bytes[..n]);
            assert!(seq > previous);
            assert_eq!(close.target, END);
            assert!(close.delta.is_empty());
            previous = seq;
        }
    }

    #[tokio::test]
    async fn malformed_state_and_unknown_version_do_not_advance_the_screen() {
        let (_server, bootstrap) = fixture().await;
        let mut session = Session::bind(bootstrap, 80, 24).await.unwrap();
        session.receive(&incoming(1, 0x8000, b"invalid")).unwrap();
        assert_eq!(session.screen.current, 0);
        let unsupported = Update {
            version: 3,
            target: 1,
            ..Default::default()
        };
        let error = session
            .receive(&incoming(2, 0x8000, &unsupported.compress().unwrap()))
            .unwrap_err();
        assert_eq!(error.to_string(), NEGOTIATION_FAILED);
        assert_eq!(session.screen.current, 0);
    }
}
