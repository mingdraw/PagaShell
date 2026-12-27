use super::*;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::mpsc;

async fn initialize(stream: &mut TcpStream, minor: u8, password: bool) {
    let version = format!("RFB 003.00{minor}\n");
    stream.write_all(version.as_bytes()).await.unwrap();
    let mut response = [0; 12];
    stream.read_exact(&mut response).await.unwrap();
    assert_eq!(&response, version.as_bytes());
    let security = if password { 2 } else { 1 };
    if minor == 3 {
        stream.write_u32(security).await.unwrap();
    } else {
        stream.write_all(&[1, security as u8]).await.unwrap();
        assert_eq!(stream.read_u8().await.unwrap(), security as u8);
    }
    if password {
        stream
            .write_all(&(0u8..16).collect::<Vec<_>>())
            .await
            .unwrap();
        let mut response = [0; 16];
        stream.read_exact(&mut response).await.unwrap();
        // DES response calculated independently with OpenSSL; secret is a test fixture.
        assert_eq!(
            response,
            [
                0xee, 0x22, 0x53, 0x9f, 0x33, 0xa5, 0x98, 0x3e, 0xc1, 0x2f, 0x9c, 0x2e, 0xdb, 0xc9,
                0x95, 0xdd
            ]
        );
    }
    if password || minor == 8 {
        stream.write_u32(0).await.unwrap();
    }
    assert_eq!(stream.read_u8().await.unwrap(), 1); // Shared desktop.
    stream.write_u16(2).await.unwrap();
    stream.write_u16(1).await.unwrap();
    // Native 32-bit LE BGRA; client keeps it without sending SetPixelFormat.
    stream
        .write_all(&[32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0])
        .await
        .unwrap();
    stream.write_u32(4).await.unwrap();
    stream.write_all(b"test").await.unwrap();
    let encodings = read_encodings(stream).await;
    assert_eq!(&encodings[..4], &[7, 16, 6, 5]);
    for expected in [0, 1, -312, -313, -254, -23, -259] {
        assert!(encodings.contains(&expected));
    }
}

async fn read_encodings(stream: &mut TcpStream) -> Vec<i32> {
    assert_eq!(stream.read_u8().await.unwrap(), 2);
    assert_eq!(stream.read_u8().await.unwrap(), 0);
    let encodings = stream.read_u16().await.unwrap();
    let mut result = Vec::with_capacity(usize::from(encodings));
    for _ in 0..encodings {
        result.push(stream.read_i32().await.unwrap());
    }
    result
}

pub(crate) fn raw_frame(x: u16, width: u16, pixels: &[u8]) -> Vec<u8> {
    encoded_frame(0, x, width, pixels)
}

fn encoded_frame(encoding: i32, x: u16, width: u16, pixels: &[u8]) -> Vec<u8> {
    let mut bytes = vec![0, 0, 0, 1]; // FramebufferUpdate, one rectangle.
    bytes.extend_from_slice(&x.to_be_bytes());
    bytes.extend_from_slice(&0u16.to_be_bytes());
    bytes.extend_from_slice(&width.to_be_bytes());
    bytes.extend_from_slice(&1u16.to_be_bytes());
    bytes.extend_from_slice(&encoding.to_be_bytes());
    bytes.extend_from_slice(pixels);
    bytes
}

async fn read_client_body(stream: &mut TcpStream, kind: u8) -> std::io::Result<Vec<u8>> {
    let static_size = match kind {
        0 => 19,
        2 => 3,
        3 | 150 => 9,
        4 => 7,
        5 => 5,
        248 => 8,
        255 => 3,
        _ => panic!("unexpected input type {kind}"),
    };
    let mut bytes = vec![kind; 1 + static_size];
    stream.read_exact(&mut bytes[1..]).await?;
    let extra = match kind {
        2 => 4 * usize::from(u16::from_be_bytes([bytes[2], bytes[3]])),
        248 => usize::from(bytes[8]),
        255 if bytes[1..] == [1, 0, 2] => 6,
        _ => 0,
    };
    bytes.resize(bytes.len() + extra, 0);
    stream.read_exact(&mut bytes[1 + static_size..]).await?;
    Ok(bytes)
}

pub(crate) async fn server(
    minor: u8,
    password: bool,
) -> (
    u16,
    mpsc::UnboundedSender<Vec<u8>>,
    mpsc::UnboundedReceiver<Vec<u8>>,
    tokio::task::JoinHandle<()>,
) {
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let (commands, mut command_rx) = mpsc::unbounded_channel::<Vec<u8>>();
    let (events, event_rx) = mpsc::unbounded_channel();
    let worker = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        initialize(&mut stream, minor, password).await;
        loop {
            tokio::select! {
                message = command_rx.recv() => {
                    let Some(message) = message else { break; };
                    if stream.write_all(&message).await.is_err() { break; }
                }
                kind = stream.read_u8() => {
                    let Ok(kind) = kind else { break; };
                    let Ok(bytes) = read_client_body(&mut stream, kind).await else { break; };
                    let _ = events.send(bytes);
                }
            }
        }
    });
    (port, commands, event_rx, worker)
}

async fn next_rfb_message(events: &mut mpsc::UnboundedReceiver<Vec<u8>>) -> Vec<u8> {
    tokio::time::timeout(Duration::from_secs(2), events.recv())
        .await
        .unwrap()
        .unwrap()
}

pub(crate) async fn next_frame(id: u32, after: u32, expected: &[u8]) -> DesktopFrame {
    tokio::time::timeout(Duration::from_secs(3), async {
        let mut sequence = after;
        loop {
            if let Some(frame) = frame(id, sequence).await.unwrap() {
                sequence = frame.sequence;
                if frame.rgba.starts_with(expected) {
                    return frame;
                }
            }
        }
    })
    .await
    .unwrap()
}

#[tokio::test]
async fn rfb_versions_password_frame_pointer_keyboard_and_disconnect() {
    for (minor, password) in [
        (3, false),
        (7, false),
        (8, false),
        (3, true),
        (7, true),
        (8, true),
    ] {
        let (port, commands, mut events, worker) = server(minor, password).await;
        let id = connect(
            "127.0.0.1".into(),
            port,
            String::new(),
            "secret".into(),
            true,
            None,
            None,
        )
        .await
        .unwrap();
        // Server uses native LE BGRA: red = [0, 0, 255, 0], green = [0, 255, 0, 0].
        commands
            .send(raw_frame(0, 2, &[0, 0, 255, 0, 0, 255, 0, 0]))
            .unwrap();
        let first = next_frame(id, 0, &[255, 0, 0, 255, 0, 255, 0, 255]).await;
        assert_eq!((first.width, first.height), (2, 1));
        // Blue in LE BGRA = [255, 0, 0, 0].
        commands.send(raw_frame(1, 1, &[255, 0, 0, 0])).unwrap();
        let patch = next_frame(id, first.sequence, &[255, 0, 0, 255, 0, 0, 255, 255]).await;
        assert_eq!(patch.bitmap_width, 2);
        assert!(patch.tiles.is_empty()); // The single dirty tile covers the whole desktop.
        input(id, 0, 0xff51, 0, 0, 0, String::new()).await.unwrap();
        input(id, 0, 0xff51, 1, 0, 0, String::new()).await.unwrap();
        input(id, 1, 0, 0x9000, 1, 0, String::new()).await.unwrap();
        input(id, 1, 120, 0x0300, 1, 0, String::new())
            .await
            .unwrap();
        let mut received = Vec::new();
        while received.len() < 5 {
            let event = tokio::time::timeout(Duration::from_secs(1), events.recv())
                .await
                .unwrap()
                .unwrap();
            if event[0] != 3 {
                received.push(event);
            }
        }
        assert_eq!(received[0], [4, 1, 0, 0, 0, 0, 0xff, 0x51]);
        assert_eq!(received[1], [4, 0, 0, 0, 0, 0, 0xff, 0x51]);
        assert_eq!(received[2], [5, 1, 0, 1, 0, 0]);
        assert_eq!(received[3][1], 17); // Scroll down while left button remains held.
        assert_eq!(received[4][1], 1);
        probe(id).await.unwrap();
        disconnect(id).await;
        disconnect(id).await; // Idempotent.
        assert!(probe(id).await.is_err());
        assert!(!SESSIONS.lock().await.contains_key(&id));
        drop(commands);
        tokio::time::timeout(Duration::from_secs(2), worker)
            .await
            .unwrap()
            .unwrap();
    }
}

#[tokio::test]
async fn qemu_audio_only_starts_after_ack_and_stops_on_the_wire_without_reconnecting() {
    for initially_on in [false, true] {
        let (port, commands, mut events, worker) = server(8, false).await;
        let id = connect(
            "127.0.0.1".into(),
            port,
            String::new(),
            String::new(),
            initially_on,
            None,
            None,
        )
        .await
        .unwrap();
        let session = get(id).await.unwrap();
        assert_eq!(&next_rfb_message(&mut events).await[..2], &[3, 0]);
        // A standard RFB peer that never acknowledges audio sees no QEMU command.
        set_audio_playback(id, !initially_on).await.unwrap();
        set_audio_playback(id, initially_on).await.unwrap();
        let fence = vec![248, 0, 0, 0, 128, 0, 0, 1, 1, 42];
        commands.send(fence.clone()).unwrap();
        assert_eq!(
            next_rfb_message(&mut events).await,
            [248, 0, 0, 0, 0, 0, 0, 1, 1, 42]
        );
        let ack = encoded_frame(-259, 0, 2, &[]);
        commands.send(ack.clone()).unwrap();
        if !initially_on {
            commands.send(fence.clone()).unwrap();
            assert_eq!(next_rfb_message(&mut events).await[0], 248);
            assert!(!session.audio.output_started());
            set_audio_playback(id, true).await.unwrap();
        }
        for generation in 0..2 {
            // SetFormat S16 stereo 48000 Hz, followed by Enable.
            assert_eq!(
                next_rfb_message(&mut events).await,
                [255, 1, 0, 2, 3, 2, 0, 0, 187, 128]
            );
            assert_eq!(next_rfb_message(&mut events).await, [255, 1, 0, 0]);
            let captured = session.audio.record_pcm();
            set_audio_playback(id, true).await.unwrap();
            commands.send(ack.clone()).unwrap();
            let mut audio = vec![255, 1, 0, 1];
            // More blocks than the entire frame event queue. No viewer is polling.
            let block = [255, 1, 0, 2, 0, 0, 0, 4, generation, 2, 3, 4];
            audio.extend(block.repeat(16));
            commands.send(audio).unwrap();
            commands.send(fence.clone()).unwrap();
            assert_eq!(next_rfb_message(&mut events).await[0], 248);
            assert_eq!(captured(), vec![vec![generation, 2, 3, 4]; 16]);
            set_audio_playback(id, false).await.unwrap();
            set_audio_playback(id, false).await.unwrap();
            assert_eq!(next_rfb_message(&mut events).await, [255, 1, 0, 1]);
            // A packet already in flight and an RFB Bell must stay silent.
            commands.send(block.to_vec()).unwrap();
            commands.send(vec![2, 255, 1, 0, 0]).unwrap();
            commands.send(fence.clone()).unwrap();
            assert_eq!(next_rfb_message(&mut events).await[0], 248);
            assert!(captured().is_empty());
            assert!(!session.audio.output_started());
            if generation == 0 {
                set_audio_playback(id, true).await.unwrap();
            }
        }
        commands
            .send(raw_frame(0, 2, &[0, 0, 255, 0, 0, 255, 0, 0]))
            .unwrap();
        next_frame(id, 0, &[255, 0, 0, 255, 0, 255, 0, 255]).await;
        disconnect(id).await;
        assert!(set_audio_playback(id, true).await.is_err());
        drop(commands);
        worker.await.unwrap();
    }
}

