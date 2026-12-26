use std::io::{self, Write};

use serde::{Deserialize, Serialize};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

use crate::api::desktop::{
    DesktopClipboardEvent, DesktopCursor, DesktopFrame, DesktopHandshake, DesktopInputEvent,
    DesktopNetworkStats, DesktopTile,
};
use crate::api::vnc::VncInputEvent;

pub(super) const VERSION: u32 = 2;
pub(super) const MAX_IN_FLIGHT: usize = 16;
pub(super) const MAX_FRAME_BYTES: usize = 128 * 1024 * 1024;
// Clipboard text can be 16 MiB; JSON control-character escaping can expand it
// by six. Desktop pixels are never encoded into a pipe message.
const MAX_RECORD: usize = 98 * 1024 * 1024;

#[derive(Serialize, Deserialize)]
pub(super) struct Packet<T> {
    pub id: u32,
    pub body: T,
}

#[derive(Serialize, Deserialize)]
pub(super) struct MapOffer {
    pub handle: u64,
    pub capacity: u32,
}

#[derive(Serialize, Deserialize)]
pub(super) struct GpuSurfaceOffer {
    pub handle: u64,
    pub generation: u64,
}

#[derive(Serialize, Deserialize)]
pub(super) enum Request {
    Prepare {
        version: u32,
        host: String,
        port: u16,
    },
    PreparePage {
        version: u32,
        host: String,
        port: u16,
        gateway: crate::api::page::PageGateway,
    },
    PrepareTunnel {
        version: u32,
        host: String,
        port: u16,
        tunnel_handle: u64,
    },
    VncConnect {
        version: u32,
        host: String,
        port: u16,
        #[serde(default)]
        username: String,
        password: String,
        #[serde(default)]
        audio_playback: bool,
        page_gateway: Option<crate::api::page::PageGateway>,
    },
    VncConnectTunnel {
        version: u32,
        #[serde(default)]
        username: String,
        password: String,
        #[serde(default)]
        audio_playback: bool,
        tunnel_handle: u64,
    },
    Authenticate {
        fingerprint: String,
        username: String,
        password: String,
        domain: String,
        #[serde(default)]
        preferences: crate::rdp::ClientPreferences,
        #[serde(default)]
        gpu_adapter_luid: Option<u64>,
    },
    DisableGpu,
    Frame {
        after: u32,
        #[serde(default)]
        native: bool,
        mapping: Option<MapOffer>,
    },
    Input {
        kind: u8,
        code: u16,
        flags: u16,
        x: u16,
        y: u16,
        text: String,
    },
    VncInput {
        kind: u8,
        code: u32,
        flags: u16,
        x: u16,
        y: u16,
        text: String,
    },
    VncInputBatch(Vec<VncInputEvent>),
    VncFramesVisible(bool),
    InputBatch(Vec<DesktopInputEvent>),
    Resize {
        width: u16,
        height: u16,
    },
    NetworkStats,
    SetAudioPlayback(bool),
    SetQualityMode {
        mode: u8,
    },
    ClipboardActive {
        active: bool,
        directory: String,
    },
    ClipboardUpdate {
        text: Option<String>,
        files: Vec<String>,
    },
    ClipboardEvent {
        after: u32,
    },
    ClipboardReadOffer {
        offer_id: u32,
        #[serde(default)]
        file_list_only: bool,
    },
    ClipboardPreparePaste,
    ClipboardCancel,
    Probe,
    Close,
}

#[derive(Serialize, Deserialize)]
pub(super) enum Reply {
    Done,
    Handshake(DesktopHandshake),
    Frame(Option<DesktopFrame>),
    BgraFrame(DesktopFrame),
    GpuFrame {
        frame: DesktopFrame,
        surface: GpuSurfaceOffer,
    },
    NeedFrameSpace(u32),
    Resize(bool),
    NetworkStats(DesktopNetworkStats),
    Clipboard(Option<DesktopClipboardEvent>),
    Error(String),
}

