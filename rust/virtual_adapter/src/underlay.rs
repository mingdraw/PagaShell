use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::str::FromStr;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{bail, Result};
use futures_util::future::BoxFuture;
use ipnet::IpNet;
use socket2::{Domain, Protocol, SockAddr, Socket, Type};
use tokio::net::{TcpSocket, UdpSocket};
use tokio::time::timeout;

use crate::config::{prefixes_overlap, reserved_prefixes, split_prefix, HostRoute};
use crate::packet::{BoxStream, DatagramConn, DirectTransport};
use crate::platform::{self, NetInterface};

// The addresses are only used for kernel route lookups. No packets are sent.
pub const SAMPLE4: &str = "192.0.2.19";
pub const SAMPLE6: &str = "2001:db8:dead::19";

pub struct OriginalDirectDialer {
    v4: Option<NetInterface>,
    v6: Option<NetInterface>,
}

impl OriginalDirectDialer {
    pub async fn discover(routes: &[HostRoute], lookup_timeout: Duration) -> Result<Arc<Self>> {
        let v4 = find_default_interface(
            SAMPLE4,
            IpNet::from_str("0.0.0.0/0").expect("v4 root"),
            routes,
            lookup_timeout,
        )
        .await;
        let v6 = find_default_interface(
            SAMPLE6,
            IpNet::from_str("2000::/3").expect("v6 root"),
            routes,
            lookup_timeout,
        )
        .await;
        if v4.is_none() && v6.is_none() {
            bail!("no original route");
        }
        Ok(Arc::new(Self { v4, v6 }))
    }

    fn validated_interface(&self, ipv6: bool) -> Result<NetInterface> {
        let Some(link) = (if ipv6 { &self.v6 } else { &self.v4 }) else {
            bail!("no original route for this address family");
        };
        // An interface that went away or was replaced cannot be a safe bypass.
        let current = platform::interface_by_index(link.index)?;
        if current.name != link.name || !current.up {
            bail!("the original route interface changed");
        }
        Ok(current)
    }
}

async fn find_default_interface(
    sample: &str,
    family: IpNet,
    routes: &[HostRoute],
    lookup_timeout: Duration,
) -> Option<NetInterface> {
    let probe = default_route_probe(IpAddr::from_str(sample).ok()?, family, routes)?;
    let name = platform::route_interface(&probe.to_string(), lookup_timeout)
        .await
        .ok()?;
    let link = platform::interface_by_name(&name).ok()?;
    if !link.up || link.loopback {
        return None;
    }
    Some(link)
}

impl DirectTransport for OriginalDirectDialer {
    fn dial_tcp(&self, target: SocketAddr) -> BoxFuture<'static, Result<BoxStream>> {
        let validated = self.validated_interface(target.is_ipv6());
        Box::pin(async move {
            let link = validated?;
            let domain = if target.is_ipv6() {
                Domain::IPV6
            } else {
                Domain::IPV4
            };
            let socket = Socket::new(domain, Type::STREAM, Some(Protocol::TCP))?;
            socket.set_nonblocking(true)?;
            platform::bind_original_socket(&socket, &link, target.is_ipv6())?;
            let std_stream: std::net::TcpStream = socket.into();
            let tcp_socket = TcpSocket::from_std_stream(std_stream);
            let stream = timeout(Duration::from_secs(8), tcp_socket.connect(target))
                .await
                .map_err(|_| anyhow::anyhow!("direct TCP dial timed out"))??;
            let _ = stream.set_nodelay(true);
            Ok(Box::new(stream) as BoxStream)
        })
    }

    fn dial_udp(&self, target: SocketAddr) -> BoxFuture<'static, Result<Arc<dyn DatagramConn>>> {
        let validated = self.validated_interface(target.is_ipv6());
        Box::pin(async move {
            let link = validated?;
            let (domain, bind_addr) = if target.is_ipv6() {
                (
                    Domain::IPV6,
                    SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), 0),
                )
            } else {
                (
                    Domain::IPV4,
                    SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), 0),
                )
            };
            let socket = Socket::new(domain, Type::DGRAM, Some(Protocol::UDP))?;
            socket.set_nonblocking(true)?;
            platform::bind_original_socket(&socket, &link, target.is_ipv6())?;
            socket.bind(&SockAddr::from(bind_addr))?;
            let std_udp: std::net::UdpSocket = socket.into();
            let udp = UdpSocket::from_std(std_udp)?;
            udp.connect(target).await?;
            Ok(Arc::new(TokioUdpConn(udp)) as Arc<dyn DatagramConn>)
        })
    }
}

struct TokioUdpConn(UdpSocket);

impl DatagramConn for TokioUdpConn {
    fn send<'a>(&'a self, data: &'a [u8]) -> BoxFuture<'a, Result<usize>> {
        Box::pin(async move { Ok(self.0.send(data).await?) })
    }

    fn recv<'a>(&'a self, buf: &'a mut [u8]) -> BoxFuture<'a, Result<usize>> {
        Box::pin(async move { Ok(self.0.recv(buf).await?) })
    }
}

pub fn default_route_probe(sample: IpAddr, family: IpNet, routes: &[HostRoute]) -> Option<IpAddr> {
    // A VPN can own a route to the usual probe address. Choose an address
    // outside all more-specific routes so we measure the default interface.
    let mut excluded = reserved_prefixes();
    for route in routes {
        if route.block.prefix_len() > 0 {
            excluded.push(route.block.trunc());
        }
    }
    if excluded.iter().all(|block| !block.contains(&sample)) {
        return Some(sample);
    }
    fn find(block: IpNet, excluded: &[IpNet]) -> Option<IpAddr> {
        for excluded_block in excluded {
            if !prefixes_overlap(block, *excluded_block) {
                continue;
            }
            if excluded_block.prefix_len() <= block.prefix_len() {
                return None;
            }
            let (left, right) = split_prefix(block);
            if let Some(ip) = find(left, excluded) {
                return Some(ip);
            }
            return find(right, excluded);
        }
        Some(block.network())
    }
    find(family.trunc(), &excluded)
}

pub async fn original_control_routes(
    controls: &[String],
    lookup_timeout: Duration,
) -> Result<HashMap<String, String>> {
    let mut routed = Vec::new();
    for addr in controls {
        if !IpAddr::from_str(addr)?.is_loopback() {
            routed.push(addr.clone());
        }
    }
    platform::route_interfaces(&routed, lookup_timeout).await
}

pub async fn verify_route_selection(
    iface: &str,
    routes: &[String],
    controls: &[String],
    original: &HashMap<String, String>,
    lookup_timeout: Duration,
) -> Result<()> {
    let mut addresses = Vec::with_capacity(routes.len() + controls.len());
    addresses.extend(routes.iter().cloned());
    addresses.extend(controls.iter().cloned());
    let found = platform::route_interfaces(&addresses, lookup_timeout).await?;
    for addr in routes {
        let Some(selected) = found.get(addr) else {
            bail!("capture route not selected");
        };
        if !selected.eq_ignore_ascii_case(iface) {
            bail!("capture route not selected");
        }
    }
    for addr in controls {
        if IpAddr::from_str(addr)?.is_loopback() {
            continue;
        }
        let selected = found.get(addr).map(String::as_str).unwrap_or("");
        if selected.is_empty() || selected.eq_ignore_ascii_case(iface) {
            bail!("the original control route changed");
        }
        if let Some(prev) = original.get(addr) {
            if !prev.is_empty() && !prev.eq_ignore_ascii_case(selected) {
                bail!("the original control route changed");
            }
        }
    }
    Ok(())
}