#[tokio::test]
async fn legacy_frame_polls_only_request_updates_on_demand() {
    let (port, commands, mut events, worker) = server(8, false).await;
    let id = connect(
        "127.0.0.1".into(),
        port,
        String::new(),
        String::new(),
        true,
        None,
        None,
    )
    .await
    .unwrap();
    let request = tokio::time::timeout(Duration::from_secs(1), events.recv())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&request[..2], &[3, 0]);
    commands
        .send(raw_frame(0, 2, &[0, 0, 255, 0, 0, 255, 0, 0]))
        .unwrap();
    let first = next_frame(id, 0, &[255, 0, 0, 255, 0, 255, 0, 255]).await;
    assert!(
        tokio::time::timeout(Duration::from_millis(100), events.recv())
            .await
            .is_err()
    );
    let next = tokio::spawn(frame(id, first.sequence));
    let request = tokio::time::timeout(Duration::from_secs(1), events.recv())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&request[..2], &[3, 1]);
    commands.send(raw_frame(1, 1, &[255, 0, 0, 0])).unwrap();
    let update = next.await.unwrap().unwrap().unwrap();
    assert_eq!(update.rgba, [255, 0, 0, 255, 0, 0, 255, 255]);
    disconnect(id).await;
    drop(commands);
    worker.await.unwrap();
}

#[tokio::test]
async fn raw_copyrect_and_persistent_zrle_share_the_same_framebuffer() {
    let (port, commands, mut events, worker) = server(8, false).await;
    let id = connect(
        "127.0.0.1".into(),
        port,
        String::new(),
        String::new(),
        true,
        None,
        None,
    )
    .await
    .unwrap();
    assert_eq!(&next_rfb_message(&mut events).await[..2], &[3, 0]);
    commands
        .send(raw_frame(0, 2, &[0, 0, 255, 0, 0, 255, 0, 0]))
        .unwrap();
    let first = next_frame(id, 0, &[255, 0, 0, 255, 0, 255, 0, 255]).await;

    // Two Z_SYNC_FLUSH chunks from one zlib stream. Each uses the same
    // red/blue BGR palette with opposite packed indices (0x80, then 0x40).
    let blue_red = [
        0, 0, 0, 16, 120, 156, 98, 98, 96, 248, 255, 159, 129, 161, 1, 0, 0, 0, 255, 255,
    ];
    let red_blue = [0, 0, 0, 10, 98, 130, 208, 14, 0, 0, 0, 0, 255, 255];
    let mut sequence = first.sequence;
    for (message, expected) in [
        (
            encoded_frame(1, 1, 1, &[0, 0, 0, 0]),
            [255, 0, 0, 255, 255, 0, 0, 255],
        ),
        (
            encoded_frame(16, 0, 2, &blue_red),
            [0, 0, 255, 255, 255, 0, 0, 255],
        ),
        (
            encoded_frame(1, 1, 1, &[0, 0, 0, 0]),
            [0, 0, 255, 255, 0, 0, 255, 255],
        ),
        (
            encoded_frame(16, 0, 2, &red_blue),
            [255, 0, 0, 255, 0, 0, 255, 255],
        ),
    ] {
        let pending = tokio::spawn(frame(id, sequence));
        assert_eq!(&next_rfb_message(&mut events).await[..2], &[3, 1]);
        commands.send(message).unwrap();
        let update = pending.await.unwrap().unwrap().unwrap();
        assert_ne!(update.sequence, sequence);
        assert_eq!(update.rgba, expected);
        sequence = update.sequence;
    }
    disconnect(id).await;
    drop(commands);
    worker.await.unwrap();
}

#[test]
fn visible_pull_absorbs_timer_slip_without_catching_up_after_a_stall() {
    let start = Instant::now();
    let mut refresh = RefreshPipeline::new(start);
    let late = Duration::from_millis(3);
    // The frame can have been delivered while waiting for the next request.
    for frame in 1..=120 {
        refresh.unconsumed = frame % 2;
        let wake = refresh.next_refresh_at + late;
        refresh.next_refresh_at = refresh.pace_pull(wake, QualityTier::High, false);
        assert_eq!(
            refresh.next_refresh_at,
            start + FRAME_INTERVAL * u32::from(frame)
        );
    }
    let stalled = refresh.next_refresh_at + FRAME_INTERVAL;
    assert_eq!(
        refresh.pace_pull(stalled, QualityTier::High, false),
        stalled + FRAME_INTERVAL
    );
    let wake = refresh.next_refresh_at + late;
    for tier in [QualityTier::Balanced, QualityTier::Low] {
        assert_eq!(
            refresh.pace_pull(wake, tier, false),
            wake + vnc_frame_interval(tier)
        );
    }
    refresh.unconsumed = 2;
    assert_eq!(
        refresh.pace_pull(wake, QualityTier::High, false),
        wake + FRAME_INTERVAL
    );
}

#[test]
fn observing_a_hidden_tab_clears_input_even_when_another_event_woke_the_loop() {
    let start = Instant::now();
    let (sender, mut receiver) = watch::channel(Some(true));
    let mut refresh = RefreshPipeline::new(start);
    assert_eq!(refresh.observe_viewer(&mut receiver), Some(true));
    sender.send_replace(Some(false));
    // The input branch completed before changed() was polled.
    refresh.input_until = Some(start + FRAME_INTERVAL * 2);
    refresh.input_refresh_at = Some(start + FRAME_INTERVAL / 2);
    refresh.activity.total = 1;
    refresh.activity.slow = 1;
    assert_eq!(refresh.observe_viewer(&mut receiver), Some(false));
    assert!(!receiver.has_changed().unwrap());
    sender.send_replace(Some(true));
    assert_eq!(refresh.observe_viewer(&mut receiver), Some(true));
    assert!(refresh.input_until.is_none());
    assert!(refresh.input_refresh_at.is_none());
    assert!(!refresh.activity.roll());
}

#[test]
fn recent_input_advances_only_consumed_high_quality_pulls_with_pixels() {
    let start = Instant::now();
    let pixels = ::vnc::FrameStats {
        pixel_rects: 1,
        ..Default::default()
    };
    let mut refresh = RefreshPipeline::new(start);
    let regular = start + FRAME_INTERVAL;
    refresh.input_until = Some(start + FRAME_INTERVAL * 2);
    refresh.next_refresh_at = regular;
    refresh.completed(pixels);
    refresh.delivered();
    refresh.pace_pull(start, QualityTier::High, false);
    assert_eq!(refresh.next_refresh_at, regular, "initial full request");
    refresh.pull = Pull::Incremental(start);
    assert!(refresh.refresh_deadline(true, false).is_none());
    refresh.mark_dirty();
    refresh.completed(pixels);
    refresh.pace_pull(start, QualityTier::High, false);
    assert_eq!(refresh.next_refresh_at, regular, "not consumed");
    refresh.delivered();
    for tier in [QualityTier::Low, QualityTier::Balanced] {
        refresh.pace_pull(start, tier, false);
        assert_eq!(refresh.next_refresh_at, regular);
    }
    refresh.pace_pull(start, QualityTier::High, false);
    assert_eq!(refresh.next_refresh_at, start + FRAME_INTERVAL / 2);
    refresh.pace_pull(start, QualityTier::High, false);
    assert_eq!(refresh.next_refresh_at, start + FRAME_INTERVAL / 2);
    // Late timer wakeups do not accumulate on the 8 ms cadence.
    let late = start + Duration::from_millis(11);
    refresh.pull = Pull::Incremental(late);
    refresh.next_refresh_at = refresh.pace_pull(late, QualityTier::High, false);
    refresh.completed(pixels);
    refresh.pace_pull(late, QualityTier::High, false);
    assert_eq!(refresh.next_refresh_at, regular);
    refresh.pull = Pull::Incremental(regular);
    refresh.next_refresh_at = regular + FRAME_INTERVAL;
    refresh.completed(Default::default());
    refresh.pace_pull(regular, QualityTier::High, false);
    assert_eq!(
        refresh.next_refresh_at,
        regular + FRAME_INTERVAL,
        "empty reply"
    );
    let quiet = start + Duration::from_millis(40);
    refresh.pull = Pull::Incremental(quiet);
    refresh.next_refresh_at = quiet + FRAME_INTERVAL;
    refresh.completed(pixels);
    refresh.pace_pull(quiet, QualityTier::High, false);
    assert_eq!(
        refresh.next_refresh_at,
        quiet + FRAME_INTERVAL,
        "input expired"
    );
}