fn invalid() -> io::Error {
    // Original parser errors may include protocol data, including credentials.
    io::Error::new(io::ErrorKind::InvalidData, "invalid desktop worker message")
}

#[cfg(test)]
pub(super) async fn read<T: serde::de::DeserializeOwned>(
    source: &mut (impl AsyncRead + Unpin),
) -> io::Result<Packet<T>> {
    serde_json::from_slice(&read_record(source).await?).map_err(|_| invalid())
}

async fn read_record(source: &mut (impl AsyncRead + Unpin)) -> io::Result<Vec<u8>> {
    let len = source.read_u32_le().await? as usize;
    if len == 0 || len > MAX_RECORD {
        return Err(invalid());
    }
    let mut bytes = vec![0; len];
    source.read_exact(&mut bytes).await?;
    Ok(bytes)
}

pub(super) async fn write<T: Serialize>(
    target: &mut (impl AsyncWrite + Unpin),
    message: Packet<T>,
) -> io::Result<()> {
    // Reserve the 4-byte length prefix so the header and body share one write syscall.
    let mut bytes = BoundedRecord(vec![0; 4]);
    serde_json::to_writer(&mut bytes, &message).map_err(|_| invalid())?;
    drop(message);
    let body_len = bytes.0.len() - 4;
    if body_len > MAX_RECORD {
        return Err(invalid());
    }
    bytes.0[..4].copy_from_slice(&(body_len as u32).to_le_bytes());
    target.write_all(&bytes.0).await?;
    target.flush().await
}

async fn write_record(target: &mut (impl AsyncWrite + Unpin), bytes: &[u8]) -> io::Result<()> {
    let mut frame = Vec::with_capacity(4 + bytes.len());
    frame.extend_from_slice(&(bytes.len() as u32).to_le_bytes());
    frame.extend_from_slice(bytes);
    target.write_all(&frame).await?;
    target.flush().await
}

// The length prefix is common to both formats. A zero byte distinguishes binary
// frame replies / hot-path requests from JSON control objects.
const BINARY_FRAME: u8 = 0;
const BINARY_REQUEST: u8 = 0;
const MAX_FRAME_TILES: usize = 2048;
const MAX_INPUT_BATCH_WIRE: usize = 4096;

fn u32_le(source: &mut &[u8]) -> io::Result<u32> {
    Ok(u32::from_le_bytes(number(source)?))
}

fn encode_request(packet: &Packet<Request>) -> io::Result<Option<Vec<u8>>> {
    let out = match &packet.body {
        Request::Frame {
            after,
            native,
            mapping,
        } => {
            let mut out = Vec::with_capacity(23);
            // Tag 1 requests a Flutter atlas. Tag 4 permits tightly packed
            // texture patches without filtering gutters.
            out.extend([BINARY_REQUEST, if *native { 4 } else { 1 }]);
            out.extend(packet.id.to_le_bytes());
            out.extend(after.to_le_bytes());
            if let Some(map) = mapping {
                out.push(1);
                out.extend(map.handle.to_le_bytes());
                out.extend(map.capacity.to_le_bytes());
            } else {
                out.push(0);
            }
            out
        }
        Request::InputBatch(events) => {
            if events.len() > MAX_INPUT_BATCH_WIRE {
                return Err(invalid());
            }
            let mut out = Vec::with_capacity(8 + events.len() * 9);
            out.extend([BINARY_REQUEST, 2]);
            out.extend(packet.id.to_le_bytes());
            out.extend((events.len() as u16).to_le_bytes());
            for event in events {
                out.push(u8::from(event.pointer));
                for value in [event.code, event.flags, event.x, event.y] {
                    out.extend(value.to_le_bytes());
                }
            }
            out
        }
        Request::VncInputBatch(events) => {
            if events.len() > MAX_INPUT_BATCH_WIRE {
                return Err(invalid());
            }
            let mut out = Vec::with_capacity(8 + events.len() * 11);
            out.extend([BINARY_REQUEST, 3]);
            out.extend(packet.id.to_le_bytes());
            out.extend((events.len() as u16).to_le_bytes());
            for event in events {
                out.push(u8::from(event.pointer));
                out.extend(event.code.to_le_bytes());
                for value in [event.flags, event.x, event.y] {
                    out.extend(value.to_le_bytes());
                }
            }
            out
        }
        _ => return Ok(None),
    };
    Ok(Some(out))
}

