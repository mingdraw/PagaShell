use std::collections::VecDeque;
use std::io;

use anyhow::{anyhow, bail, Result};
use bytes::BytesMut;
use ironrdp::connector::{MonotonicInstant, Sequence, Written};
use ironrdp::core::{encode_vec, WriteBuf};
use ironrdp::pdu::mcs::{decode_send_data_indication, SendDataIndication};
use ironrdp::pdu::rdp::client_info::CompressionType;
use ironrdp::pdu::rdp::headers::{
    decode_share_control, CompressionFlags, ShareControlHeader, ShareControlPdu, ShareDataHeader,
    ShareDataPdu, ShareDataPduType, StreamPriority,
};
use ironrdp::pdu::rdp::server_error_info::{
    ErrorInfo, ProtocolIndependentCode, ServerSetErrorInfoPdu,
};
use ironrdp::pdu::x224::X224;
use ironrdp::pdu::Action;
use ironrdp::session::ActiveStage;
use ironrdp_tokio::TokioFramed;
use tokio::io::AsyncRead;
use tokio::sync::mpsc;

use crate::rdp::ServerDisconnect;

const MAX_DEFERRED_REACTIVATION_PACKETS: usize = 4096;
const MAX_DEFERRED_REACTIVATION_BYTES: usize = 32 * 1024 * 1024;

enum ReactivationAction {
    Process(BytesMut, Option<MonotonicInstant>),
    Discard,
    Defer(Packet),
}

fn is_visual_share_data(pdu_type: ShareDataPduType) -> bool {
    matches!(
        pdu_type,
        ShareDataPduType::Update | ShareDataPduType::Pointer
    )
}

fn should_always_discard_share_data(pdu_type: ShareDataPduType) -> bool {
    matches!(
        pdu_type,
        ShareDataPduType::PlaySound
            | ShareDataPduType::SetKeyboardIndicators
            | ShareDataPduType::SetKeyboardImeStatus
            | ShareDataPduType::StatusInfoPdu
    )
}

fn should_defer_share_data(pdu_type: ShareDataPduType) -> bool {
    matches!(
        pdu_type,
        ShareDataPduType::SaveSessionInfo | ShareDataPduType::ShutdownDenied
    )
}

fn check_reactivation_disconnect(pdu: &ShareDataPdu) -> Result<bool> {
    match pdu {
        ShareDataPdu::ServerSetErrorInfo(ServerSetErrorInfoPdu(
            ErrorInfo::ProtocolIndependentCode(ProtocolIndependentCode::None),
        )) => Ok(false),
        ShareDataPdu::ServerSetErrorInfo(ServerSetErrorInfoPdu(info)) => {
            Err(ServerDisconnect(*info).into())
        }
        _ => Ok(true),
    }
}

fn encode_uncompressed_share_data(
    initiator_id: u16,
    channel_id: u16,
    pdu_source: u16,
    share_id: u32,
    stream_priority: StreamPriority,
    share_data_pdu: ShareDataPdu,
) -> Result<BytesMut> {
    let header = ShareControlHeader {
        share_control_pdu: ShareControlPdu::Data(ShareDataHeader {
            share_data_pdu,
            stream_priority,
            compression_flags: CompressionFlags::empty(),
            compression_type: CompressionType::K8,
        }),
        pdu_source,
        share_id,
    };
    let sdi = SendDataIndication {
        initiator_id,
        channel_id,
        user_data: encode_vec(&header)?.into(),
    };
    Ok(BytesMut::from(encode_vec(&X224(sdi))?.as_slice()))
}

fn encode_raw_uncompressed_share_data(
    initiator_id: u16,
    channel_id: u16,
    pdu_source: u16,
    share_id: u32,
    stream_priority: StreamPriority,
    pdu_type: ShareDataPduType,
    body: &[u8],
) -> Result<Option<BytesMut>> {
    let pdu_type2: u8 = match pdu_type {
        ShareDataPduType::Update => 0x02,
        ShareDataPduType::Pointer => 0x1b,
        _ => return Ok(None),
    };
    let Ok(total_len) = u16::try_from(18usize.saturating_add(body.len())) else {
        return Ok(None);
    };
    let Ok(uncompressed_len) = u16::try_from(body.len()) else {
        return Ok(None);
    };
    let mut pdu = Vec::with_capacity(usize::from(total_len));
    // TS_SHARECONTROLHEADER (pduType = PDUTYPE_DATAPDU (0x7) | version 1 (0x10))
    pdu.extend_from_slice(&total_len.to_le_bytes());
    pdu.extend_from_slice(&0x0017u16.to_le_bytes());
    pdu.extend_from_slice(&pdu_source.to_le_bytes());
    // TS_SHAREDATAHEADER (uncompressed)
    pdu.extend_from_slice(&share_id.to_le_bytes());
    pdu.push(0); // pad1
    pdu.push(match stream_priority {
        StreamPriority::Undefined => 0,
        StreamPriority::Low => 1,
        StreamPriority::Medium => 2,
        StreamPriority::High => 4,
    });
    pdu.extend_from_slice(&uncompressed_len.to_le_bytes());
    pdu.push(pdu_type2);
    pdu.push(0); // compressedType
    pdu.extend_from_slice(&0u16.to_le_bytes()); // compressedLength
    pdu.extend_from_slice(body);
    let sdi = SendDataIndication {
        initiator_id,
        channel_id,
        user_data: pdu.into(),
    };
    Ok(Some(BytesMut::from(encode_vec(&X224(sdi))?.as_slice())))
}