#[test]
fn payload_prefetch_reserves_two_slots_and_keeps_request_times_separate() {
    let sent = Instant::now();
    let mut pipeline = RefreshPipeline::new(sent);
    pipeline.has_base = true;
    assert!(pipeline.payload_deadline(QualityTier::High).is_none());
    pipeline.pull = Pull::Receiving { sent, next: None };
    let next = sent + FRAME_INTERVAL;
    pipeline.next_refresh_at = next;
    for tier in [QualityTier::Low, QualityTier::Balanced] {
        assert!(pipeline.payload_deadline(tier).is_none());
    }
    for push in [
        PushUpdates::Ready,
        PushUpdates::Active,
        PushUpdates::Stopping(next),
        PushUpdates::UnconfirmedStop,
    ] {
        pipeline.push = push;
        assert!(pipeline.payload_deadline(QualityTier::High).is_none());
    }
    pipeline.push = PushUpdates::PullOnly;
    pipeline.need_full_refresh = true;
    assert!(pipeline.payload_deadline(QualityTier::High).is_none());
    pipeline.need_full_refresh = false;
    pipeline.unconsumed = 1;
    assert!(pipeline.payload_deadline(QualityTier::High).is_none());
    pipeline.unconsumed = 0;
    assert_eq!(pipeline.payload_deadline(QualityTier::High), Some(next));
    assert!(matches!(pipeline.request(next), X11Event::Refresh));
    assert_eq!(pipeline.pull.sent_at(), Some(sent));
    assert!(pipeline.payload_deadline(QualityTier::High).is_none());
    pipeline.mark_dirty();
    pipeline.completed(::vnc::FrameStats {
        pixel_rects: 1,
        ..Default::default()
    });
    assert_eq!(pipeline.pull.sent_at(), Some(next));
    assert!(pipeline.input_refresh_at.is_none());
    assert!(pipeline.refresh_deadline(true, false).is_none());
    pipeline.mark_dirty();
    pipeline.completed(Default::default());
    assert!(matches!(pipeline.pull, Pull::Idle));
    assert_eq!(pipeline.unconsumed, MAX_UNCONSUMED_UPDATES);
    assert!(pipeline.refresh_deadline(true, false).is_none());
}

#[test]
fn interactive_pull_only_recovers_two_missed_high_quality_intervals() {
    let start = Instant::now();
    let idle = start + Duration::from_secs(10);
    let mut refresh = RefreshPipeline::new(start);
    refresh.pull = Pull::Idle;
    refresh.unconsumed = 1;
    for next in [idle - FRAME_INTERVAL, idle, idle + FRAME_INTERVAL] {
        refresh.next_refresh_at = refresh.pace_pull(idle, QualityTier::High, true);
        assert_eq!(refresh.refresh_deadline(true, false), Some(next));
        assert_eq!(refresh.refresh_deadline(false, false), None);
        assert_eq!(refresh.refresh_deadline(true, true), None);
    }
    assert_eq!(
        refresh.pace_pull(idle, QualityTier::High, true),
        idle + FRAME_INTERVAL
    );
    assert_eq!(refresh.next_refresh_at, idle + FRAME_INTERVAL / 2);
    for (tier, small, pending) in [
        (QualityTier::High, false, 1),
        (QualityTier::High, true, 0),
        (QualityTier::High, true, 2),
        (QualityTier::Balanced, true, 1),
        (QualityTier::Low, true, 1),
    ] {
        refresh.next_refresh_at = start;
        refresh.unconsumed = pending;
        refresh.next_refresh_at = refresh.pace_pull(idle, tier, small);
        assert_eq!(refresh.next_refresh_at, idle + vnc_frame_interval(tier));
    }
    assert_eq!(
        refresh.refresh_deadline(true, false),
        Some(idle + Duration::from_millis(50))
    );
    refresh.pull = Pull::Incremental(idle);
    assert_eq!(refresh.refresh_deadline(true, false), None);
}

#[tokio::test]
async fn visible_stream_prefetches_two_updates_and_coalesces_damage_when_paused() {
    use crate::desktop_frame_stream as stream;

    let (port, commands, mut events, worker) = server(8, false).await;
    let id = connect(
        "127.0.0.1".into(),
        port,
        String::new(),
        String::new(),
        true,
        None,
        None,
    )
    .await
    .unwrap();
    let token = stream::open(id);
    let viewer = stream::FrameStream::start(id, token).unwrap();
    stream::consume(id, token, 0);
    assert_eq!(&next_rfb_message(&mut events).await[..2], &[3, 0]);
    commands
        .send(raw_frame(0, 2, &[0, 0, 255, 0, 0, 255, 0, 0]))
        .unwrap();
    let first = next_frame(id, 0, &[255, 0, 0, 255, 0, 255, 0, 255]).await;
    assert!(viewer.delivered(first.sequence));

    // A zero-rectangle RFB update ends the in-flight request without taking
    // a prefetch slot. More than two such replies must not stall the stream.
    assert_eq!(&next_rfb_message(&mut events).await[..2], &[3, 1]);
    let started = Instant::now();
    for _ in 0..4 {
        commands.send(vec![0, 0, 0, 0]).unwrap();
        assert_eq!(&next_rfb_message(&mut events).await[..2], &[3, 1]);
    }
    // Allow one timer to have elapsed already and one interval of jitter.
    assert!(started.elapsed() >= FRAME_INTERVAL * 2);

    // No new viewer credit yet. The RFB pipeline can pull two pixel updates.
    commands.send(raw_frame(0, 1, &[255, 0, 0, 0])).unwrap();
    assert_eq!(&next_rfb_message(&mut events).await[..2], &[3, 1]);
    commands.send(raw_frame(1, 1, &[255, 255, 255, 0])).unwrap();
    assert!(
        tokio::time::timeout(Duration::from_millis(100), events.recv())
            .await
            .is_err()
    );

    stream::consume(id, token, first.sequence);
    let coalesced = next_frame(id, first.sequence, &[0, 0, 255, 255, 255, 255, 255, 255]).await;
    assert!(viewer.delivered(coalesced.sequence));
    assert_eq!(&next_rfb_message(&mut events).await[..2], &[3, 1]);
    stream::set_visible(id, token, false);
    // One in-flight response is allowed to finish, with no new request.
    commands.send(raw_frame(0, 1, &[0, 255, 255, 0])).unwrap();
    assert!(
        tokio::time::timeout(Duration::from_millis(100), events.recv())
            .await
            .is_err()
    );
    stream::consume(id, token, coalesced.sequence);
    stream::set_visible(id, token, true);
    let resumed = next_frame(
        id,
        coalesced.sequence,
        &[255, 255, 0, 255, 255, 255, 255, 255],
    )
    .await;
    assert!(viewer.delivered(resumed.sequence));
    assert_eq!(&next_rfb_message(&mut events).await[..2], &[3, 1]);
    stream::stop(id, Some(token));
    disconnect(id).await;
    drop(commands);
    worker.await.unwrap();
}

#[tokio::test]
async fn payload_can_overlap_one_pull_but_both_must_finish_before_rgb565() {
    use crate::desktop_frame_stream as stream;

    let (port, commands, mut events, worker) = server(8, false).await;
    let id = connect(
        "127.0.0.1".into(),
        port,
        String::new(),
        String::new(),
        true,
        None,
        None,
    )
    .await
    .unwrap();
    let token = stream::open(id);
    stream::consume(id, token, 0);
    let header = |encoding| {
        let mut bytes = encoded_frame(encoding, 0, 128, &[]);
        bytes[10..12].copy_from_slice(&128_u16.to_be_bytes());
        bytes
    };
    assert_eq!(&next_rfb_message(&mut events).await[..2], &[3, 0]);
    commands.send(header(-223)).unwrap(); // DesktopSize
    assert_eq!(&next_rfb_message(&mut events).await[..2], &[3, 0]);
    commands.send(header(0)).unwrap();
    commands.send([0, 0, 255, 0].repeat(128 * 128)).unwrap();
    let first = next_frame(id, 0, &[255, 0, 0, 255]).await;
    assert_eq!(&next_rfb_message(&mut events).await[..2], &[3, 1]);

    let pending = tokio::spawn(frame(id, first.sequence));
    commands.send(header(0)).unwrap();
    // The server has not sent any pixels yet.
    assert_eq!(&next_rfb_message(&mut events).await[..2], &[3, 1]);
    assert!(!pending.is_finished());
    set_quality_mode(id, QUALITY_MODE_LOW).await.unwrap();
    commands.send([0, 255, 0, 0].repeat(128 * 128)).unwrap();
    let second = pending.await.unwrap().unwrap().unwrap();
    assert_eq!(&second.rgba[..4], &[0, 255, 0, 255]);
    assert!(
        tokio::time::timeout(Duration::from_millis(60), events.recv())
            .await
            .is_err()
    );
    commands.send(raw_frame(0, 1, &[255, 0, 0, 0])).unwrap();
    let format = next_rfb_message(&mut events).await;
    assert_eq!((format[0], format[4]), (0, 16));
    assert_eq!(next_rfb_message(&mut events).await[0], 2);
    assert_eq!(&next_rfb_message(&mut events).await[..2], &[3, 0]);
    commands.send(header(0)).unwrap();
    commands.send([0xff, 0xff].repeat(128 * 128)).unwrap();
    let _ = next_frame(id, second.sequence, &[255; 4]).await;
    stream::stop(id, Some(token));
    disconnect(id).await;
    drop(commands);
    worker.await.unwrap();
}