fn decode_request(mut input: &[u8]) -> io::Result<Packet<Request>> {
    let [BINARY_REQUEST, tag @ 1..=4] = number(&mut input)? else {
        return Err(invalid());
    };
    let id = u32_le(&mut input)?;
    let body = match tag {
        1 | 4 => {
            let after = u32_le(&mut input)?;
            let [has_map] = number(&mut input)?;
            let mapping = match has_map {
                0 => None,
                1 => {
                    let handle = u64::from_le_bytes(number(&mut input)?);
                    let capacity = u32_le(&mut input)?;
                    Some(MapOffer { handle, capacity })
                }
                _ => return Err(invalid()),
            };
            Request::Frame {
                after,
                native: tag == 4,
                mapping,
            }
        }
        2 => {
            let count = usize::from(short(&mut input)?);
            if count > MAX_INPUT_BATCH_WIRE || input.len() != count * 9 {
                return Err(invalid());
            }
            let mut events = Vec::with_capacity(count);
            for _ in 0..count {
                let [pointer] = number(&mut input)?;
                if pointer > 1 {
                    return Err(invalid());
                }
                events.push(DesktopInputEvent {
                    pointer: pointer == 1,
                    code: short(&mut input)?,
                    flags: short(&mut input)?,
                    x: short(&mut input)?,
                    y: short(&mut input)?,
                });
            }
            Request::InputBatch(events)
        }
        3 => {
            let count = usize::from(short(&mut input)?);
            if count > MAX_INPUT_BATCH_WIRE || input.len() != count * 11 {
                return Err(invalid());
            }
            let mut events = Vec::with_capacity(count);
            for _ in 0..count {
                let [pointer] = number(&mut input)?;
                if pointer > 1 {
                    return Err(invalid());
                }
                events.push(VncInputEvent {
                    pointer: pointer == 1,
                    code: u32_le(&mut input)?,
                    flags: short(&mut input)?,
                    x: short(&mut input)?,
                    y: short(&mut input)?,
                });
            }
            Request::VncInputBatch(events)
        }
        _ => return Err(invalid()),
    };
    if !input.is_empty() {
        return Err(invalid());
    }
    Ok(Packet { id, body })
}

pub(super) async fn read_request(
    source: &mut (impl AsyncRead + Unpin),
) -> io::Result<Packet<Request>> {
    let bytes = read_record(source).await?;
    if bytes.first() == Some(&BINARY_REQUEST) {
        decode_request(&bytes)
    } else {
        serde_json::from_slice(&bytes).map_err(|_| invalid())
    }
}

pub(super) async fn write_request(
    target: &mut (impl AsyncWrite + Unpin),
    packet: Packet<Request>,
) -> io::Result<()> {
    if let Some(bytes) = encode_request(&packet)? {
        drop(packet);
        write_record(target, &bytes).await
    } else {
        write(target, packet).await
    }
}