fn prepare_reactivation_x224(
    packet: Packet,
    io_channel_id: u16,
    stage: &mut ActiveStage,
    after_demand_active: bool,
) -> Result<ReactivationAction> {
    let Ok(mcs_ctx) = decode_send_data_indication(&packet.bytes) else {
        return Ok(ReactivationAction::Process(
            packet.bytes,
            packet.received_at,
        ));
    };
    let initiator_id = mcs_ctx.initiator_id;
    let channel_id = mcs_ctx.channel_id;
    if channel_id != io_channel_id {
        // Static virtual channels (e.g. drdynvc, cliprdr) or message channel
        // traffic may still be in flight during Deactivation-Reactivation;
        // replay them after reactivation completes instead of aborting.
        return Ok(ReactivationAction::Defer(packet));
    }
    let Ok(share_ctx) = decode_share_control(mcs_ctx) else {
        return Ok(ReactivationAction::Process(
            packet.bytes,
            packet.received_at,
        ));
    };
    let pdu_source = share_ctx.pdu_source;
    let share_id = share_ctx.share_id;
    match share_ctx.pdu {
        ShareControlPdu::Data(ShareDataHeader {
            share_data_pdu,
            stream_priority,
            compression_flags,
            compression_type,
        }) => match share_data_pdu {
            // Servers such as xrdp v0.9 keep MPPC bulk compression active during
            // reactivation (session->up_and_running remains 1), compressing both
            // in-flight slow-path Updates and finalization PDUs (Synchronize,
            // Control, FontMap). Always advance the shared decompressor in wire
            // order so compression history never desynchronizes.
            ShareDataPdu::Compressed { pdu_type, data } => {
                let decompressed =
                    stage.decompress_share_data(data, compression_flags, compression_type)?;
                if should_always_discard_share_data(pdu_type) {
                    return Ok(ReactivationAction::Discard);
                }
                if is_visual_share_data(pdu_type) {
                    if !after_demand_active {
                        return Ok(ReactivationAction::Discard);
                    }
                    let Some(rebuilt) = encode_raw_uncompressed_share_data(
                        initiator_id,
                        channel_id,
                        pdu_source,
                        share_id,
                        stream_priority,
                        pdu_type,
                        &decompressed,
                    )?
                    else {
                        return Ok(ReactivationAction::Discard);
                    };
                    return Ok(ReactivationAction::Defer(Packet {
                        action: Action::X224,
                        bytes: rebuilt,
                        received_at: packet.received_at,
                    }));
                }
                let decoded = ShareDataPdu::decode_with_type(&decompressed, pdu_type)?;
                if !check_reactivation_disconnect(&decoded)? {
                    return Ok(ReactivationAction::Discard);
                }
                let rebuilt = encode_uncompressed_share_data(
                    initiator_id,
                    channel_id,
                    pdu_source,
                    share_id,
                    stream_priority,
                    decoded,
                )?;
                if should_defer_share_data(pdu_type) {
                    Ok(ReactivationAction::Defer(Packet {
                        action: Action::X224,
                        bytes: rebuilt,
                        received_at: packet.received_at,
                    }))
                } else {
                    Ok(ReactivationAction::Process(rebuilt, packet.received_at))
                }
            }
            pdu => {
                if !check_reactivation_disconnect(&pdu)? {
                    return Ok(ReactivationAction::Discard);
                }
                let pdu_type = pdu.share_header_type();
                if should_always_discard_share_data(pdu_type) {
                    Ok(ReactivationAction::Discard)
                } else if is_visual_share_data(pdu_type) {
                    if after_demand_active {
                        Ok(ReactivationAction::Defer(packet))
                    } else {
                        Ok(ReactivationAction::Discard)
                    }
                } else if should_defer_share_data(pdu_type) {
                    Ok(ReactivationAction::Defer(packet))
                } else {
                    Ok(ReactivationAction::Process(
                        packet.bytes,
                        packet.received_at,
                    ))
                }
            }
        },
        _ => Ok(ReactivationAction::Process(
            packet.bytes,
            packet.received_at,
        )),
    }
}