#[tokio::test]
async fn prefetched_update_finishes_before_a_pixel_format_change() {
    use crate::desktop_frame_stream as stream;
    let (port, commands, mut events, worker) = server(8, false).await;
    let id = connect(
        "127.0.0.1".into(),
        port,
        String::new(),
        String::new(),
        true,
        None,
        None,
    )
    .await
    .unwrap();
    let token = stream::open(id);
    stream::consume(id, token, 0);
    assert_eq!(&next_rfb_message(&mut events).await[..2], &[3, 0]);
    commands
        .send(raw_frame(0, 2, &[0, 0, 255, 0, 0, 255, 0, 0]))
        .unwrap();
    let first = next_frame(id, 0, &[255, 0, 0, 255, 0, 255, 0, 255]).await;
    assert_eq!(&next_rfb_message(&mut events).await[..2], &[3, 1]);
    set_quality_mode(id, QUALITY_MODE_LOW).await.unwrap();
    assert!(
        tokio::time::timeout(Duration::from_millis(100), events.recv())
            .await
            .is_err()
    );
    commands.send(raw_frame(1, 1, &[255, 0, 0, 0])).unwrap();
    let format = next_rfb_message(&mut events).await;
    assert_eq!((format[0], format[4]), (0, 16));
    assert_eq!(next_rfb_message(&mut events).await[0], 2);
    let request = next_rfb_message(&mut events).await;
    assert_eq!(&request[..2], &[3, 0]);
    commands
        .send(raw_frame(0, 2, &[0x1f, 0, 0xff, 0xff]))
        .unwrap();
    let _ = next_frame(id, first.sequence, &[0, 0, 255, 255, 255, 255, 255, 255]).await;
    stream::stop(id, Some(token));
    disconnect(id).await;
    drop(commands);
    worker.await.unwrap();
}

#[tokio::test]
async fn continuous_updates_stop_on_backpressure_hide_and_before_rgb565() {
    use crate::desktop_frame_stream as stream;
    let (port, commands, mut events, worker) = server(8, false).await;
    let id = connect(
        "127.0.0.1".into(),
        port,
        String::new(),
        String::new(),
        true,
        None,
        None,
    )
    .await
    .unwrap();
    let token = stream::open(id);
    let viewer = stream::FrameStream::start(id, token).unwrap();
    stream::consume(id, token, 0);
    assert_eq!(&next_rfb_message(&mut events).await[..2], &[3, 0]);

    // Fence request with BlockBefore, BlockAfter and SyncNext. Only acknowledge
    // flags the event consumer implements, echoing the server's payload.
    commands
        .send(vec![248, 0, 0, 0, 0x80, 0, 0, 7, 2, 5, 6])
        .unwrap();
    assert_eq!(
        next_rfb_message(&mut events).await,
        [248, 0, 0, 0, 0, 0, 0, 1, 2, 5, 6]
    );
    commands.send(vec![150]).unwrap(); // Negotiation, not a frame.
    commands
        .send(raw_frame(0, 2, &[0, 0, 255, 0, 0, 255, 0, 0]))
        .unwrap();
    let first = next_frame(id, 0, &[255, 0, 0, 255, 0, 255, 0, 255]).await;
    assert!(viewer.delivered(first.sequence));
    let enable = [150, 1, 0, 0, 0, 0, 0, 2, 0, 1];
    let disable = [150, 0, 0, 0, 0, 0, 0, 2, 0, 1];
    assert_eq!(next_rfb_message(&mut events).await, enable);

    commands.send(raw_frame(0, 1, &[255, 0, 0, 0])).unwrap();
    commands.send(raw_frame(1, 1, &[255, 255, 255, 0])).unwrap();
    assert_eq!(next_rfb_message(&mut events).await, disable);
    commands.send(vec![150]).unwrap();
    stream::consume(id, token, first.sequence);
    let combined = next_frame(id, first.sequence, &[0, 0, 255, 255, 255, 255, 255, 255]).await;
    assert!(viewer.delivered(combined.sequence));
    assert_eq!(next_rfb_message(&mut events).await, enable);

    stream::set_visible(id, token, false);
    assert_eq!(next_rfb_message(&mut events).await, disable);
    commands.send(vec![150]).unwrap();
    assert!(
        tokio::time::timeout(Duration::from_millis(100), events.recv())
            .await
            .is_err()
    );
    stream::consume(id, token, combined.sequence);
    stream::set_visible(id, token, true);
    assert_eq!(next_rfb_message(&mut events).await, enable);

    set_quality_mode(id, QUALITY_MODE_LOW).await.unwrap();
    assert_eq!(next_rfb_message(&mut events).await, disable);
    // An old-format tile can arrive after disable was sent. Format changes
    // require the ordered EndOfContinuousUpdates message.
    commands.send(raw_frame(1, 1, &[0, 0, 255, 0])).unwrap();
    assert!(
        tokio::time::timeout(Duration::from_millis(100), events.recv())
            .await
            .is_err()
    );
    commands.send(vec![150]).unwrap();
    let format = next_rfb_message(&mut events).await;
    assert_eq!((format[0], format[4]), (0, 16));
    assert_eq!(next_rfb_message(&mut events).await[0], 2);
    assert_eq!(&next_rfb_message(&mut events).await[..2], &[3, 0]);
    commands
        .send(raw_frame(0, 2, &[0x00, 0xf8, 0xe0, 0x07]))
        .unwrap();
    let low = next_frame(id, combined.sequence, &[255, 0, 0, 255, 0, 255, 0, 255]).await;
    assert!(low.sequence > combined.sequence);
    stream::stop(id, Some(token));
    disconnect(id).await;
    drop(commands);
    worker.await.unwrap();
}

#[tokio::test]
async fn negotiated_hextile_zlib_and_tight_render_and_accept_live_quality_hints() {
    let (port, commands, mut events, worker) = server(8, false).await;
    let id = connect(
        "127.0.0.1".into(),
        port,
        String::new(),
        String::new(),
        true,
        None,
        None,
    )
    .await
    .unwrap();
    assert_eq!(&next_rfb_message(&mut events).await[..2], &[3, 0]);
    commands
        .send(encoded_frame(5, 0, 2, &[2, 0, 0, 255, 0]))
        .unwrap();
    let first = next_frame(id, 0, &[255, 0, 0, 255, 255, 0, 0, 255]).await;

    let next = tokio::spawn(frame(id, first.sequence));
    assert_eq!(&next_rfb_message(&mut events).await[..2], &[3, 1]);
    // zlib.compressobj(1): one green BGRA pixel, then Z_SYNC_FLUSH.
    let zlib = [0, 0, 0, 12, 120, 1, 98, 248, 207, 192, 0, 0, 0, 0, 255, 255];
    commands.send(encoded_frame(6, 0, 1, &zlib)).unwrap();
    let second = next.await.unwrap().unwrap().unwrap();
    assert_eq!(second.rgba, [0, 255, 0, 255, 255, 0, 0, 255]);

    let next = tokio::spawn(frame(id, second.sequence));
    assert_eq!(&next_rfb_message(&mut events).await[..2], &[3, 1]);
    commands
        .send(encoded_frame(7, 1, 1, &[0x80, 0, 0, 255]))
        .unwrap();
    let third = next.await.unwrap().unwrap().unwrap();
    assert_eq!(third.rgba, [0, 255, 0, 255, 0, 0, 255, 255]);

    set_quality_mode(id, crate::desktop_network::QUALITY_MODE_BALANCED)
        .await
        .unwrap();
    let hints = next_rfb_message(&mut events).await;
    assert_eq!(hints[0], 2);
    let (encodings, _) = hints[4..].as_chunks::<4>();
    assert!(encodings.contains(&(-26_i32).to_be_bytes()));
    assert!(
        tokio::time::timeout(Duration::from_millis(100), events.recv())
            .await
            .is_err()
    );
    disconnect(id).await;
    drop(commands);
    worker.await.unwrap();
}

#[tokio::test]
async fn unsupported_authentication_and_untrusted_server_strings_are_sanitized() {
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let worker = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        stream.write_all(b"RFB 003.008\n").await.unwrap();
        let mut version = [0; 12];
        stream.read_exact(&mut version).await.unwrap();
        stream.write_all(&[1, 19]).await.unwrap(); // VeNCrypt isn't implemented.
    });
    let error = connect(
        "127.0.0.1".into(),
        port,
        String::new(),
        "private-password".into(),
        true,
        None,
        None,
    )
    .await
    .unwrap_err();
    assert!(!error.to_string().contains("private-password"));
    assert!(error.to_string().contains("认证"));
    worker.await.unwrap();
}

#[test]
fn framebuffer_handles_overlapping_copy_resync_and_rejects_invalid_rectangles() {
    let mut image = Framebuffer::default();
    image.resize(3, 1).unwrap();
    image
        .blit(
            Rect {
                x: 0,
                y: 0,
                width: 3,
                height: 1,
            },
            &[1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0],
        )
        .unwrap();
    let first = image.frame(0).unwrap();
    image
        .apply(VncEvent::Copy(
            Rect {
                x: 1,
                y: 0,
                width: 2,
                height: 1,
            },
            Rect {
                x: 0,
                y: 0,
                width: 2,
                height: 1,
            },
        ))
        .unwrap();
    assert_eq!(
        image.frame(first.sequence).unwrap().rgba,
        [1, 0, 0, 255, 1, 0, 0, 255, 2, 0, 0, 255]
    );
    let full = image.frame(0).unwrap();
    assert_eq!(full.rgba, [1, 0, 0, 255, 1, 0, 0, 255, 2, 0, 0, 255]);
    assert!(image
        .blit(
            Rect {
                x: 3,
                y: 0,
                width: 1,
                height: 1
            },
            &[0; 4]
        )
        .is_err());
    assert!(image.resize(8192, 8192).is_err());
}