fn encode_frame_reply(packet: &Packet<Reply>) -> io::Result<Option<Vec<u8>>> {
    let (tag, frame, surface) = match &packet.body {
        Reply::Frame(None) => (0, None, None),
        Reply::Frame(Some(frame)) => (1, Some(frame), None),
        Reply::GpuFrame { frame, surface } => (2, Some(frame), Some(surface)),
        Reply::BgraFrame(frame) => (3, Some(frame), None),
        _ => return Ok(None),
    };
    let mut out = vec![BINARY_FRAME, tag];
    out.extend(packet.id.to_le_bytes());
    let Some(frame) = frame else {
        return Ok(Some(out));
    };
    if frame.tiles.len() > MAX_FRAME_TILES {
        return Err(invalid());
    }
    out.extend(frame.sequence.to_le_bytes());
    for value in [
        frame.width,
        frame.height,
        frame.bitmap_width,
        frame.bitmap_height,
    ] {
        out.extend(value.to_le_bytes());
    }
    out.extend((frame.tiles.len() as u16).to_le_bytes());
    for tile in &frame.tiles {
        for value in [
            tile.x,
            tile.y,
            tile.width,
            tile.height,
            tile.source_x,
            tile.source_y,
        ] {
            out.extend(value.to_le_bytes());
        }
    }
    if let Some(cursor) = &frame.cursor {
        if cursor.kind > 2 || cursor.rgba.len() > MAX_RECORD - out.len() - 32 {
            return Err(invalid());
        }
        out.push(cursor.kind + 1);
        if cursor.kind == 2 {
            if cursor.width == 0 || cursor.height == 0 {
                return Err(invalid());
            }
            for value in [
                cursor.width,
                cursor.height,
                cursor.hotspot_x.min(cursor.width - 1),
                cursor.hotspot_y.min(cursor.height - 1),
            ] {
                out.extend(value.to_le_bytes());
            }
            out.extend_from_slice(&cursor.rgba);
        }
    } else {
        out.push(0);
    }
    if let Some(surface) = surface {
        out.extend(surface.handle.to_le_bytes());
        out.extend(surface.generation.to_le_bytes());
    }
    Ok(Some(out))
}

fn take<'a>(source: &mut &'a [u8], count: usize) -> io::Result<&'a [u8]> {
    let (head, tail) = source.split_at_checked(count).ok_or_else(invalid)?;
    *source = tail;
    Ok(head)
}

fn number<const N: usize>(source: &mut &[u8]) -> io::Result<[u8; N]> {
    take(source, N)?.try_into().map_err(|_| invalid())
}

fn short(source: &mut &[u8]) -> io::Result<u16> {
    Ok(u16::from_le_bytes(number(source)?))
}

fn decode_frame_reply(mut input: &[u8]) -> io::Result<Packet<Reply>> {
    let [BINARY_FRAME, tag @ 0..=3] = number(&mut input)? else {
        return Err(invalid());
    };
    let id = u32::from_le_bytes(number(&mut input)?);
    let body = if tag == 0 {
        Reply::Frame(None)
    } else {
        let sequence = u32::from_le_bytes(number(&mut input)?);
        let width = short(&mut input)?;
        let height = short(&mut input)?;
        let bitmap_width = short(&mut input)?;
        let bitmap_height = short(&mut input)?;
        let count = usize::from(short(&mut input)?);
        if sequence == 0
            || width == 0
            || height == 0
            || count > MAX_FRAME_TILES
            || (bitmap_width == 0) != (bitmap_height == 0)
            || (count == 0 && bitmap_width != 0 && (bitmap_width, bitmap_height) != (width, height))
            || (tag == 2 && (count != 0 || bitmap_width != 0))
            || input.len() < count * 12
        {
            return Err(invalid());
        }
        let mut tiles = Vec::with_capacity(count);
        for _ in 0..count {
            let tile = DesktopTile {
                x: short(&mut input)?,
                y: short(&mut input)?,
                width: short(&mut input)?,
                height: short(&mut input)?,
                source_x: short(&mut input)?,
                source_y: short(&mut input)?,
            };
            let fits = |start: u16, extent: u16, limit: u16| {
                extent != 0 && start.checked_add(extent).is_some_and(|end| end <= limit)
            };
            if !fits(tile.x, tile.width, width)
                || !fits(tile.y, tile.height, height)
                || !fits(tile.source_x, tile.width, bitmap_width)
                || !fits(tile.source_y, tile.height, bitmap_height)
            {
                return Err(invalid());
            }
            tiles.push(tile);
        }
        let [cursor] = number(&mut input)?;
        let cursor = match cursor {
            0 => None,
            kind @ 1..=3 => {
                let (width, height, hotspot_x, hotspot_y, rgba) = if kind == 3 {
                    let width = short(&mut input)?;
                    let height = short(&mut input)?;
                    let x = short(&mut input)?;
                    let y = short(&mut input)?;
                    if x >= width || y >= height {
                        return Err(invalid());
                    }
                    let bytes = usize::from(width)
                        .checked_mul(usize::from(height))
                        .and_then(|n| n.checked_mul(4))
                        .ok_or_else(invalid)?;
                    (width, height, x, y, take(&mut input, bytes)?.to_vec())
                } else {
                    (0, 0, 0, 0, Vec::new())
                };
                Some(DesktopCursor {
                    kind: kind - 1,
                    width,
                    height,
                    hotspot_x,
                    hotspot_y,
                    rgba,
                })
            }
            _ => return Err(invalid()),
        };
        let frame = DesktopFrame {
            sequence,
            width,
            height,
            bitmap_width,
            bitmap_height,
            rgba: Vec::new(),
            tiles,
            cursor,
            texture_id: None,
        };
        if tag == 2 {
            let handle = u64::from_le_bytes(number(&mut input)?);
            let generation = u64::from_le_bytes(number(&mut input)?);
            if handle == 0 {
                return Err(invalid());
            }
            Reply::GpuFrame {
                frame,
                surface: GpuSurfaceOffer { handle, generation },
            }
        } else if tag == 3 {
            Reply::BgraFrame(frame)
        } else {
            Reply::Frame(Some(frame))
        }
    };
    if !input.is_empty() {
        return Err(invalid());
    }
    Ok(Packet { id, body })
}

