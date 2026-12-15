use std::{
    collections::{HashMap, VecDeque},
    net::{IpAddr, SocketAddr},
    pin::Pin,
    task::{Context, Poll},
    time::Duration,
};

use etherparse::{defrag::IpDefragBuf, IpFragOffset, IpNumber, PacketBuilder};
use futures::{ready, Sink, SinkExt, Stream};
use smoltcp::wire::{IpProtocol, Ipv4Packet, Ipv6FragmentHeader, Ipv6Packet, UdpPacket};
use tokio::sync::mpsc::{Receiver, Sender};
use tokio::time::Instant;
use tokio_util::sync::PollSender;
use tracing::{error, trace};

use crate::packet::{AnyIpPktFrame, IpPacket};

pub type UdpMsg = (
    Vec<u8>,    /* payload */
    SocketAddr, /* local */
    SocketAddr, /* remote */
);

pub struct UdpSocket {
    udp_rx: Receiver<AnyIpPktFrame>,
    stack_tx: PollSender<AnyIpPktFrame>,
    mtu: usize,
}

impl UdpSocket {
    pub(super) fn new(
        udp_rx: Receiver<AnyIpPktFrame>,
        stack_tx: Sender<AnyIpPktFrame>,
        mtu: usize,
    ) -> Self {
        Self {
            udp_rx,
            stack_tx: PollSender::new(stack_tx),
            mtu,
        }
    }

    pub fn split(self) -> (ReadHalf, WriteHalf) {
        (
            ReadHalf {
                udp_rx: self.udp_rx,
                fragments: HashMap::new(),
            },
            WriteHalf {
                stack_tx: self.stack_tx,
                mtu: self.mtu,
                identification: 0,
                pending: VecDeque::new(),
            },
        )
    }
}

pub struct ReadHalf {
    udp_rx: Receiver<AnyIpPktFrame>,
    fragments: HashMap<(IpAddr, IpAddr, u32), (Instant, IpDefragBuf)>,
}

pub struct WriteHalf {
    stack_tx: PollSender<AnyIpPktFrame>,
    mtu: usize,
    identification: u32,
    pending: VecDeque<AnyIpPktFrame>,
}

impl ReadHalf {
    // A fragment after the first contains arbitrary application data, not
    // another UDP header. Keep fragments separate until the datagram is whole.
    fn datagram(&mut self, packet: &IpPacket<&[u8]>) -> Option<UdpMsg> {
        let payload = packet.payload();
        let (id, offset, more, data) = match packet {
            IpPacket::Ipv4(ip) if ip.more_frags() || ip.frag_offset() != 0 => (
                u32::from(ip.ident()),
                ip.frag_offset() / 8,
                ip.more_frags(),
                payload,
            ),
            IpPacket::Ipv6(ip) if ip.next_header() == IpProtocol::Ipv6Frag => {
                let header = Ipv6FragmentHeader::new_checked(payload.get(2..8)?).ok()?;
                let data = &payload[8..];
                if header.frag_offset() == 0 && !header.more_frags() {
                    return Self::decode(packet, data, true);
                }
                (
                    header.ident(),
                    header.frag_offset(),
                    header.more_frags(),
                    data,
                )
            }
            _ => return Self::decode(packet, payload, false),
        };

        // Bound both parallel assemblies and disjoint ranges per datagram.
        // Expire by first arrival so an incomplete stream cannot live forever.
        let now = Instant::now();
        self.fragments
            .retain(|_, (start, _)| now.duration_since(*start) < Duration::from_secs(15));
        let key = (packet.src_addr(), packet.dst_addr(), id);
        if self.fragments.len() >= 64 && !self.fragments.contains_key(&key) {
            return None;
        }
        let offset = IpFragOffset::try_new(offset).ok()?;
        let start = offset.byte_offset();
        let end = start.checked_add(u16::try_from(data.len()).ok()?)?;
        let (_, buf) = self
            .fragments
            .entry(key)
            .or_insert_with(|| (now, IpDefragBuf::new(IpNumber::UDP, Vec::new(), Vec::new())));
        // Reject overlaps and contradictory lengths instead of merging
        // ambiguous UDP headers or truncating previously accepted data.
        if data.is_empty()
            || buf.sections().len() >= 128
            || buf
                .sections()
                .iter()
                .any(|part| (!more && part.end > end) || (part.start < end && start < part.end))
            || buf.add(offset, more, data).is_err()
        {
            self.fragments.remove(&key);
            return None;
        }
        if !buf.is_complete() {
            return None;
        }
        let (data, _) = self.fragments.remove(&key)?.1.take_bufs();
        Self::decode(packet, &data, true)
    }

    fn decode(ip: &IpPacket<&[u8]>, data: &[u8], fragmented: bool) -> Option<UdpMsg> {
        let udp = UdpPacket::new_checked(data).ok()?;
        let src = ip.src_addr();
        let dst = ip.dst_addr();
        // Validate the entire reassembled datagram. smoltcp accepts a zero
        // checksum for both families, but only IPv4 permits omitting it here.
        if fragmented
            && ((src.is_ipv4() && data.len() > 65535 - 20)
                || usize::from(udp.len()) != data.len()
                || (src.is_ipv6() && udp.checksum() == 0)
                || !udp.verify_checksum(&src.into(), &dst.into()))
        {
            return None;
        }
        let src_addr = SocketAddr::new(src, udp.src_port());
        let dst_addr = SocketAddr::new(dst, udp.dst_port());
        trace!("created UDP socket for {} <-> {}", src_addr, dst_addr);
        Some((udp.payload().to_vec(), src_addr, dst_addr))
    }
}