#[test]
fn copy_rect_uses_the_original_rows_for_full_and_partial_scrolls() {
    for (sx, sy, dx, dy, width) in [
        (0, 0, 0, 1, 7),
        (0, 1, 0, 0, 7),
        (0, 0, 2, 1, 5),
        (2, 1, 0, 0, 5),
    ] {
        let mut image = Framebuffer::default();
        image.resize(7, 5).unwrap();
        let full = Rect {
            x: 0,
            y: 0,
            width: 7,
            height: 5,
        };
        let source: Vec<_> = (0..35u8).flat_map(|i| [i, i + 10, i + 20, 0]).collect();
        image.blit(full, &source).unwrap();
        let original = image.pixels.clone();
        let mut expected = (*original).clone();
        let rect = |x, y| Rect {
            x,
            y,
            width,
            height: 4,
        };
        image.copy(rect(dx, dy), rect(sx, sy)).unwrap();
        for row in 0..4 {
            let from = usize::from((sy + row) * 7 + sx) * 4;
            let to = usize::from((dy + row) * 7 + dx) * 4;
            let len = usize::from(width) * 4;
            expected[to..to + len].copy_from_slice(&original[from..from + len]);
        }
        assert_eq!(image.pixels.as_ref(), &expected);
    }
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn scrolling_matches_an_immutable_source_for_every_row_origin_and_overlap() {
    const W: u16 = 5;
    let mut image = Framebuffer {
        used_texture: true,
        ..Default::default()
    };
    for h in 1..=13 {
        image.resize(W, h).unwrap();
        let screen = Rect {
            x: 0,
            y: 0,
            width: W,
            height: h,
        };
        let pixels: Vec<_> = (0..W * h).flat_map(|n| [n as u8, 2, 13, 255]).collect();
        for first in 0..h {
            for height in 1..=h {
                for sy in 0..=h - height {
                    for dy in 0..=h - height {
                        let mut expected = pixels.clone();
                        let start = usize::from(sy * W) * 4;
                        let len = usize::from(height * W) * 4;
                        let dest = usize::from(dy * W) * 4;
                        expected[dest..dest + len].copy_from_slice(&pixels[start..start + len]);
                        image.first_row = first;
                        image.blit(screen, &pixels).unwrap();
                        image
                            .copy(
                                Rect {
                                    y: dy,
                                    height,
                                    ..screen
                                },
                                Rect {
                                    y: sy,
                                    height,
                                    ..screen
                                },
                            )
                            .unwrap();
                        let origin = if height > h / 2 {
                            (first + h + sy - dy) % h
                        } else {
                            first
                        };
                        assert_eq!(image.first_row, origin);
                        assert_eq!(
                            image.frame(0).unwrap().rgba,
                            expected,
                            "{h} {first} {height} {sy} {dy}"
                        );
                        assert_eq!(image.first_row, 0);
                    }
                }
            }
        }
    }
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn wrapped_rows_survive_partial_copies_format_switches_detach_and_resize() {
    let mut linear = Framebuffer::default();
    let mut native = Framebuffer {
        used_texture: true,
        ..Default::default()
    };
    let rect = |x, y, width, height| Rect {
        x,
        y,
        width,
        height,
    };
    for image in [&mut linear, &mut native] {
        image.resize(9, 11).unwrap();
        let pixels: Vec<_> = (0..99u8).flat_map(|v| [v, v + 1, 6, 0]).collect();
        image.blit(rect(0, 0, 9, 11), &pixels).unwrap();
        image.encoder.snapshot_source(9, 11, 0);
        image.copy(rect(0, 0, 9, 7), rect(0, 4, 9, 7)).unwrap();
        image.fill(rect(4, 6, 3, 4), [57, 43, 109, 0]).unwrap();
        image.copy(rect(2, 4, 7, 7), rect(1, 2, 7, 7)).unwrap();
        image.copy(rect(0, 3, 6, 7), rect(2, 4, 6, 7)).unwrap();
        image.pixel_format = WirePixelFormat::Rgb565Le;
        image.blit(rect(5, 6, 3, 3), &[0, 248].repeat(9)).unwrap();
        image.pixel_format = WirePixelFormat::TrueColor16 {
            big_endian: true,
            r_max: 31,
            g_max: 31,
            b_max: 31,
            r_shift: 10,
            g_shift: 5,
            b_shift: 0,
        };
        image.blit(rect(0, 5, 2, 4), &[3, 224].repeat(8)).unwrap();
        image.encoder.snapshot_source(9, 11, 1);
        image.blit(rect(8, 7, 1, 1), &[124, 0]).unwrap();
    }
    assert_eq!(native.first_row, 4);
    let old = Arc::clone(&native.pixels);
    let mut request = FrameRequest {
        after: 2,
        texture_session: None,
        #[cfg(any(windows, target_os = "macos"))]
        native_bgra: false,
        destination: None,
        reply: oneshot::channel().0,
    };
    let frame = native
        .frame_for_request(&mut request, false, &mut ImageLease::default())
        .frame;
    assert_eq!(frame.rgba, linear.frame(0).unwrap().rgba);
    assert!(frame.tiles.is_empty() && !native.used_texture && native.first_row == 0);
    assert!(!Arc::ptr_eq(&native.pixels, &old));
    native.used_texture = true;
    native.copy(rect(0, 1, 9, 10), rect(0, 0, 9, 10)).unwrap();
    assert_eq!(native.first_row, 10);
    native.resize(4, 3).unwrap();
    assert_eq!(native.first_row, 0);
    assert_eq!(native.frame(0).unwrap().rgba, [0, 0, 0, 255].repeat(12));
}

#[test]
fn true_color_blit_preserves_neighbors_and_ignores_padding_in_all_byte_orders() {
    let rect = Rect {
        x: 1,
        y: 1,
        width: 37,
        height: 3,
    };
    let source: Vec<u8> = (0..37 * 3 * 4 + 1).map(|i| (i * 73 + 17) as u8).collect();
    let pixels = &source[1..];
    let (source_pixels, remainder) = pixels.as_chunks::<4>();
    assert!(remainder.is_empty());
    for r in 0..4 {
        for g in 0..4 {
            for b in 0..4 {
                if r == g || r == b || g == b {
                    continue;
                }
                let order = PixelOrder {
                    r,
                    g,
                    b,
                    a: 6 - r - g - b,
                };
                let mut image = Framebuffer {
                    pixel_format: WirePixelFormat::TrueColor32(order),
                    ..Default::default()
                };
                image.resize(41, 5).unwrap();
                let mut native = (*image.pixels).clone();
                let mut rgba = native.clone();
                for (i, src) in source_pixels.iter().enumerate() {
                    let offset = ((i / 37 + 1) * 41 + i % 37 + 1) * 4;
                    native[offset..offset + 4]
                        .copy_from_slice(&framebuffer_pixel(src[r], src[g], src[b]));
                    rgba[offset..offset + 4].copy_from_slice(&[src[r], src[g], src[b], 255]);
                }
                image.blit(rect, pixels).unwrap();
                assert_eq!(*image.pixels, native, "{order:?}");
                assert_eq!(image.frame(0).unwrap().rgba, rgba, "{order:?}");
                let lease = Arc::clone(&image.pixels);
                let color = [2, 43, 89, 137];
                image.apply(VncEvent::Fill(rect, color)).unwrap();
                assert_eq!(*lease, native);
                let filled = Arc::clone(&image.pixels);
                image.blit(rect, pixels).unwrap();
                image.blit(rect, &color.repeat(37 * 3)).unwrap();
                assert_eq!(image.pixels, filled, "{order:?}");
            }
        }
    }
}

#[test]
fn only_join_touching_same_color_rectangles_without_crossing_frame_or_copy_events() {
    let fill = |x, y, width, color| {
        VncEvent::Fill(
            Rect {
                x,
                y,
                width,
                height: 2,
            },
            [color; 4],
        )
    };
    let mut first = fill(1, 2, 3, 7);
    assert!(!join_fills(&mut first, &fill(5, 2, 1, 7)));
    assert!(!join_fills(&mut first, &fill(4, 2, 1, 8)));
    assert!(!join_fills(&mut first, &fill(4, 3, 1, 7)));
    assert!(join_fills(&mut first, &fill(4, 2, 2, 7)));
    assert!(!join_fills(&mut first, &fill(1, 4, 4, 7)));
    assert!(join_fills(&mut first, &fill(1, 4, 5, 7)));
    let VncEvent::Fill(r, _) = first else {
        panic!()
    };
    assert_eq!((r.x, r.y, r.width, r.height), (1, 2, 5, 4));
    assert!(!join_fills(&mut first, &VncEvent::Copy(r, r)));
    assert!(!join_fills(
        &mut first,
        &VncEvent::FrameComplete(Default::default())
    ));
}

#[test]
fn invalid_solid_rectangles_leave_the_frame_intact() {
    let mut image = Framebuffer::default();
    image.resize(5, 3).unwrap();
    let first = image.frame(0).unwrap();
    let rect = Rect {
        x: 1,
        y: 2,
        width: 4,
        height: 1,
    };
    assert!(image.fill(Rect { x: 2, ..rect }, [1; 4]).is_err());
    assert!(image.fill(Rect { height: 0, ..rect }, [1; 4]).is_err());
    image.pixel_format = WirePixelFormat::Rgb565Le;
    assert!(image.fill(rect, [1; 4]).is_err());
    assert!(!image.ready(first.sequence));
    assert_eq!(image.frame(0).unwrap().rgba, first.rgba);
}

#[test]
fn sparse_vnc_rectangles_pack_their_tiles_without_reuploading_the_desktop() {
    let mut image = Framebuffer::default();
    image.resize(512, 256).unwrap();
    let first = image.frame(0).unwrap();
    image
        .blit(
            Rect {
                x: 3,
                y: 2,
                width: 1,
                height: 1,
            },
            &[255, 0, 0, 0],
        )
        .unwrap();
    image
        .blit(
            Rect {
                x: 500,
                y: 200,
                width: 1,
                height: 1,
            },
            &[0, 0, 255, 0],
        )
        .unwrap();
    let atlas = image.frame(first.sequence).unwrap();
    assert_eq!(
        atlas
            .tiles
            .iter()
            .map(|tile| (tile.x, tile.y))
            .collect::<Vec<_>>(),
        [(2, 1), (499, 199)]
    );
    assert!(atlas.rgba.len() <= 2 * 7 * 5 * 4);
    for (x, y, color) in [(3, 2, [255, 0, 0, 255]), (500, 200, [0, 0, 255, 255])] {
        let tile = atlas
            .tiles
            .iter()
            .find(|tile| x >= tile.x && x < tile.x + tile.width)
            .unwrap();
        let pixel = (usize::from(y - tile.y + tile.source_y) * usize::from(atlas.bitmap_width)
            + usize::from(x - tile.x + tile.source_x))
            * 4;
        assert_eq!(atlas.rgba[pixel..pixel + 4], color);
    }
}

fn fixed_be(value: &num_bigint::BigUint, len: usize) -> Vec<u8> {
    let bytes = value.to_bytes_be();
    let mut out = vec![0u8; len];
    out[len - bytes.len()..].copy_from_slice(&bytes);
    out
}

async fn perform_ard_server_exchange(stream: &mut TcpStream) -> (String, String) {
    use aes::cipher::{Array, BlockCipherDecrypt, KeyInit};
    use aes::Aes128;
    use num_bigint::BigUint;

    let key_len = 128usize;
    let generator: u16 = 5;
    let mut prime_bytes = vec![0u8; key_len];
    prime_bytes[0] = 0xD5;
    prime_bytes[key_len - 1] = 0xFD;
    let prime = BigUint::from_bytes_be(&prime_bytes);
    let server_priv = BigUint::from(0x0123_4567_89ab_cdef_u64);
    let server_pub = BigUint::from(generator).modpow(&server_priv, &prime);
    let server_pub_bytes = fixed_be(&server_pub, key_len);

    stream.write_u16(generator).await.unwrap();
    stream.write_u16(key_len as u16).await.unwrap();
    stream.write_all(&prime_bytes).await.unwrap();
    stream.write_all(&server_pub_bytes).await.unwrap();

    let mut ciphertext = [0u8; 128];
    stream.read_exact(&mut ciphertext).await.unwrap();
    let mut client_pub_bytes = vec![0u8; key_len];
    stream.read_exact(&mut client_pub_bytes).await.unwrap();

    let client_pub = BigUint::from_bytes_be(&client_pub_bytes);
    let shared = client_pub.modpow(&server_priv, &prime);
    let shared_bytes = fixed_be(&shared, key_len);
    let aes_key = md5::compute(&shared_bytes).0;
    let cipher = Aes128::new(&Array::from(aes_key));

    let mut plain = ciphertext;
    for chunk in plain.as_chunks_mut::<16>().0 {
        let mut block = Array::from(*chunk);
        cipher.decrypt_block(&mut block);
        chunk.copy_from_slice(&block);
    }

    let u_end = plain[..64].iter().position(|&b| b == 0).unwrap();
    let p_end = plain[64..128].iter().position(|&b| b == 0).unwrap();
    (
        String::from_utf8(plain[..u_end].to_vec()).unwrap(),
        String::from_utf8(plain[64..64 + p_end].to_vec()).unwrap(),
    )
}

#[tokio::test]
async fn macos_screen_sharing_rfb_3889_ard_auth_xrgb_and_option_key_remapping() {
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let (events_tx, mut events_rx) = mpsc::unbounded_channel::<Vec<u8>>();

    let worker = tokio::spawn(async move {
        // Attempt 1: empty username against ARD-only macOS server -> client disconnects before choosing.
        let (mut stream, _) = listener.accept().await.unwrap();
        stream.write_all(b"RFB 003.889\n").await.unwrap();
        let mut version = [0; 12];
        stream.read_exact(&mut version).await.unwrap();
        assert_eq!(&version, b"RFB 003.008\n");
        stream.write_all(&[4, 30, 33, 35, 36]).await.unwrap();
        drop(stream);

        // Attempt 2: wrong password -> macOS sends SecurityResult=1 and immediately closes (no reason string).
        let (mut stream, _) = listener.accept().await.unwrap();
        stream.write_all(b"RFB 003.889\n").await.unwrap();
        stream.read_exact(&mut version).await.unwrap();
        assert_eq!(&version, b"RFB 003.008\n");
        stream.write_all(&[4, 30, 33, 35, 36]).await.unwrap();
        assert_eq!(stream.read_u8().await.unwrap(), 30);
        let (user, pass) = perform_ard_server_exchange(&mut stream).await;
        assert_eq!((user.as_str(), pass.as_str()), ("alice", "wrong"));
        stream.write_u32(1).await.unwrap();
        drop(stream);

        // Attempt 3: valid macOS credentials -> BE xRGB pixels + SetColorMapEntries + Option/Command keys.
        let (mut stream, _) = listener.accept().await.unwrap();
        stream.write_all(b"RFB 003.889\n").await.unwrap();
        stream.read_exact(&mut version).await.unwrap();
        assert_eq!(&version, b"RFB 003.008\n");
        stream.write_all(&[4, 30, 33, 35, 36]).await.unwrap();
        assert_eq!(stream.read_u8().await.unwrap(), 30);
        let (user, pass) = perform_ard_server_exchange(&mut stream).await;
        assert_eq!((user.as_str(), pass.as_str()), ("alice", "mac-pass"));
        stream.write_u32(0).await.unwrap();

        assert_eq!(stream.read_u8().await.unwrap(), 1); // Shared flag.
        stream.write_u16(2).await.unwrap();
        stream.write_u16(1).await.unwrap();
        // Big-endian xRGB (big_endian=1, R=16, G=8, B=0) -> [x, R, G, B].
        stream
            .write_all(&[32, 24, 1, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0])
            .await
            .unwrap();
        stream.write_u32(5).await.unwrap();
        stream.write_all(b"macOS").await.unwrap();

        // Client keeps native 32-bit BE xRGB without sending SetPixelFormat, so next is SetEncodings (2).
        let encodings = read_encodings(&mut stream).await;
        assert_eq!(&encodings[..4], &[16, 5, 6, 7]);

        // Send a SetColorMapEntries message (opcode 1) with 2 entries; client must skip cleanly.
        let mut colormap = vec![1u8, 0, 0, 0, 0, 2];
        colormap.extend_from_slice(&[0u8; 12]);
        stream.write_all(&colormap).await.unwrap();

        // Send BE xRGB pixels: [0, 10, 20, 30] and [0, 40, 50, 60].
        stream
            .write_all(&raw_frame(0, 2, &[0, 10, 20, 30, 0, 40, 50, 60]))
            .await
            .unwrap();

        while let Ok(kind) = stream.read_u8().await {
            let size = match kind {
                3 => 9,
                4 => 7,
                5 => 5,
                _ => panic!("unexpected client msg {kind}"),
            };
            let mut body = vec![0; size];
            if stream.read_exact(&mut body).await.is_err() {
                break;
            }
            let mut msg = vec![kind];
            msg.extend_from_slice(&body);
            let _ = events_tx.send(msg);
        }
    });

    // Attempt 1: empty username triggers VNC_ARD_USERNAME_REQUIRED.
    let err = connect(
        "127.0.0.1".into(),
        port,
        String::new(),
        "mac-pass".into(),
        true,
        None,
        None,
    )
    .await
    .unwrap_err();
    assert!(err.to_string().contains("VNC_ARD_USERNAME_REQUIRED"));

    // Attempt 2: wrong password triggers VNC_ARD_AUTH_FAILED even when server closes on SecurityResult=1.
    let err = connect(
        "127.0.0.1".into(),
        port,
        "alice".into(),
        "wrong".into(),
        true,
        None,
        None,
    )
    .await
    .unwrap_err();
    assert!(err.to_string().contains("VNC_ARD_AUTH_FAILED"));

    // Attempt 3: valid credentials succeed, BE xRGB swizzles to RGBA, and Alt remaps to Meta (Option).
    let id = connect(
        "127.0.0.1".into(),
        port,
        "alice".into(),
        "mac-pass".into(),
        true,
        None,
        None,
    )
    .await
    .unwrap();
    let first = next_frame(id, 0, &[10, 20, 30, 255, 40, 50, 60, 255]).await;
    assert_eq!((first.width, first.height), (2, 1));

    // Send Alt_L down/up (remapped to Meta_L 0xffe7) and Super_L down/up (kept as 0xffeb for Command).
    input(id, 0, 0xffe9, 0, 0, 0, String::new()).await.unwrap();
    input(id, 0, 0xffe9, 1, 0, 0, String::new()).await.unwrap();
    input(id, 0, 0xffeb, 0, 0, 0, String::new()).await.unwrap();
    input(id, 0, 0xffeb, 1, 0, 0, String::new()).await.unwrap();

    let mut keys = Vec::new();
    while keys.len() < 4 {
        let msg = tokio::time::timeout(Duration::from_secs(1), events_rx.recv())
            .await
            .unwrap()
            .unwrap();
        if msg[0] == 4 {
            keys.push(msg);
        }
    }
    assert_eq!(keys[0], [4, 1, 0, 0, 0, 0, 0xff, 0xe7]);
    assert_eq!(keys[1], [4, 0, 0, 0, 0, 0, 0xff, 0xe7]);
    assert_eq!(keys[2], [4, 1, 0, 0, 0, 0, 0xff, 0xeb]);
    assert_eq!(keys[3], [4, 0, 0, 0, 0, 0, 0xff, 0xeb]);

    disconnect(id).await;
    worker.await.unwrap();
}

#[tokio::test]
async fn macos_server_with_legacy_vnc_password_allows_password_only_login() {
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let worker = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        stream.write_all(b"RFB 003.889\n").await.unwrap();
        let mut version = [0; 12];
        stream.read_exact(&mut version).await.unwrap();
        assert_eq!(&version, b"RFB 003.008\n");
        stream.write_all(&[3, 30, 2, 35]).await.unwrap();
        // Without a username, client selects legacy VNC Auth (2).
        assert_eq!(stream.read_u8().await.unwrap(), 2);
        stream
            .write_all(&(0u8..16).collect::<Vec<_>>())
            .await
            .unwrap();
        let mut response = [0; 16];
        stream.read_exact(&mut response).await.unwrap();
        stream.write_u32(0).await.unwrap();
        assert_eq!(stream.read_u8().await.unwrap(), 1);
        stream.write_u16(1).await.unwrap();
        stream.write_u16(1).await.unwrap();
        // 16-bit RGB565 server format -> client must request 32-bit RGBA via SetPixelFormat.
        stream
            .write_all(&[16, 16, 0, 1, 0, 31, 0, 63, 0, 31, 11, 5, 0, 0, 0, 0])
            .await
            .unwrap();
        stream.write_u32(5).await.unwrap();
        stream.write_all(b"mac16").await.unwrap();
        let mut format = [0; 20];
        stream.read_exact(&mut format).await.unwrap();
        assert_eq!(format[0], 0);
        assert_eq!(&format[14..17], &[0, 8, 16]);
        assert_eq!(stream.read_u8().await.unwrap(), 2);
        assert_eq!(stream.read_u8().await.unwrap(), 0);
        let encodings = stream.read_u16().await.unwrap();
        let mut enc_bytes = vec![0; usize::from(encodings) * 4];
        stream.read_exact(&mut enc_bytes).await.unwrap();
        stream
            .write_all(&raw_frame(0, 1, &[11, 22, 33, 0]))
            .await
            .unwrap();
        let mut sink = [0u8; 64];
        while stream.read(&mut sink).await.unwrap_or(0) > 0 {}
    });

    let id = connect(
        "127.0.0.1".into(),
        port,
        String::new(),
        "secret".into(),
        true,
        None,
        None,
    )
    .await
    .unwrap();
    let frame = next_frame(id, 0, &[11, 22, 33, 255]).await;
    assert_eq!((frame.width, frame.height), (1, 1));
    disconnect(id).await;
    worker.await.unwrap();
}