pub(super) async fn read_reply(source: &mut (impl AsyncRead + Unpin)) -> io::Result<Packet<Reply>> {
    let bytes = read_record(source).await?;
    if bytes.first() == Some(&BINARY_FRAME) {
        decode_frame_reply(&bytes)
    } else {
        serde_json::from_slice(&bytes).map_err(|_| invalid())
    }
}

pub(super) async fn write_reply(
    target: &mut (impl AsyncWrite + Unpin),
    packet: Packet<Reply>,
) -> io::Result<()> {
    if let Some(bytes) = encode_frame_reply(&packet)? {
        drop(packet);
        write_record(target, &bytes).await
    } else {
        write(target, packet).await
    }
}

struct BoundedRecord(Vec<u8>);

impl Write for BoundedRecord {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        if buf.len() > MAX_RECORD - self.0.len() {
            return Err(invalid());
        }
        self.0.extend_from_slice(buf);
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn rejects_oversized_records_before_waiting_for_the_body() {
        let (mut writer, mut reader) = tokio::io::duplex(4);
        writer.write_u32_le(MAX_RECORD as u32 + 1).await.unwrap();
        let result = read::<Request>(&mut reader).await;
        assert!(matches!(result, Err(error) if error.kind() == io::ErrorKind::InvalidData));
    }

