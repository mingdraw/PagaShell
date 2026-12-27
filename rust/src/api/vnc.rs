//! Embedded RFB desktop connections; passwords never leave the protocol engine.
use anyhow::{Context, Result};

use crate::api::desktop::{
    route_worker, DesktopClipboardEvent, DesktopNetworkStats, DesktopWorkerStarted,
};
use crate::desktop_worker::{Request, Vnc};

/// Starts a VNC worker and returns its cancellable session before any
/// network operation starts. No target or credentials are passed on argv.
pub async fn vnc_worker_open() -> Result<DesktopWorkerStarted> {
    Vnc.open().await
}

#[allow(clippy::too_many_arguments)] // Named arguments in Dart.
pub async fn vnc_worker_connect(
    session_id: u32,
    host: String,
    port: u16,
    username: String,
    password: String,
    audio_playback: bool,
    ssh_gateway_id: Option<u32>,
    page_gateway: Option<crate::api::page::PageGateway>,
) -> Result<()> {
    let worker = Vnc.get(session_id).await.context("VNC 会话进程已关闭")?;
    worker
        .vnc_connect(
            host,
            port,
            username,
            password,
            audio_playback,
            ssh_gateway_id,
            page_gateway,
        )
        .await?;
    worker.forward_vnc_visibility(session_id);
    Ok(())
}

#[derive(serde::Serialize, serde::Deserialize)]
pub struct VncInputEvent {
    pub pointer: bool,
    pub code: u32,
    pub flags: u16,
    pub x: u16,
    pub y: u16,
}

/// kind: 0 X11 keysym, 1 pointer with desktop pointer flags, 2 Unicode text.
pub async fn vnc_input(
    session_id: u32,
    kind: u8,
    code: u32,
    flags: u16,
    x: u16,
    y: u16,
    text: String,
) -> Result<()> {
    route_worker!(
        Vnc,
        session_id,
        done(Request::VncInput {
            kind,
            code,
            flags,
            x,
            y,
            text
        })
    );
    crate::vnc::input(session_id, kind, code, flags, x, y, text).await
}

/// Send ordered VNC keyboard and pointer events in one batched call.
pub async fn vnc_input_batch(session_id: u32, events: Vec<VncInputEvent>) -> Result<()> {
    route_worker!(Vnc, session_id, done(Request::VncInputBatch(events)));
    crate::vnc::input_batch(session_id, events).await
}

/// Returns the latest VNC network latency, speed, packet loss, and adaptive quality snapshot.
pub async fn vnc_network_stats(session_id: u32) -> Result<DesktopNetworkStats> {
    route_worker!(Vnc, session_id, network_stats());
    crate::vnc::network_stats(session_id).await
}

/// Selects the VNC adaptive quality policy: 0 = Auto, 1 = High, 2 = Balanced, 3 = Low.
pub async fn vnc_set_quality_mode(session_id: u32, mode: u8) -> Result<()> {
    route_worker!(Vnc, session_id, done(Request::SetQualityMode { mode }));
    crate::vnc::set_quality_mode(session_id, mode).await
}

/// Controls local bells and requests or stops audio on supporting VNC servers.
pub async fn vnc_set_audio_playback(session_id: u32, enabled: bool) -> Result<()> {
    route_worker!(Vnc, session_id, done(Request::SetAudioPlayback(enabled)));
    crate::vnc::set_audio_playback(session_id, enabled).await
}

/// Requests a VNC ExtendedDesktopSize resize. False means the server does not support it.
pub async fn vnc_resize(session_id: u32, width: u16, height: u16) -> Result<bool> {
    route_worker!(Vnc, session_id, resize(width, height));
    crate::vnc::resize(session_id, width, height).await
}

pub async fn vnc_clipboard_active(session_id: u32, active: bool) -> Result<()> {
    route_worker!(
        Vnc,
        session_id,
        done(Request::ClipboardActive {
            active,
            directory: String::new()
        })
    );
    crate::vnc::clipboard_active(session_id, active).await
}

pub async fn vnc_clipboard_update(session_id: u32, text: Option<String>) -> Result<()> {
    route_worker!(
        Vnc,
        session_id,
        done(Request::ClipboardUpdate {
            text,
            files: Vec::new()
        })
    );
    crate::vnc::clipboard_update(session_id, text).await
}

pub async fn vnc_clipboard_event(
    session_id: u32,
    after_sequence: u32,
) -> Result<Option<DesktopClipboardEvent>> {
    route_worker!(Vnc, session_id, clipboard_event(after_sequence));
    crate::vnc::clipboard_event(session_id, after_sequence).await
}

pub async fn vnc_clipboard_request(session_id: u32, offer_id: u32) -> Result<()> {
    route_worker!(
        Vnc,
        session_id,
        done(Request::ClipboardReadOffer {
            offer_id,
            file_list_only: false
        })
    );
    crate::vnc::clipboard_request(session_id, offer_id).await
}

pub async fn vnc_clipboard_prepare_paste(session_id: u32) -> Result<()> {
    route_worker!(Vnc, session_id, done(Request::ClipboardPreparePaste));
    crate::vnc::clipboard_prepare_paste(session_id).await
}

pub async fn vnc_clipboard_cancel(session_id: u32) -> Result<()> {
    route_worker!(Vnc, session_id, done(Request::ClipboardCancel));
    crate::vnc::clipboard_cancel(session_id).await
}

pub async fn vnc_disconnect(session_id: u32) -> Result<()> {
    Vnc.disconnect(session_id).await;
    Ok(())
}