#[test]
fn vnc_accepts_retina_5k_and_6k_framebuffers() {
    assert!(validate_desktop_size(5120, 2880).is_ok());
    assert!(validate_desktop_size(6016, 3384).is_ok());
    assert!(validate_desktop_size(8192, 8192).is_err());
}

#[tokio::test]
async fn vnc_input_batch_and_shared_desktop_session_ids() {
    let rdp_id = crate::desktop::reserve_session_id();
    let vnc_id = crate::desktop_frame::reserve_desktop_session_id();
    assert_ne!(rdp_id, vnc_id);

    let (port, commands, mut events, worker) = server(8, false).await;
    let id = connect(
        "127.0.0.1".into(),
        port,
        String::new(),
        String::new(),
        true,
        None,
        None,
    )
    .await
    .unwrap();
    assert_ne!(id, rdp_id);
    assert_ne!(id, vnc_id);

    commands
        .send(raw_frame(0, 2, &[0, 0, 255, 0, 0, 255, 0, 0]))
        .unwrap();
    let _first = next_frame(id, 0, &[255, 0, 0, 255, 0, 255, 0, 255]).await;

    input_batch(
        id,
        vec![
            VncInputEvent {
                pointer: true,
                code: 0,
                flags: 0x0800,
                x: 1,
                y: 0,
            },
            VncInputEvent {
                pointer: false,
                code: 0x0061,
                flags: 0,
                x: 0,
                y: 0,
            },
            VncInputEvent {
                pointer: false,
                code: 0x0061,
                flags: 1,
                x: 0,
                y: 0,
            },
        ],
    )
    .await
    .unwrap();

    let mut received = Vec::new();
    while received.len() < 3 {
        let msg = tokio::time::timeout(Duration::from_secs(1), events.recv())
            .await
            .unwrap()
            .unwrap();
        if msg[0] != 3 {
            received.push(msg);
        }
    }
    assert_eq!(received[0], [5, 0, 0, 1, 0, 0]);
    assert_eq!(received[1], [4, 1, 0, 0, 0, 0, 0, 0x61]);
    assert_eq!(received[2], [4, 0, 0, 0, 0, 0, 0, 0x61]);

    disconnect(id).await;
    drop(commands);
    worker.await.unwrap();
}