    #[tokio::test]
    async fn frame_records_keep_sequence_and_size_without_large_pixel_data() {
        let (mut writer, mut reader) = tokio::io::duplex(512);
        write_reply(
            &mut writer,
            Packet {
                id: 42,
                body: Reply::Frame(Some(DesktopFrame {
                    sequence: 2,
                    width: 1280,
                    height: 800,
                    bitmap_width: 2,
                    bitmap_height: 2,
                    rgba: vec![32; 1280 * 800 * 4],
                    tiles: vec![DesktopTile {
                        x: 21,
                        y: 34,
                        width: 2,
                        height: 2,
                        source_x: 0,
                        source_y: 0,
                    }],
                    cursor: Some(DesktopCursor {
                        kind: 2,
                        width: 2,
                        height: 1,
                        hotspot_x: 1,
                        hotspot_y: 0,
                        rgba: vec![1, 2, 3, 255, 4, 5, 6, 255],
                    }),
                    texture_id: Some(99),
                })),
            },
        )
        .await
        .unwrap();
        let bytes = read_record(&mut reader).await.unwrap();
        assert!(bytes.len() < 64);
        assert!(decode_frame_reply(&bytes[..bytes.len() - 1]).is_err());
        let packet = decode_frame_reply(&bytes).unwrap();
        let Reply::Frame(Some(frame)) = packet.body else {
            panic!("expected frame record")
        };
        assert_eq!((packet.id, frame.sequence, frame.width), (42, 2, 1280));
        assert!(frame.rgba.is_empty());
        assert!(frame.texture_id.is_none());
        assert_eq!((frame.tiles[0].x, frame.tiles[0].y), (21, 34));
        assert_eq!(frame.cursor.unwrap().rgba, [1, 2, 3, 255, 4, 5, 6, 255]);
    }

    #[tokio::test]
    async fn rdp_preferences_are_carried_in_the_worker_authentication_request() {
        let (mut writer, mut reader) = tokio::io::duplex(1024);
        write(
            &mut writer,
            Packet {
                id: 1,
                body: Request::Authenticate {
                    fingerprint: "fixture".into(),
                    username: "test".into(),
                    password: "test".into(),
                    domain: String::new(),
                    preferences: crate::rdp::ClientPreferences {
                        keyboard_layout: Some(0x0804),
                        performance_mode: true,
                        audio_playback: true,
                        h264_hardware_decoding: true,
                        rdp_drive_mappings: vec![
                            crate::api::desktop::DesktopDriveMapping {
                                name: "Exchange".into(),
                                local_path: r"C:\Users\test\Exchange".into(),
                            },
                            crate::api::desktop::DesktopDriveMapping {
                                name: "Exchange(2)".into(),
                                local_path: r"C:\Temp\Exchange".into(),
                            },
                        ],
                        bitmap_cache: None,
                    },
                    gpu_adapter_luid: None,
                },
            },
        )
        .await
        .unwrap();
        assert!(matches!(
            read::<Request>(&mut reader).await.unwrap().body,
            Request::Authenticate { preferences, gpu_adapter_luid: None, .. }
                if preferences.keyboard_layout == Some(0x0804)
                    && preferences.performance_mode && preferences.h264_hardware_decoding
                    && preferences.audio_playback
                    && matches!(preferences.rdp_drive_mappings.as_slice(), [first, second]
                        if first.name == "Exchange"
                            && first.local_path == r"C:\Users\test\Exchange"
                            && second.name == "Exchange(2)"
                            && second.local_path == r"C:\Temp\Exchange")
        ));
    }