pub(crate) struct Packet {
    pub action: Action,
    pub bytes: bytes::BytesMut,
    pub received_at: Option<MonotonicInstant>,
}

pub(crate) struct PacketReader {
    rx: mpsc::Receiver<io::Result<Packet>>,
    deferred: VecDeque<Packet>,
    deferred_bytes: usize,
}

impl PacketReader {
    /// TLS reads and input writes can progress while a graphics packet
    /// decodes. The small queue bounds read-ahead and hands off the original
    /// bytes without copying them.
    pub fn spawn<S>(mut reader: TokioFramed<S>) -> Self
    where
        S: Send + Sync + Unpin + AsyncRead + 'static,
    {
        let (send, receive) = mpsc::channel(8);
        tokio::spawn(async move {
            while let Ok(slot) = send.reserve().await {
                let read = tokio::select! {
                    _ = send.closed() => break,
                    packet = reader.read_pdu() => packet,
                };
                let failed = read.is_err();
                slot.send(read.map(|(action, bytes)| Packet {
                    action,
                    bytes,
                    received_at: reader.last_read_at(),
                }));
                if failed {
                    break;
                }
            }
        });
        Self {
            rx: receive,
            deferred: VecDeque::new(),
            deferred_bytes: 0,
        }
    }

    fn push_deferred(&mut self, packet: Packet) -> Result<()> {
        let next_bytes = self.deferred_bytes.saturating_add(packet.bytes.len());
        if self.deferred.len() >= MAX_DEFERRED_REACTIVATION_PACKETS
            || next_bytes > MAX_DEFERRED_REACTIVATION_BYTES
        {
            bail!("RDP 重新激活期间积压的会话消息过多");
        }
        self.deferred_bytes = next_bytes;
        self.deferred.push_back(packet);
        Ok(())
    }

    async fn recv(&mut self) -> io::Result<Packet> {
        self.rx
            .recv()
            .await
            .unwrap_or_else(|| Err(io::ErrorKind::UnexpectedEof.into()))
    }

    pub async fn read(&mut self) -> io::Result<Packet> {
        if let Some(packet) = self.deferred.pop_front() {
            self.deferred_bytes = self.deferred_bytes.saturating_sub(packet.bytes.len());
            return Ok(packet);
        }
        self.recv().await
    }