#[tokio::test]
async fn vnc_network_stats_and_quality_mode_switch_rgb565_and_back() {
    async fn read_pixel_format(stream: &mut TcpStream) -> u8 {
        loop {
            let kind = stream.read_u8().await.unwrap();
            let message = read_client_body(stream, kind).await.unwrap();
            if kind == 0 {
                return message[4];
            }
            // A frame poll can queue an incremental request while the
            // quality change is pending. Complete it in the old format.
            assert_eq!(&message[..2], &[3, 1]);
            stream.write_all(&[0, 0, 0, 0]).await.unwrap();
        }
    }

    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let worker = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        initialize(&mut stream, 8, false).await;

        // Read initial FullRefresh (10 bytes).
        let mut req = [0u8; 10];
        stream.read_exact(&mut req).await.unwrap();
        assert_eq!(&req[..2], &[3, 0]);

        // Reply with 32-bit LE BGRA: red + green.
        stream
            .write_all(&raw_frame(0, 2, &[0, 0, 255, 0, 0, 255, 0, 0]))
            .await
            .unwrap();

        // Set RGB565 and lossless encoding hints before a full refresh.
        assert_eq!(read_pixel_format(&mut stream).await, 16);
        let encodings = read_encodings(&mut stream).await;
        assert!(!encodings.iter().any(|value| (-32..=-23).contains(value)));
        stream.read_exact(&mut req).await.unwrap();
        assert_eq!(&req[..2], &[3, 0]);

        // Reply with 16-bit RGB565 pixels: blue (0x001F) + white (0xFFFF).
        let mut rgb565_pixels = Vec::new();
        rgb565_pixels.extend_from_slice(&0x001Fu16.to_le_bytes());
        rgb565_pixels.extend_from_slice(&0xFFFFu16.to_le_bytes());
        stream
            .write_all(&raw_frame(0, 2, &rgb565_pixels))
            .await
            .unwrap();

        // Restore the native pixel format and high quality hints.
        assert_eq!(read_pixel_format(&mut stream).await, 32);
        assert!(read_encodings(&mut stream).await.contains(&-23));
        stream.read_exact(&mut req).await.unwrap();
        assert_eq!(&req[..2], &[3, 0]);

        // Reply with 32-bit LE BGRA: pure red + pure blue.
        stream
            .write_all(&raw_frame(0, 2, &[0, 0, 255, 0, 255, 0, 0, 0]))
            .await
            .unwrap();

        let mut sink = [0u8; 64];
        while stream.read(&mut sink).await.unwrap_or(0) > 0 {}
    });

    let id = connect(
        "127.0.0.1".into(),
        port,
        String::new(),
        String::new(),
        true,
        None,
        None,
    )
    .await
    .unwrap();
    let initial = network_stats(id).await.unwrap();
    assert_eq!(initial.transport_kind, TRANSPORT_TCP);
    assert!(initial.rtt_ms.is_some());
    assert_eq!(initial.quality_mode, QUALITY_MODE_AUTO);

    let first = next_frame(id, 0, &[255, 0, 0, 255, 0, 255, 0, 255]).await;
    assert_eq!((first.width, first.height), (2, 1));

    // Switch to Low quality -> 16-bit RGB565.
    set_quality_mode(id, QUALITY_MODE_LOW).await.unwrap();
    let low_frame = next_frame(id, first.sequence, &[0, 0, 255, 255, 255, 255, 255, 255]).await;
    let low_stats = network_stats(id).await.unwrap();
    assert_eq!(low_stats.quality_mode, QUALITY_MODE_LOW);
    assert_eq!(low_stats.quality_tier, QualityTier::Low.as_u8());

    // Switch back to High quality -> native 32-bit LE BGRA.
    set_quality_mode(id, crate::desktop_network::QUALITY_MODE_HIGH)
        .await
        .unwrap();
    let high_frame = next_frame(id, low_frame.sequence, &[255, 0, 0, 255, 0, 0, 255, 255]).await;
    assert_eq!(high_frame.rgba, [255, 0, 0, 255, 0, 0, 255, 255]);
    let high_stats = network_stats(id).await.unwrap();
    assert_eq!(
        high_stats.quality_mode,
        crate::desktop_network::QUALITY_MODE_HIGH
    );
    assert_eq!(high_stats.quality_tier, QualityTier::High.as_u8());

    disconnect(id).await;
    worker.await.unwrap();
}