    #[tokio::test]
    async fn gateway_rdp_and_vnc_requests_round_trip_over_pipe() {
        let (mut writer, mut reader) = tokio::io::duplex(4096);
        let gateway = crate::api::page::PageGateway {
            server_host: "page.example.com".into(),
            server_port: 443,
            client_id: "client-1".into(),
            token: "tok".into(),
            server_fingerprint: "SHA256:AA".into(),
        };
        let requests = [
            Request::PreparePage {
                version: VERSION,
                host: "rdp.internal".into(),
                port: 3389,
                gateway: gateway.clone(),
            },
            Request::PrepareTunnel {
                version: VERSION,
                host: "rdp.internal".into(),
                port: 3389,
                tunnel_handle: 0x1234,
            },
            Request::VncConnect {
                version: VERSION,
                host: "vnc.internal".into(),
                port: 5900,
                username: "mac-user".into(),
                password: "pw".into(),
                audio_playback: true,
                page_gateway: Some(gateway),
            },
            Request::VncConnectTunnel {
                version: VERSION,
                username: "mac-user".into(),
                password: "pw".into(),
                audio_playback: false,
                tunnel_handle: 0x5678,
            },
            Request::VncInput {
                kind: 0,
                code: 0x0100_4e2d,
                flags: 0,
                x: 0,
                y: 0,
                text: String::new(),
            },
            Request::VncInputBatch(vec![VncInputEvent {
                pointer: true,
                code: 0,
                flags: 0x0800,
                x: 10,
                y: 20,
            }]),
        ];
        for (index, body) in requests.into_iter().enumerate() {
            write(
                &mut writer,
                Packet {
                    id: index as u32 + 1,
                    body,
                },
            )
            .await
            .unwrap();
        }
        assert!(matches!(
            read::<Request>(&mut reader).await.unwrap().body,
            Request::PreparePage { port: 3389, .. }
        ));
        assert!(matches!(
            read::<Request>(&mut reader).await.unwrap().body,
            Request::PrepareTunnel {
                tunnel_handle: 0x1234,
                ..
            }
        ));
        assert!(matches!(
            read::<Request>(&mut reader).await.unwrap().body,
            Request::VncConnect {
                port: 5900,
                audio_playback: true,
                page_gateway: Some(_),
                ..
            }
        ));
        assert!(matches!(
            read::<Request>(&mut reader).await.unwrap().body,
            Request::VncConnectTunnel {
                tunnel_handle: 0x5678,
                audio_playback: false,
                ..
            }
        ));
        assert!(matches!(
            read::<Request>(&mut reader).await.unwrap().body,
            Request::VncInput {
                code: 0x0100_4e2d,
                ..
            }
        ));
        assert!(matches!(
            read::<Request>(&mut reader).await.unwrap().body,
            Request::VncInputBatch(events) if events.len() == 1 && events[0].pointer && events[0].x == 10
        ));
    }

    #[tokio::test]
    async fn gpu_frame_and_disable_gpu_round_trip_over_pipe() {
        let (mut writer, mut reader) = tokio::io::duplex(2048);
        write(
            &mut writer,
            Packet {
                id: 7,
                body: Request::DisableGpu,
            },
        )
        .await
        .unwrap();
        assert!(matches!(
            read::<Request>(&mut reader).await.unwrap().body,
            Request::DisableGpu
        ));

        write_reply(
            &mut writer,
            Packet {
                id: 8,
                body: Reply::GpuFrame {
                    frame: DesktopFrame {
                        sequence: 5,
                        width: 1920,
                        height: 1080,
                        bitmap_width: 0,
                        bitmap_height: 0,
                        rgba: Vec::new(),
                        tiles: Vec::new(),
                        cursor: None,
                        texture_id: None,
                    },
                    surface: GpuSurfaceOffer {
                        handle: 0xDEAD_BEEF,
                        generation: 3,
                    },
                },
            },
        )
        .await
        .unwrap();
        let Reply::GpuFrame { frame, surface } = read_reply(&mut reader).await.unwrap().body else {
            panic!("expected GpuFrame reply");
        };
        assert_eq!((frame.sequence, frame.width, frame.height), (5, 1920, 1080));
        assert_eq!((surface.handle, surface.generation), (0xDEAD_BEEF, 3));
    }

    #[tokio::test]
    async fn network_stats_quality_and_audio_round_trip_over_pipe() {
        let (mut writer, mut reader) = tokio::io::duplex(2048);
        write(
            &mut writer,
            Packet {
                id: 11,
                body: Request::NetworkStats,
            },
        )
        .await
        .unwrap();
        write(
            &mut writer,
            Packet {
                id: 12,
                body: Request::SetQualityMode { mode: 2 },
            },
        )
        .await
        .unwrap();
        assert!(matches!(
            read::<Request>(&mut reader).await.unwrap().body,
            Request::NetworkStats
        ));
        assert!(matches!(
            read::<Request>(&mut reader).await.unwrap().body,
            Request::SetQualityMode { mode: 2 }
        ));

        for enabled in [false, true] {
            write(
                &mut writer,
                Packet {
                    id: 13,
                    body: Request::SetAudioPlayback(enabled),
                },
            )
            .await
            .unwrap();
            assert!(matches!(
                read::<Request>(&mut reader).await.unwrap().body,
                Request::SetAudioPlayback(value) if value == enabled
            ));
        }

        let expected = DesktopNetworkStats {
            rtt_ms: Some(42),
            throughput_kbps: 2400,
            bandwidth_kbps: Some(12000),
            packet_loss_permille: Some(5),
            fps: 58,
            signal_level: 4,
            quality_tier: 1,
            quality_mode: 0,
            transport_kind: 1,
        };
        write(
            &mut writer,
            Packet {
                id: 11,
                body: Reply::NetworkStats(expected),
            },
        )
        .await
        .unwrap();
        let Reply::NetworkStats(actual) = read::<Reply>(&mut reader).await.unwrap().body else {
            panic!("expected NetworkStats reply");
        };
        assert_eq!(actual, expected);
    }