impl Stream for ReadHalf {
    type Item = UdpMsg;

    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context) -> Poll<Option<Self::Item>> {
        loop {
            let frame = match ready!(self.udp_rx.poll_recv(cx)) {
                Some(frame) => frame,
                None => return Poll::Ready(None),
            };
            let packet = match IpPacket::new_checked(frame.as_slice()) {
                Ok(p) => p,
                Err(err) => {
                    error!("invalid IP packet: {}", err);
                    continue;
                }
            };

            if let Some(datagram) = self.datagram(&packet) {
                return Poll::Ready(Some(datagram));
            }
        }
    }
}

impl WriteHalf {
    // Preserve the checksum of the complete datagram. Only the IP layer is
    // fragmented, and all non-final offsets are multiples of eight bytes.
    fn fragment(&mut self, packet: &[u8], ipv6: bool) -> std::io::Result<()> {
        let header = if ipv6 { 48 } else { 20 };
        let payload = &packet[if ipv6 { 40 } else { 20 }..];
        let size = self.mtu.saturating_sub(header) & !7;
        if size < 8 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "invalid UDP MTU",
            ));
        }
        self.identification = self.identification.wrapping_add(1);
        for (i, data) in payload.chunks(size).enumerate() {
            let offset = i * size;
            let more = offset + data.len() < payload.len();
            let mut frame = vec![0; header + data.len()];
            frame[header..].copy_from_slice(data);
            if ipv6 {
                frame[..40].copy_from_slice(&packet[..40]);
                let mut ip = Ipv6Packet::new_unchecked(&mut frame[..]);
                ip.set_payload_len((8 + data.len()) as u16);
                ip.set_next_header(IpProtocol::Ipv6Frag);
                let frag = ip.payload_mut();
                frag[0] = u8::from(IpProtocol::Udp);
                frag[2..4].copy_from_slice(&((offset as u16) | u16::from(more)).to_be_bytes());
                frag[4..8].copy_from_slice(&self.identification.to_be_bytes());
            } else {
                frame[..20].copy_from_slice(&packet[..20]);
                let mut ip = Ipv4Packet::new_unchecked(&mut frame[..]);
                ip.set_total_len((header + data.len()) as u16);
                ip.set_ident(self.identification as u16);
                ip.set_dont_frag(false);
                ip.set_more_frags(more);
                ip.set_frag_offset(offset as u16);
                ip.fill_checksum();
            }
            self.pending.push_back(frame);
        }
        Ok(())
    }

    fn drain_fragments(&mut self, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        while !self.pending.is_empty() {
            ready!(self.stack_tx.poll_ready_unpin(cx)).map_err(std::io::Error::other)?;
            let packet = self.pending.pop_front().expect("pending fragment");
            self.stack_tx
                .start_send_unpin(packet)
                .map_err(std::io::Error::other)?;
        }
        Poll::Ready(Ok(()))
    }
}

impl Sink<UdpMsg> for WriteHalf {
    type Error = std::io::Error;

    fn poll_ready(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Result<(), Self::Error>> {
        ready!(self.drain_fragments(cx))?;
        match ready!(self.stack_tx.poll_ready_unpin(cx)) {
            Ok(()) => Poll::Ready(Ok(())),
            Err(err) => Poll::Ready(Err(std::io::Error::other(err))),
        }
    }

    fn start_send(mut self: Pin<&mut Self>, item: UdpMsg) -> Result<(), Self::Error> {
        use std::io::{Error, ErrorKind::InvalidData};
        let (data, src_addr, dst_addr) = item;

        let builder = match (src_addr, dst_addr) {
            (SocketAddr::V4(src), SocketAddr::V4(dst)) => {
                PacketBuilder::ipv4(src.ip().octets(), dst.ip().octets(), 20)
                    .udp(src_addr.port(), dst_addr.port())
            }
            (SocketAddr::V6(src), SocketAddr::V6(dst)) => {
                PacketBuilder::ipv6(src.ip().octets(), dst.ip().octets(), 20)
                    .udp(src_addr.port(), dst_addr.port())
            }
            _ => {
                return Err(Error::new(InvalidData, "src or destination type unmatch"));
            }
        };

        let mut ip_packet_writer = Vec::with_capacity(builder.size(data.len()));
        builder
            .write(&mut ip_packet_writer, &data)
            .map_err(|err| Error::new(InvalidData, format!("PacketBuilder::write: {err}")))?;

        if ip_packet_writer.len() > self.mtu {
            self.fragment(&ip_packet_writer, src_addr.is_ipv6())?;
            ip_packet_writer = self.pending.pop_front().expect("first fragment");
        }

        match self.stack_tx.start_send_unpin(ip_packet_writer) {
            Ok(()) => Ok(()),
            Err(err) => Err(Error::other(format!("send error: {err}"))),
        }
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Result<(), Self::Error>> {
        use std::io::Error;
        ready!(self.drain_fragments(cx))?;
        match ready!(self.stack_tx.poll_flush_unpin(cx)) {
            Ok(()) => Poll::Ready(Ok(())),
            Err(err) => Poll::Ready(Err(Error::other(format!("flush error: {err}")))),
        }
    }

    fn poll_close(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Result<(), Self::Error>> {
        use std::io::Error;
        ready!(self.drain_fragments(cx))?;
        match ready!(self.stack_tx.poll_close_unpin(cx)) {
            Ok(()) => Poll::Ready(Ok(())),
            Err(err) => Poll::Ready(Err(Error::other(format!("close error: {err}")))),
        }
    }
}