#[tokio::test]
async fn vnc_extended_desktop_resize_and_bidirectional_clipboard() {
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let worker = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        initialize(&mut stream, 8, false).await;

        // Read initial FullRefresh (10 bytes).
        let mut req = [0u8; 10];
        stream.read_exact(&mut req).await.unwrap();

        // Advertise ExtendedDesktopSize (2x1 single screen id=7) in an update, then send 2x1 pixels.
        let mut eds = vec![0, 0, 0, 1];
        for v in [0u16, 0, 2, 1] {
            eds.extend_from_slice(&v.to_be_bytes());
        }
        eds.extend_from_slice(&(-308i32 as u32).to_be_bytes());
        eds.extend_from_slice(&[1, 0, 0, 0]); // 1 screen
        eds.extend_from_slice(&7u32.to_be_bytes()); // id=7
        for v in [0u16, 0, 2, 1] {
            eds.extend_from_slice(&v.to_be_bytes());
        }
        eds.extend_from_slice(&0u32.to_be_bytes());
        stream.write_all(&eds).await.unwrap();
        stream
            .write_all(&raw_frame(0, 2, &[0, 0, 255, 0, 0, 255, 0, 0]))
            .await
            .unwrap();

        // Expect SetDesktopSize (msg 251, 24 bytes for 1 screen) + 1px refresh (10 bytes),
        // and a legacy ClientCutText only once paste is prepared.
        let mut saw_resize = false;
        let mut saw_cut_text = false;
        let mut saw_copy_marker = false;
        let mut saw_paste_key = false;
        while !saw_resize || !saw_paste_key {
            let kind = stream.read_u8().await.unwrap();
            match kind {
                3 => {
                    let mut body = [0u8; 9];
                    stream.read_exact(&mut body).await.unwrap();
                }
                251 => {
                    let mut header = [0u8; 7];
                    stream.read_exact(&mut header).await.unwrap();
                    let w = u16::from_be_bytes([header[1], header[2]]);
                    let h = u16::from_be_bytes([header[3], header[4]]);
                    assert_eq!((w, h), (4, 2));
                    let count = usize::from(header[5]);
                    assert_eq!(count, 1);
                    let mut screen_buf = vec![0u8; count * 16];
                    stream.read_exact(&mut screen_buf).await.unwrap();
                    // Confirm resize with reason=1 (ThisClient), status=0 (Success).
                    let mut ack = vec![0, 0, 0, 1];
                    for v in [1u16, 0, 4, 2] {
                        ack.extend_from_slice(&v.to_be_bytes());
                    }
                    ack.extend_from_slice(&(-308i32 as u32).to_be_bytes());
                    ack.extend_from_slice(&[1, 0, 0, 0]);
                    ack.extend_from_slice(&7u32.to_be_bytes());
                    for v in [0u16, 0, 4, 2] {
                        ack.extend_from_slice(&v.to_be_bytes());
                    }
                    ack.extend_from_slice(&0u32.to_be_bytes());
                    stream.write_all(&ack).await.unwrap();
                    // Send a 4x2 frame (all green in LE BGRA).
                    let mut frame = vec![0, 0, 0, 1];
                    for v in [0u16, 0, 4, 2] {
                        frame.extend_from_slice(&v.to_be_bytes());
                    }
                    frame.extend_from_slice(&0i32.to_be_bytes());
                    for _ in 0..8 {
                        frame.extend_from_slice(&[0, 255, 0, 0]);
                    }
                    stream.write_all(&frame).await.unwrap();
                    saw_resize = true;
                }
                6 => {
                    assert!(saw_copy_marker, "copy must not send ClientCutText");
                    let mut pad = [0u8; 3];
                    stream.read_exact(&mut pad).await.unwrap();
                    let len = stream.read_u32().await.unwrap() as usize;
                    let mut bytes = vec![0u8; len];
                    stream.read_exact(&mut bytes).await.unwrap();
                    assert_eq!(String::from_utf8(bytes).unwrap(), "你好\nworld");

                    // First echo the exact same text (must be suppressed), then send new remote text.
                    let echo = "你好\nworld".as_bytes();
                    stream.write_all(&[3, 0, 0, 0]).await.unwrap();
                    stream.write_u32(echo.len() as u32).await.unwrap();
                    stream.write_all(echo).await.unwrap();

                    let remote = "远程剪贴板".as_bytes();
                    stream.write_all(&[3, 0, 0, 0]).await.unwrap();
                    stream.write_u32(remote.len() as u32).await.unwrap();
                    stream.write_all(remote).await.unwrap();
                    saw_cut_text = true;
                }
                4 => {
                    let mut body = [0; 7];
                    stream.read_exact(&mut body).await.unwrap();
                    match u32::from_be_bytes(body[3..].try_into().unwrap()) {
                        97 => {
                            assert!(!saw_cut_text);
                            saw_copy_marker = true;
                        }
                        118 => {
                            assert!(saw_cut_text, "text must arrive before paste key");
                            saw_paste_key = true;
                        }
                        key => panic!("unexpected key {key}"),
                    }
                }
                other => panic!("unexpected client msg {other}"),
            }
        }

        let mut sink = [0u8; 64];
        while stream.read(&mut sink).await.unwrap_or(0) > 0 {}
    });

    let id = connect(
        "127.0.0.1".into(),
        port,
        String::new(),
        String::new(),
        true,
        None,
        None,
    )
    .await
    .unwrap();
    let first = next_frame(id, 0, &[255, 0, 0, 255, 0, 255, 0, 255]).await;
    assert_eq!((first.width, first.height), (2, 1));

    // Dynamic resize via ExtendedDesktopSize.
    assert!(resize(id, 4, 2).await.unwrap());
    let resized = next_frame(id, first.sequence, &[0, 255, 0, 255]).await;
    assert_eq!((resized.width, resized.height), (4, 2));

    // Bidirectional text clipboard with echo suppression.
    clipboard_active(id, true).await.unwrap();
    let ready = clipboard_event(id, 0).await.unwrap().unwrap();
    assert_eq!(ready.kind, 0);

    clipboard_update(id, Some("你好\r\nworld".into()))
        .await
        .unwrap();
    input(id, 0, u32::from(b'a'), 1, 0, 0, String::new())
        .await
        .unwrap();
    clipboard_prepare_paste(id).await.unwrap();
    input(id, 0, u32::from(b'v'), 1, 0, 0, String::new())
        .await
        .unwrap();
    let remote = tokio::time::timeout(Duration::from_secs(2), async {
        let mut after = ready.sequence;
        loop {
            if let Some(ev) = clipboard_event(id, after).await.unwrap() {
                after = ev.sequence;
                if ev.kind == 1 {
                    return ev;
                }
            }
        }
    })
    .await
    .unwrap();
    assert_eq!(remote.text.as_deref(), Some("远程剪贴板"));

    disconnect(id).await;
    worker.await.unwrap();
}

#[tokio::test]
async fn vnc_extended_clipboard_only_sends_and_reads_text_on_request() {
    use ExtendedClipboard as Clip;
    const CAPS: u32 = 1 << 24;
    const FEATURES: u32 = Clip::TEXT | Clip::REQUEST | Clip::PEEK | Clip::NOTIFY | Clip::PROVIDE;

    async fn send_extension(stream: &mut TcpStream, flags: u32, body: &[u8]) {
        let mut message = vec![3, 0, 0, 0];
        message.extend_from_slice(&(-(4 + body.len() as i32)).to_be_bytes());
        message.extend_from_slice(&flags.to_be_bytes());
        message.extend_from_slice(body);
        stream.write_all(&message).await.unwrap();
    }

    async fn read_message(stream: &mut TcpStream) -> (u8, Vec<u8>) {
        loop {
            match stream.read_u8().await.unwrap() {
                3 => {
                    let mut refresh = [0; 9];
                    stream.read_exact(&mut refresh).await.unwrap();
                }
                4 => {
                    let mut key = vec![0; 7];
                    stream.read_exact(&mut key).await.unwrap();
                    return (4, key);
                }
                6 => {
                    let mut pad = [0; 3];
                    stream.read_exact(&mut pad).await.unwrap();
                    let len = stream.read_i32().await.unwrap();
                    assert!(
                        (-1024..=-4).contains(&len),
                        "expected bounded Extended Clipboard"
                    );
                    let mut body = vec![0; (-len) as usize];
                    stream.read_exact(&mut body).await.unwrap();
                    return (6, body);
                }
                kind => panic!("unexpected client message {kind}"),
            }
        }
    }

    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let (negotiated, ready) = tokio::sync::oneshot::channel();
    let server = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        initialize(&mut stream, 8, false).await;
        send_extension(&mut stream, CAPS | FEATURES, &[0; 4]).await;
        let (kind, caps) = read_message(&mut stream).await;
        assert_eq!(kind, 6);
        assert_eq!(caps[..4], (CAPS | FEATURES).to_be_bytes());
        assert_eq!(caps[4..], [0; 4], "no unsolicited text size");
        negotiated.send(()).unwrap();

        let (kind, notify) = read_message(&mut stream).await;
        assert_eq!(
            (kind, notify),
            (6, (Clip::NOTIFY | Clip::TEXT).to_be_bytes().into())
        );
        let (kind, _) = read_message(&mut stream).await;
        assert_eq!(
            kind, 4,
            "no PROVIDE before the peer requests the local copy"
        );
        send_extension(&mut stream, Clip::REQUEST | Clip::TEXT, &[]).await;
        let (kind, provided) = read_message(&mut stream).await;
        assert_eq!(kind, 6);
        assert_eq!(provided[..4], (Clip::PROVIDE | Clip::TEXT).to_be_bytes());
        assert!(provided.len() > 4);

        send_extension(&mut stream, Clip::NOTIFY | Clip::TEXT, &[]).await;
        let (kind, _) = read_message(&mut stream).await;
        assert_eq!(kind, 4, "no REQUEST when the peer only announces a copy");
        let (kind, requested) = read_message(&mut stream).await;
        assert_eq!(
            (kind, requested),
            (6, (Clip::REQUEST | Clip::TEXT).to_be_bytes().into())
        );
        send_extension(&mut stream, Clip::PROVIDE | Clip::TEXT, &provided[4..]).await;
        let mut sink = [0; 32];
        while stream.read(&mut sink).await.unwrap_or(0) > 0 {}
    });

    let id = connect(
        "127.0.0.1".into(),
        port,
        String::new(),
        String::new(),
        true,
        None,
        None,
    )
    .await
    .unwrap();
    tokio::time::timeout(Duration::from_secs(4), async {
        ready.await.unwrap();
        clipboard_active(id, true).await.unwrap();
        let started = clipboard_event(id, 0).await.unwrap().unwrap();
        clipboard_update(id, Some("中文 😀\nsecond line".into()))
            .await
            .unwrap();
        clipboard_prepare_paste(id).await.unwrap(); // No legacy push on the negotiated extension.
        input(id, 0, u32::from(b'v'), 1, 0, 0, String::new())
            .await
            .unwrap();
        let offer = clipboard_event(id, started.sequence)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(offer.kind, 5);
        assert!(offer.text.is_none());
        input(id, 0, u32::from(b'a'), 1, 0, 0, String::new())
            .await
            .unwrap();
        clipboard_request(id, offer.offer_id).await.unwrap();
        let result = clipboard_event(id, offer.sequence).await.unwrap().unwrap();
        assert_eq!(result.offer_id, offer.offer_id);
        assert_eq!(result.text.as_deref(), Some("中文 😀\nsecond line"));
    })
    .await
    .unwrap();
    disconnect(id).await;
    server.await.unwrap();
}

#[test]
fn vnc_delayed_reply_cannot_satisfy_a_new_clipboard_offer() {
    use ExtendedClipboard as Clip;

    let clipboard = VncClipboard::new();
    clipboard.set_active(true);
    clipboard.extended(Clip::Capabilities(
        Clip::TEXT | Clip::REQUEST | Clip::PROVIDE,
    ));
    clipboard.extended(Clip::Notify(true));
    let first = clipboard.events.borrow().offer_id;
    assert!(clipboard.request(first).unwrap());

    clipboard.extended(Clip::Notify(true));
    let second = clipboard.events.borrow().offer_id;
    assert_ne!(first, second);
    assert!(!clipboard.request(second).unwrap()); // Queued behind the ID-less reply.
    let [request, _] = clipboard.extended(Clip::Provide(Some("old".into())));
    assert!(matches!(request, Some(Clip::RequestText)));
    assert_eq!(clipboard.events.borrow().kind, 5);

    clipboard.extended(Clip::Provide(Some("new".into())));
    let received = clipboard.events.borrow();
    assert_eq!(received.kind, 1);
    assert_eq!(received.offer_id, second);
    assert_eq!(received.text.as_deref(), Some("new"));
}