    #[tokio::test]
    async fn binary_requests_and_bgra_frame_round_trip() {
        let (mut writer, mut reader) = tokio::io::duplex(4096);
        let requests = [
            Request::Frame {
                after: 9,
                native: true,
                mapping: Some(MapOffer {
                    handle: 0x1234_5678_9abc_def0,
                    capacity: 4096,
                }),
            },
            Request::Frame {
                after: 10,
                native: false,
                mapping: None,
            },
            Request::InputBatch(vec![DesktopInputEvent {
                pointer: true,
                code: 0x1000,
                flags: 0x0800,
                x: 120,
                y: 240,
            }]),
            Request::VncInputBatch(vec![VncInputEvent {
                pointer: false,
                code: 0x0100_4e2d,
                flags: 1,
                x: 0,
                y: 0,
            }]),
        ];
        for (index, body) in requests.into_iter().enumerate() {
            write_request(
                &mut writer,
                Packet {
                    id: index as u32 + 1,
                    body,
                },
            )
            .await
            .unwrap();
        }
        assert!(matches!(
            read_request(&mut reader).await.unwrap(),
            Packet {
                id: 1,
                body: Request::Frame {
                    after: 9,
                    native: true,
                    mapping: Some(MapOffer {
                        handle: 0x1234_5678_9abc_def0,
                        capacity: 4096,
                    }),
                },
            }
        ));
        assert!(matches!(
            read_request(&mut reader).await.unwrap(),
            Packet {
                id: 2,
                body: Request::Frame {
                    after: 10,
                    native: false,
                    mapping: None,
                },
            }
        ));
        assert!(matches!(
            read_request(&mut reader).await.unwrap(),
            Packet {
                id: 3,
                body: Request::InputBatch(events),
            } if events.len() == 1 && events[0].pointer && events[0].code == 0x1000 && events[0].x == 120 && events[0].y == 240
        ));
        assert!(matches!(
            read_request(&mut reader).await.unwrap(),
            Packet {
                id: 4,
                body: Request::VncInputBatch(events),
            } if events.len() == 1 && !events[0].pointer && events[0].code == 0x0100_4e2d && events[0].flags == 1
        ));

        assert!(decode_request(&[BINARY_REQUEST, 9, 1, 0, 0, 0]).is_err());
        assert!(decode_request(&[BINARY_REQUEST, 1, 1, 0, 0, 0]).is_err());

        write_reply(
            &mut writer,
            Packet {
                id: 5,
                body: Reply::BgraFrame(DesktopFrame {
                    sequence: 7,
                    width: 800,
                    height: 600,
                    bitmap_width: 800,
                    bitmap_height: 600,
                    rgba: Vec::new(),
                    tiles: Vec::new(),
                    cursor: None,
                    texture_id: None,
                }),
            },
        )
        .await
        .unwrap();
        assert!(matches!(
            read_reply(&mut reader).await.unwrap(),
            Packet {
                id: 5,
                body: Reply::BgraFrame(frame),
            } if frame.sequence == 7 && frame.width == 800 && frame.height == 600
        ));
    }
}