    /// The reactivation sequence expects X.224 frames (or no input).
    /// Before `ServerDemandActive`, discard stale Fast-Path and slow-path
    /// graphics/pointer PDUs while keeping bulk decompression history in sync.
    /// After `ServerDemandActive`, decompress and defer post-resize graphics
    /// and cache-population updates (e.g. xrdp v0.9 `CacheGlyph` / `CacheBitmap`)
    /// so they replay once `ActiveStage::reactivate` resets the session caches.
    pub async fn activation_step(
        &mut self,
        activation: &mut impl Sequence,
        stage: &mut ActiveStage,
        io_channel_id: u16,
        after_demand_active: bool,
        output: &mut WriteBuf,
    ) -> Result<Written> {
        output.clear();
        if activation.next_pdu_hint().is_none() {
            return Ok(activation.step_no_input(output)?);
        }
        loop {
            let packet = self.recv().await?;
            if packet.action != Action::X224 {
                if packet.action == Action::FastPath {
                    let replayed = stage.prepare_fast_path_during_reactivation(
                        &packet.bytes,
                        after_demand_active,
                    )?;
                    for bytes in replayed {
                        self.push_deferred(Packet {
                            action: Action::FastPath,
                            bytes: BytesMut::from(bytes.as_slice()),
                            received_at: packet.received_at,
                        })?;
                    }
                }
                continue;
            }
            let hint = activation
                .next_pdu_hint()
                .ok_or_else(|| anyhow!("RDP reactivation lost its input state"))?;
            if hint
                .find_size(&packet.bytes)?
                .is_some_and(|(matches, len)| matches && len == packet.bytes.len())
            {
                match prepare_reactivation_x224(packet, io_channel_id, stage, after_demand_active)?
                {
                    ReactivationAction::Process(bytes, received_at) => {
                        return Ok(activation.step(&bytes, received_at, output)?);
                    }
                    ReactivationAction::Discard => continue,
                    ReactivationAction::Defer(packet) => {
                        self.push_deferred(packet)?;
                        continue;
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use bytes::BytesMut;
    use ironrdp::connector::connection_activation::{
        ConnectionActivationSequence, ConnectionActivationState,
    };
    use ironrdp::core::encode_vec;
    use ironrdp::pdu::mcs::SendDataIndication;
    use ironrdp::pdu::rdp::capability_sets::{
        Bitmap, CapabilitySet, DemandActive, General, GeneralExtraFlags, MajorPlatformType,
        MinorPlatformType, ServerDemandActive,
    };
    use ironrdp::pdu::rdp::client_info::CompressionType;
    use ironrdp::pdu::rdp::finalization_messages::{
        ControlAction, ControlPdu, FontPdu, SynchronizePdu,
    };
    use ironrdp::pdu::rdp::headers::{CompressionFlags, ShareControlHeader, StreamPriority};
    use ironrdp::pdu::x224::X224;
    use ironrdp::session::ActiveStageBuilder;
    use ironrdp::svc::StaticChannelSet;

    fn test_stage() -> ActiveStage {
        ActiveStageBuilder {
            static_channels: StaticChannelSet::new(),
            user_channel_id: 1005,
            io_channel_id: 1003,
            message_channel_id: None,
            share_id: 0x10001,
            compression_type: Some(CompressionType::K64),
            enable_server_pointer: false,
            pointer_software_rendering: false,
        }
        .build()
    }

    fn encode_sdi(channel_id: u16, payload: Vec<u8>) -> Vec<u8> {
        let sdi = SendDataIndication {
            initiator_id: 1001,
            channel_id,
            user_data: payload.into(),
        };
        encode_vec(&X224(sdi)).unwrap()
    }

    fn encode_raw_share_data_pdu(
        channel_id: u16,
        share_id: u32,
        pdu_type2: u8,
        compressed_type: u8,
        body: &[u8],
    ) -> Vec<u8> {
        let total_len = u16::try_from(6 + 4 + 8 + body.len()).unwrap();
        let mut pdu = Vec::with_capacity(usize::from(total_len));
        // TS_SHARECONTROLHEADER (pduType = PDUTYPE_DATAPDU (0x7) | version 1 (0x10))
        pdu.extend_from_slice(&total_len.to_le_bytes());
        pdu.extend_from_slice(&0x0017u16.to_le_bytes());
        pdu.extend_from_slice(&1001u16.to_le_bytes()); // pduSource
                                                       // TS_SHAREDATAHEADER
        pdu.extend_from_slice(&share_id.to_le_bytes());
        pdu.push(0); // pad1
        pdu.push(1); // streamId = STREAM_LOW
        pdu.extend_from_slice(&u16::try_from(body.len()).unwrap().to_le_bytes());
        pdu.push(pdu_type2);
        pdu.push(compressed_type);
        pdu.extend_from_slice(&0u16.to_le_bytes()); // compressedLength
        pdu.extend_from_slice(body);
        encode_sdi(channel_id, pdu)
    }

    fn encode_share_data_pdu(channel_id: u16, share_id: u32, pdu: ShareDataPdu) -> Vec<u8> {
        let header = ShareControlHeader {
            share_control_pdu: ShareControlPdu::Data(ShareDataHeader {
                share_data_pdu: pdu,
                stream_priority: StreamPriority::Medium,
                compression_flags: CompressionFlags::empty(),
                compression_type: CompressionType::K8,
            }),
            pdu_source: 1001,
            share_id,
        };
        encode_sdi(channel_id, encode_vec(&header).unwrap())
    }

    fn encode_demand_active(channel_id: u16, share_id: u32, width: u16, height: u16) -> Vec<u8> {
        let general = General {
            major_platform_type: MajorPlatformType::WINDOWS,
            minor_platform_type: MinorPlatformType::WINDOWS_NT,
            extra_flags: GeneralExtraFlags::FASTPATH_OUTPUT_SUPPORTED,
            refresh_rect_support: true,
            suppress_output_support: true,
            ..Default::default()
        };
        let bitmap = Bitmap {
            pref_bits_per_pix: 32,
            desktop_width: width,
            desktop_height: height,
            desktop_resize_flag: true,
            drawing_flags: ironrdp::pdu::rdp::capability_sets::BitmapDrawingFlags::empty(),
        };
        let header = ShareControlHeader {
            share_control_pdu: ShareControlPdu::ServerDemandActive(ServerDemandActive {
                pdu: DemandActive {
                    source_descriptor: "RDP".into(),
                    capability_sets: vec![
                        CapabilitySet::General(general),
                        CapabilitySet::Bitmap(bitmap),
                    ],
                },
            }),
            pdu_source: 1001,
            share_id,
        };
        encode_sdi(channel_id, encode_vec(&header).unwrap())
    }

    fn x224_packet(bytes: Vec<u8>) -> Packet {
        Packet {
            action: Action::X224,
            bytes: BytesMut::from(bytes.as_slice()),
            received_at: None,
        }
    }

    #[test]
    fn reactivation_prepares_compressed_and_interleaved_x224_packets() {
        let io_channel = 1003;
        let mut stage = test_stage();

        let demand = encode_demand_active(io_channel, 0x10001, 1600, 900);
        assert!(matches!(
            prepare_reactivation_x224(x224_packet(demand), io_channel, &mut stage, false).unwrap(),
            ReactivationAction::Process(_, _)
        ));

        // Before DemandActive, slow-path bitmap/pointer updates belong to the old
        // session and must be discarded (after advancing bulk decompression).
        let slow_update =
            encode_raw_share_data_pdu(io_channel, 0x10001, 0x02, 0x00, &[0x01, 0x00, 0x01, 0x00]);
        assert!(matches!(
            prepare_reactivation_x224(
                x224_packet(slow_update.clone()),
                io_channel,
                &mut stage,
                false,
            )
            .unwrap(),
            ReactivationAction::Discard
        ));
        let slow_pointer =
            encode_raw_share_data_pdu(io_channel, 0x10001, 0x1b, 0x81, &[0x00, 0x00]);
        assert!(matches!(
            prepare_reactivation_x224(
                x224_packet(slow_pointer.clone()),
                io_channel,
                &mut stage,
                false,
            )
            .unwrap(),
            ReactivationAction::Discard
        ));

        // After DemandActive, slow-path updates belong to the newly resized session
        // and must be decompressed and deferred for replay after reactivate().
        assert!(matches!(
            prepare_reactivation_x224(x224_packet(slow_update), io_channel, &mut stage, true)
                .unwrap(),
            ReactivationAction::Defer(_)
        ));
        assert!(matches!(
            prepare_reactivation_x224(x224_packet(slow_pointer), io_channel, &mut stage, true)
                .unwrap(),
            ReactivationAction::Defer(_)
        ));

        // Static virtual channel traffic (drdynvc/cliprdr) must always be deferred.
        let svc_packet = encode_sdi(1004, vec![0x08, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00]);
        assert!(matches!(
            prepare_reactivation_x224(x224_packet(svc_packet), io_channel, &mut stage, false)
                .unwrap(),
            ReactivationAction::Defer(_)
        ));
    }

    #[tokio::test]
    async fn graphics_disconnect_code_is_preserved_before_and_during_reactivation() {
        use ironrdp::pdu::rdp::server_error_info::RdpSpecificCode;
        use ironrdp::session::ActiveStageOutput;

        let io_channel = 1003;
        let user_channel = 1005;
        let share_id = 0x10001;
        let failure = ErrorInfo::RdpSpecificCode(RdpSpecificCode::GraphicsSubsystemFailed);
        let error_packet = |info| {
            encode_share_data_pdu(
                io_channel,
                share_id,
                ShareDataPdu::ServerSetErrorInfo(ServerSetErrorInfoPdu(info)),
            )
        };
        let graphics_error = error_packet(failure);
        let mut stage = test_stage();
        let mut image = crate::rdp::new_image(ironrdp::connector::DesktopSize {
            width: 200,
            height: 200,
        })
        .unwrap();
        let outputs = stage
            .process(&mut image, Action::X224, &graphics_error, None)
            .unwrap();
        assert!(matches!(
            outputs.as_slice(),
            [ActiveStageOutput::Terminate(_)]
        ));
        assert_eq!(stage.take_server_error_info(), Some(failure));
        assert_eq!(stage.take_server_error_info(), None);

        let (tx, rx) = mpsc::channel(2);
        for bytes in [
            error_packet(ErrorInfo::ProtocolIndependentCode(
                ProtocolIndependentCode::None,
            )),
            graphics_error,
        ] {
            tx.send(Ok(x224_packet(bytes))).await.unwrap();
        }
        drop(tx);
        let mut reader = PacketReader {
            rx,
            deferred: VecDeque::new(),
            deferred_bytes: 0,
        };
        let mut activation =
            ConnectionActivationSequence::new(crate::rdp::config(), io_channel, user_channel);
        let error = reader
            .activation_step(
                &mut activation,
                &mut test_stage(),
                io_channel,
                false,
                &mut WriteBuf::new(),
            )
            .await
            .unwrap_err();
        assert_eq!(error.downcast_ref::<ServerDisconnect>().unwrap().0, failure);
        assert!(error.to_string().ends_with("(0x0000112F)"));
    }

    fn bitmap_payload(points: impl IntoIterator<Item = (u16, u16)>) -> Vec<u8> {
        use ironrdp::pdu::bitmap::{BitmapData, BitmapUpdateData, Compression};
        use ironrdp::pdu::geometry::InclusiveRectangle;

        encode_vec(&BitmapUpdateData {
            rectangles: points
                .into_iter()
                .map(|(left, top)| BitmapData {
                    rectangle: InclusiveRectangle {
                        left,
                        top,
                        right: left + 3,
                        bottom: top,
                    },
                    width: 4,
                    height: 1,
                    bits_per_pixel: 24,
                    compression_flags: Compression::empty(),
                    compressed_data_header: None,
                    bitmap_data: &[3, 2, 1, 3, 2, 1, 3, 2, 1, 3, 2, 1],
                })
                .collect(),
        })
        .unwrap()
    }

    #[test]
    fn fast_path_bitmap_keeps_distant_regions_and_merges_neighboring_tiles() {
        use ironrdp::pdu::fast_path::{EncryptionFlags, FastPathHeader, UpdateCode};
        use ironrdp::pdu::geometry::InclusiveRectangle;

        let mut stage = test_stage();
        let mut image = crate::rdp::new_image(ironrdp::connector::DesktopSize {
            width: 1024,
            height: 768,
        })
        .unwrap();
        let payload = bitmap_payload([(0, 0), (4, 0), (1020, 767), (1020, 766)]);
        let header = FastPathHeader::new(EncryptionFlags::empty(), payload.len() + 3);
        let mut packet = encode_vec(&header).unwrap();
        packet.push(UpdateCode::Bitmap.as_u8());
        packet.extend_from_slice(&(payload.len() as u16).to_le_bytes());
        packet.extend(payload);
        stage
            .process(&mut image, Action::FastPath, &packet, None)
            .unwrap();
        assert_eq!(
            stage.take_damage_regions(),
            [
                InclusiveRectangle {
                    left: 0,
                    top: 0,
                    right: 7,
                    bottom: 0,
                },
                InclusiveRectangle {
                    left: 1020,
                    top: 766,
                    right: 1023,
                    bottom: 767,
                }
            ]
        );
        assert_eq!(&image.data()[28..32], &[1, 2, 3, 255]);
        assert_eq!(&image.data()[32..36], &[0, 0, 0, 255]);
        assert_eq!(image.data().last_chunk::<4>().unwrap(), &[1, 2, 3, 255]);
    }

    #[test]
    fn slow_path_bitmap_caps_damage_without_losing_the_last_rectangle() {
        use ironrdp::pdu::geometry::InclusiveRectangle;

        let mut stage = test_stage();
        let mut image = crate::rdp::new_image(ironrdp::connector::DesktopSize {
            width: 1024,
            height: 17,
        })
        .unwrap();
        // The 1025th rectangle starts a new row, far from the preceding one.
        let payload = bitmap_payload((0..=1024).map(|i| (i % 128 * 8, i / 128 * 2)));
        let packet = encode_raw_share_data_pdu(1003, 0x10001, 0x02, 0, &payload);
        stage
            .process(&mut image, Action::X224, &packet, None)
            .unwrap();
        let regions = stage.take_damage_regions();
        assert_eq!(regions.len(), 1024);
        assert_eq!(
            regions[1023],
            InclusiveRectangle {
                left: 0,
                top: 14,
                right: 1019,
                bottom: 16,
            }
        );
        let last_row = &image.data()[16 * 1024 * 4..];
        assert_eq!(&last_row[..4], &[1, 2, 3, 255]);
        assert_eq!(&last_row[16..20], &[0, 0, 0, 255]);
    }

    #[tokio::test]
    async fn activation_step_replays_post_demand_active_glyph_cache_orders() {
        use ironrdp::pdu::fast_path::{
            EncryptionFlags, FastPathHeader, FastPathUpdatePdu, Fragmentation, UpdateCode,
        };

        let io_channel = 1003;
        let user_channel = 1005;
        let share_id = 0x10002;
        let svc_packet = encode_sdi(1004, vec![0x08, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00]);
        let fp_sync = [0x00u8, 0x05, 0x03, 0x00, 0x00];

        let wrap_fp_orders = |order_count: u16, orders: &[u8]| -> Vec<u8> {
            let mut payload = Vec::with_capacity(2 + orders.len());
            payload.extend_from_slice(&order_count.to_le_bytes());
            payload.extend_from_slice(orders);
            let pdu = FastPathUpdatePdu {
                fragmentation: Fragmentation::Single,
                update_code: UpdateCode::Orders,
                compression_flags: Some(CompressionFlags::empty()),
                compression_type: Some(CompressionType::K64),
                data: &payload,
            };
            let body = encode_vec(&pdu).unwrap();
            let header = FastPathHeader::new(EncryptionFlags::empty(), body.len());
            let mut frame = encode_vec(&header).unwrap();
            frame.extend_from_slice(&body);
            frame
        };

        // Simulate xrdp v0.9 sending a CacheGlyph secondary order immediately after
        // DemandActive and xrdp_cache_reset(), before FontMap arrives.
        let mut cache_glyph_order = Vec::new();
        let mut glyph_body = vec![0u8, 1]; // cache_id=0, c_glyphs=1
        glyph_body.extend_from_slice(&1u16.to_le_bytes()); // cache_index=1
        glyph_body.extend_from_slice(&0i16.to_le_bytes()); // x=0
        glyph_body.extend_from_slice(&0i16.to_le_bytes()); // y=0
        glyph_body.extend_from_slice(&2u16.to_le_bytes()); // cx=2
        glyph_body.extend_from_slice(&2u16.to_le_bytes()); // cy=2
        glyph_body.extend_from_slice(&[0xC0, 0xC0, 0, 0]); // 2x2 solid glyph
        let order_length = i16::try_from(glyph_body.len() as isize - 7).unwrap();
        cache_glyph_order.push(0x01 | 0x02); // TS_STANDARD | TS_SECONDARY
        cache_glyph_order.extend_from_slice(&order_length.to_le_bytes());
        cache_glyph_order.extend_from_slice(&8u16.to_le_bytes()); // extraFlags
        cache_glyph_order.push(0x03); // TS_CACHE_GLYPH
        cache_glyph_order.extend_from_slice(&glyph_body);
        let fp_cache_glyph = wrap_fp_orders(1, &cache_glyph_order);

        let sync_body = encode_vec(&SynchronizePdu {
            target_user_id: user_channel,
        })
        .unwrap();
        let coop_body = encode_vec(&ControlPdu {
            action: ControlAction::Cooperate,
            grant_id: 0,
            control_id: 0,
        })
        .unwrap();
        let grant_body = encode_vec(&ControlPdu {
            action: ControlAction::GrantedControl,
            grant_id: user_channel,
            control_id: 1002,
        })
        .unwrap();
        let font_map_body = encode_vec(&FontPdu::default()).unwrap();

        let packets = vec![
            // Pre-DemandActive Fast-Path frame must be discarded (not replayed).
            Packet {
                action: Action::FastPath,
                bytes: BytesMut::from(&fp_sync[..]),
                received_at: None,
            },
            x224_packet(encode_demand_active(io_channel, share_id, 64, 64)),
            // Post-DemandActive Fast-Path CacheGlyph order (must be deferred & replayed!).
            Packet {
                action: Action::FastPath,
                bytes: BytesMut::from(fp_cache_glyph.as_slice()),
                received_at: None,
            },
            // Post-DemandActive slow-path update (must be decompressed & deferred).
            x224_packet(encode_raw_share_data_pdu(
                io_channel,
                share_id,
                0x02,
                0x81,                      // PACKET_FLUSHED | K64
                &[0x03, 0x00, 0x00, 0x00], // UPDATETYPE_SYNCHRONIZE
            )),
            // Interleaved static virtual channel packet (e.g. drdynvc)
            x224_packet(svc_packet.clone()),
            // Bulk-flagged finalization PDUs (xrdp keeps rdp_compression active).
            x224_packet(encode_raw_share_data_pdu(
                io_channel, share_id, 0x1f, // Synchronize
                0x81, // PACKET_FLUSHED | K64
                &sync_body,
            )),
            x224_packet(encode_raw_share_data_pdu(
                io_channel, share_id, 0x14, // Control (Cooperate)
                0x81, // PACKET_FLUSHED | K64
                &coop_body,
            )),
            x224_packet(encode_raw_share_data_pdu(
                io_channel,
                share_id,
                0x14, // Control (GrantedControl)
                0x81, // PACKET_FLUSHED | K64
                &grant_body,
            )),
            x224_packet(encode_raw_share_data_pdu(
                io_channel,
                share_id,
                0x28, // FontMap
                0x81, // PACKET_FLUSHED | K64
                &font_map_body,
            )),
        ];

        let (tx, rx) = mpsc::channel(16);
        for packet in packets {
            tx.send(Ok(packet)).await.unwrap();
        }
        let mut reader = PacketReader {
            rx,
            deferred: VecDeque::new(),
            deferred_bytes: 0,
        };
        let mut stage = test_stage();
        let mut config = crate::rdp::config();
        config.bitmap = Some(crate::rdp::bitmap_config(true).unwrap());
        let mut activation = ConnectionActivationSequence::new(config, io_channel, user_channel);
        let mut buf = WriteBuf::new();

        let finalized = loop {
            let after_demand_active = matches!(
                activation.connection_activation_state(),
                ConnectionActivationState::ConnectionFinalization { .. }
            );
            reader
                .activation_step(
                    &mut activation,
                    &mut stage,
                    io_channel,
                    after_demand_active,
                    &mut buf,
                )
                .await
                .unwrap();
            if let ConnectionActivationState::Finalized {
                desktop_size,
                share_id: negotiated_share_id,
                drawing_orders_color_depth,
                refresh_rect_support,
                ..
            } = activation.connection_activation_state()
            {
                break (
                    desktop_size,
                    negotiated_share_id,
                    refresh_rect_support,
                    drawing_orders_color_depth,
                );
            }
        };

        assert_eq!(finalized.0.width, 64);
        assert_eq!(finalized.0.height, 64);
        assert_eq!(finalized.1, share_id);
        assert!(finalized.2);

        // Reactivation recreates the renderer with the newly negotiated color depth.
        let mut image = crate::rdp::new_image(finalized.0).unwrap();
        assert!(stage.reactivate(io_channel, user_channel, share_id, false, false, 1600));
        stage.set_drawing_orders(Some(ironrdp::session::DrawingOrdersConfig {
            color_depth: finalized.3.unwrap(),
        }));

        // 1) Deferred Fast-Path CacheGlyph replays first and populates the fresh glyph cache!
        let replayed_fp = reader.read().await.unwrap();
        assert_eq!(replayed_fp.action, Action::FastPath);
        stage
            .process(&mut image, replayed_fp.action, &replayed_fp.bytes, None)
            .unwrap();

        // 2) Deferred slow-path Update (rebuilt uncompressed) replays cleanly.
        let replayed_slow = reader.read().await.unwrap();
        assert_eq!(replayed_slow.action, Action::X224);
        stage
            .process(&mut image, replayed_slow.action, &replayed_slow.bytes, None)
            .unwrap();

        // 3) Deferred SVC packet replays intact in FIFO order.
        let replayed_svc = reader.read().await.unwrap();
        assert_eq!(replayed_svc.action, Action::X224);
        assert_eq!(replayed_svc.bytes.as_ref(), svc_packet.as_slice());

        // 4) Subsequent RefreshRectangle repaint sends ONLY GlyphIndex referencing glyph 1
        //    (without resending CacheGlyph) — text MUST render on the resized framebuffer!
        let mut draw_glyph = Vec::new();
        draw_glyph.push(0x01 | 0x08); // TS_STANDARD | TS_TYPE_CHANGE
        draw_glyph.push(0x1B); // GlyphIndex
        let ff: u32 = 0x0000_3FFF | 0x0008_0000 | 0x0010_0000 | 0x0020_0000;
        draw_glyph.extend_from_slice(&ff.to_le_bytes()[..3]);
        draw_glyph.push(0); // cache_id=0
        draw_glyph.push(0x03); // fl_accel
        draw_glyph.push(0); // ul_char_inc=0
        draw_glyph.push(0); // f_op_redundant=0
        draw_glyph.extend_from_slice(&[250, 240, 10]); // backColor (glyph foreground)
        draw_glyph.extend_from_slice(&[0, 0, 0]); // foreColor
        for v in [9i16, 19, 15, 25, 0, 0, 0, 0, 10, 20] {
            draw_glyph.extend_from_slice(&v.to_le_bytes());
        }
        let glyph_stream = [1u8, 0]; // glyph 1 at dx=0
        draw_glyph.push(glyph_stream.len() as u8);
        draw_glyph.extend_from_slice(&glyph_stream);

        stage
            .process(
                &mut image,
                Action::FastPath,
                &wrap_fp_orders(1, &draw_glyph),
                None,
            )
            .unwrap();
        let offset = (20usize * 64 + 10) * 4;
        assert_eq!(&image.data()[offset..offset + 4], &[250, 240, 10, 255]);

        // Keep helper for uncompressed ShareDataPdu exercised too.
        let uncompressed_font_map = encode_share_data_pdu(
            io_channel,
            share_id,
            ShareDataPdu::FontMap(FontPdu::default()),
        );
        assert!(matches!(
            prepare_reactivation_x224(
                x224_packet(uncompressed_font_map),
                io_channel,
                &mut stage,
                true,
            )
            .unwrap(),
            ReactivationAction::Process(_, _)
        ));
    }
}
