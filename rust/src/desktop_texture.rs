//! Host bridge for optional native textures. On Windows the RDP worker
//! still owns the protocol; this removes the Dart pixel transfer.
use std::collections::HashMap;
use std::ffi::c_void;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;

use crate::api::desktop::{DesktopFrame, DesktopTile};

#[repr(C)]
struct FrameView {
    width: u16,
    height: u16,
    bitmap_width: u16,
    bitmap_height: u16,
    rgba: *const u8,
    rgba_len: usize,
    tiles: *const DesktopTile,
    tile_count: usize,
    source_stride: u32,
    pixel_format: u8,
}

#[cfg(target_pointer_width = "64")]
const _: () = {
    assert!(std::mem::size_of::<DesktopTile>() == 12);
    assert!(std::mem::size_of::<FrameView>() == 48);
    assert!(std::mem::offset_of!(FrameView, source_stride) == 40);
    assert!(std::mem::offset_of!(FrameView, pixel_format) == 44);
};

#[repr(C)]
struct GpuSurfaceView {
    kind: u32,
    width: u16,
    height: u16,
    handle: u64,
    generation: u64,
}

#[cfg(target_os = "macos")]
pub(crate) const GPU_SURFACE_CV_PIXEL_BUFFER: u32 = 1;
#[cfg(any(windows, test))]
pub(crate) const GPU_SURFACE_DXGI_SHARED_HANDLE: u32 = 2;

type Submit = unsafe extern "C" fn(*mut c_void, *const FrameView) -> bool;
type SubmitGpu = unsafe extern "C" fn(*mut c_void, *const GpuSurfaceView) -> bool;
type Release = unsafe extern "C" fn(*mut c_void);

struct Consumer {
    texture_id: i64,
    context: usize,
    submit: Submit,
    submit_gpu: Mutex<Option<(SubmitGpu, u64)>>,
    release: Release,
}

impl Drop for Consumer {
    fn drop(&mut self) {
        // The runner transfers one owning reference on successful attach.
        unsafe { (self.release)(self.context as *mut c_void) };
    }
}

static CONSUMERS: LazyLock<Mutex<HashMap<u32, Arc<Consumer>>>> = LazyLock::new(Default::default);

#[derive(Clone)]
pub(crate) struct Presenter(Arc<Consumer>);

impl Presenter {
    pub fn for_session(session: u32) -> Option<Self> {
        CONSUMERS.lock().ok()?.get(&session).cloned().map(Self)
    }

    #[cfg(any(target_os = "macos", test))]
    pub fn supports_gpu(&self) -> bool {
        self.0
            .submit_gpu
            .lock()
            .ok()
            .is_some_and(|gpu| gpu.is_some())
    }

    #[cfg(any(windows, test))]
    pub fn adapter_luid(&self) -> Option<u64> {
        self.0.submit_gpu.lock().ok()?.map(|(_, luid)| luid)
    }

    /// Submit a GPU-resident surface handle synchronously without CPU readback.
    #[cfg(any(windows, target_os = "macos", test))]
    pub fn submit_gpu(
        &self,
        frame: &mut DesktopFrame,
        kind: u32,
        handle: u64,
        generation: u64,
    ) -> Result<(), ()> {
        let submit_gpu = self
            .0
            .submit_gpu
            .lock()
            .ok()
            .and_then(|gpu| gpu.map(|(f, _)| f))
            .ok_or(())?;
        let view = GpuSurfaceView {
            kind,
            width: frame.width,
            height: frame.height,
            handle,
            generation,
        };
        if !unsafe { (submit_gpu)(self.0.context as *mut c_void, &view) } {
            return Err(());
        }
        frame.texture_id = Some(self.0.texture_id);
        frame.rgba = Vec::new();
        frame.tiles = Vec::new();
        frame.bitmap_width = 0;
        frame.bitmap_height = 0;
        Ok(())
    }

    /// Submit the borrowed pixel view synchronously. The runner must finish
    /// reading it before returning; it owns any separate raster storage.
    pub fn submit(&self, frame: &mut DesktopFrame, pixels: &[u8]) -> Result<(), ()> {
        self.submit_pixels(frame, pixels, 0, 0)
    }

    pub fn submit_bgra(&self, frame: &mut DesktopFrame, pixels: &[u8]) -> Result<(), ()> {
        self.submit_pixels(frame, pixels, 0, 1)
    }

    fn submit_pixels(
        &self,
        frame: &mut DesktopFrame,
        pixels: &[u8],
        source_stride: u32,
        pixel_format: u8,
    ) -> Result<(), ()> {
        let consumer = &self.0;
        let view = FrameView {
            width: frame.width,
            height: frame.height,
            bitmap_width: frame.bitmap_width,
            bitmap_height: frame.bitmap_height,
            rgba: pixels.as_ptr(),
            rgba_len: pixels.len(),
            tiles: frame.tiles.as_ptr(),
            tile_count: frame.tiles.len(),
            source_stride,
            pixel_format,
        };
        if !unsafe { (consumer.submit)(consumer.context as *mut c_void, &view) } {
            return Err(());
        }
        // A cursor-only notification keeps the old texture. Report an ID
        // only for actual pixel deliveries, even when that ID never changes.
        frame.texture_id = (!pixels.is_empty()).then_some(consumer.texture_id);
        frame.tiles = Vec::new();
        frame.bitmap_width = 0;
        frame.bitmap_height = 0;
        Ok(())
    }
}

// Callbacks must be safe on any thread; FrameView and its buffers are borrowed
// solely for the duration of the synchronous submit call.
#[no_mangle]
extern "C" fn pagashell_rdp_texture_attach(
    session: u32,
    texture_id: i64,
    context: *mut c_void,
    submit: Option<Submit>,
    release: Option<Release>,
) -> bool {
    let (Some(submit), Some(release)) = (submit, release) else {
        return false;
    };
    if texture_id == -1 || context.is_null() {
        return false;
    }
    let Ok(mut consumers) = CONSUMERS.lock() else {
        return false;
    };
    let std::collections::hash_map::Entry::Vacant(entry) = consumers.entry(session) else {
        return false;
    };
    entry.insert(Arc::new(Consumer {
        texture_id,
        context: context as usize,
        submit,
        submit_gpu: Mutex::new(None),
        release,
    }));
    true
}

#[no_mangle]
extern "C" fn pagashell_rdp_texture_attach_gpu(
    session: u32,
    submit_gpu: Option<SubmitGpu>,
    adapter_luid: u64,
) -> bool {
    let Some(submit_gpu) = submit_gpu else {
        return false;
    };
    let Ok(consumers) = CONSUMERS.lock() else {
        return false;
    };
    let Some(consumer) = consumers.get(&session) else {
        return false;
    };
    let Ok(mut slot) = consumer.submit_gpu.lock() else {
        return false;
    };
    *slot = Some((submit_gpu, adapter_luid));
    true
}

#[no_mangle]
pub(crate) extern "C" fn pagashell_rdp_texture_detach(session: u32) {
    let detached = CONSUMERS
        .lock()
        .ok()
        .and_then(|mut consumers| consumers.remove(&session));
    drop(detached);
}

/// On a failed upload the caller must request a full CPU frame, since Dart no
/// longer has the base for the incremental patches it previously skipped.
pub(crate) async fn present(session: u32, frame: DesktopFrame) -> Result<DesktopFrame, ()> {
    let Some(presenter) = Presenter::for_session(session) else {
        return Ok(frame);
    };
    run_upload(session, presenter, false, move |presenter| {
        let mut frame = frame;
        let pixels = std::mem::take(&mut frame.rgba);
        presenter.submit(&mut frame, &pixels)?;
        Ok(frame)
    })
    .await
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
pub(crate) enum Source {
    Rdp {
        image: Arc<ironrdp::session::image::DecodedImage>,
        // Dropped after the pixel reference, including on cancellation.
        _release: tokio::sync::oneshot::Sender<()>,
    },
    Vnc {
        pixels: Arc<Vec<u8>>,
        layout: crate::desktop_frame::OpaquePixels,
        first_row: u16,
        _release: tokio::sync::oneshot::Sender<()>,
    },
}

// Describe wrapped rows as an ordinary atlas. Split only rectangles that
// cross the end of the allocation. All coordinates on screen stay logical.
#[cfg(any(target_os = "macos", target_os = "linux"))]
fn wrap_rows(frame: &mut DesktopFrame, first: u16) {
    if frame.tiles.is_empty() {
        frame.tiles.push(DesktopTile {
            x: 0,
            y: 0,
            width: frame.width,
            height: frame.height,
            source_x: 0,
            source_y: 0,
        });
    }
    for index in 0..frame.tiles.len() {
        let tile = &mut frame.tiles[index];
        tile.source_y = (tile.y + first) % frame.height;
        let rows = frame.height - tile.source_y;
        if rows < tile.height {
            let rest = DesktopTile {
                y: tile.y + rows,
                source_y: 0,
                height: tile.height - rows,
                ..*tile
            };
            tile.height = rows;
            frame.tiles.push(rest);
        }
    }
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
pub(crate) async fn present_source(
    session: u32,
    presenter: Presenter,
    mut frame: DesktopFrame,
    source: Source,
) -> Result<DesktopFrame, ()> {
    use crate::desktop_frame::OpaquePixels;
    let stride = u32::from(frame.bitmap_width) * 4;
    let vnc = matches!(source, Source::Vnc { .. });
    run_upload_inner(session, presenter, true, vnc, move |presenter| {
        let (pixels, layout, first_row) = match &source {
            Source::Rdp { image, .. } => (image.data(), OpaquePixels::Rgba, 0),
            Source::Vnc {
                pixels,
                layout,
                first_row,
                ..
            } => (pixels.as_slice(), *layout, *first_row),
        };
        let format = match layout {
            OpaquePixels::Rgba => 0,
            #[cfg(target_os = "macos")]
            OpaquePixels::Bgra => 1,
        };
        let pixels = if stride == 0 { &[][..] } else { pixels };
        let stride = if first_row != 0 && stride != 0 {
            wrap_rows(&mut frame, first_row);
            0
        } else {
            stride
        };
        presenter.submit_pixels(&mut frame, pixels, stride, format)?;
        Ok(frame)
    })
    .await
}

#[cfg(any(target_os = "macos", windows))]
pub(crate) async fn present_gpu(
    session: u32,
    frame: DesktopFrame,
    gpu: Box<dyn ironrdp_egfx::gpu::GpuPresentedFrame>,
) -> Result<DesktopFrame, ()> {
    let Some(presenter) = Presenter::for_session(session) else {
        return Err(());
    };
    #[cfg(target_os = "macos")]
    let info = gpu
        .as_any()
        .downcast_ref::<ironrdp_egfx_native::MetalPresentedFrame>()
        .map(|metal| (GPU_SURFACE_CV_PIXEL_BUFFER, metal.raw_pixel_buffer(), 0u64));
    #[cfg(windows)]
    let info = gpu
        .as_any()
        .downcast_ref::<ironrdp_egfx_native::D3D11PresentedFrame>()
        .map(|d3d| {
            (
                GPU_SURFACE_DXGI_SHARED_HANDLE,
                d3d.shared_handle(),
                d3d.generation(),
            )
        });
    let Some((kind, handle, generation)) = info else {
        return Err(());
    };
    run_gpu_upload(session, presenter, move |presenter| {
        if !gpu.wait_ready() {
            return Err(());
        }
        let mut frame = frame;
        presenter.submit_gpu(&mut frame, kind, handle, generation)?;
        Ok(frame)
    })
    .await
}

pub(crate) async fn run_upload<T: Send + 'static>(
    session: u32,
    presenter: Presenter,
    is_vnc: bool,
    submit: impl FnOnce(&Presenter) -> Result<T, ()> + Send + 'static,
) -> Result<T, ()> {
    run_upload_inner(session, presenter, true, is_vnc, submit).await
}

#[cfg(any(windows, target_os = "macos"))]
pub(crate) async fn run_gpu_upload<T: Send + 'static>(
    session: u32,
    presenter: Presenter,
    submit: impl FnOnce(&Presenter) -> Result<T, ()> + Send + 'static,
) -> Result<T, ()> {
    run_upload_inner(session, presenter, false, false, submit).await
}

async fn run_upload_inner<T: Send + 'static>(
    session: u32,
    presenter: Presenter,
    detach_on_failure: bool,
    is_vnc: bool,
    submit: impl FnOnce(&Presenter) -> Result<T, ()> + Send + 'static,
) -> Result<T, ()> {
    let target = Arc::clone(&presenter.0);
    let upload = tokio::task::spawn_blocking(move || {
        let start =
            crate::desktop_diagnostics::frame_metrics_enabled().then(std::time::Instant::now);
        let result = submit(&presenter);
        if let Some(start) = start {
            let protocol = if is_vnc { "VNC" } else { "RDP" };
            crate::desktop_diagnostics::protocol_timing(protocol, "upload_ms", start.elapsed());
        }
        result
    });
    let result = match tokio::time::timeout(Duration::from_millis(500), upload).await {
        Ok(Ok(Ok(frame))) => Ok(frame),
        _ => Err(()),
    };
    // A callback can finish after detach and even a new registration with
    // the same numeric ID. Never publish or remove a replacement's texture.
    let Ok(mut consumers) = CONSUMERS.lock() else {
        return Err(());
    };
    if !consumers
        .get(&session)
        .is_some_and(|c| Arc::ptr_eq(c, &target))
    {
        return Err(());
    }
    let detached = (result.is_err() && detach_on_failure)
        .then(|| consumers.remove(&session))
        .flatten();
    drop(consumers);
    drop(detached);
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[derive(Default)]
    struct Probe {
        calls: AtomicUsize,
        releases: AtomicUsize,
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        address: AtomicUsize,
    }

    unsafe extern "C" fn submit(context: *mut c_void, frame: *const FrameView) -> bool {
        let probe = unsafe { &*context.cast::<Probe>() };
        probe.calls.fetch_add(1, Ordering::Relaxed);
        let frame = unsafe { &*frame };
        if frame.bitmap_width == 0 && frame.bitmap_height == 0 {
            return frame.rgba_len == 0 && frame.tile_count == 0;
        }
        frame.width == 2
            && frame.tile_count == 0
            && unsafe { std::slice::from_raw_parts(frame.rgba, frame.rgba_len) }
                == [0, 0, 0, 255, 42, 0, 0, 255]
    }

    unsafe extern "C" fn release(context: *mut c_void) {
        let probe = unsafe { Arc::from_raw(context.cast::<Probe>()) };
        probe.releases.fetch_add(1, Ordering::Relaxed);
    }

    #[tokio::test]
    async fn native_consumer_receives_pixels_then_dart_gets_metadata_or_cpu_fallback() {
        let session = u32::MAX;
        let probe = Arc::new(Probe::default());
        let context = Arc::into_raw(Arc::clone(&probe))
            .cast_mut()
            .cast::<c_void>();
        assert!(pagashell_rdp_texture_attach(
            session,
            123,
            context,
            Some(submit),
            Some(release)
        ));
        let frame = |width| DesktopFrame {
            sequence: 3,
            width,
            height: 1,
            bitmap_width: width,
            bitmap_height: 1,
            rgba: vec![0, 0, 0, 255, 42, 0, 0, 255],
            tiles: vec![],
            cursor: None,
            texture_id: None,
        };
        let metadata = present(session, frame(2)).await.unwrap();
        assert_eq!(metadata.texture_id, Some(123));
        assert!(metadata.rgba.is_empty());
        assert_eq!((metadata.width, metadata.height), (2, 1));
        assert_eq!((metadata.bitmap_width, metadata.bitmap_height), (0, 0));
        let mut cursor = metadata;
        cursor.texture_id = None;
        cursor.cursor = Some(crate::api::desktop::DesktopCursor {
            kind: 1,
            width: 0,
            height: 0,
            hotspot_x: 0,
            hotspot_y: 0,
            rgba: vec![],
        });
        let update = present(session, cursor).await.unwrap();
        assert!(update.texture_id.is_none() && update.rgba.is_empty());
        assert_eq!(update.cursor.unwrap().kind, 1);
        let pixels = present(session, frame(2)).await.unwrap();
        assert_eq!(pixels.texture_id, Some(123));
        assert!(present(session, frame(3)).await.is_err());
        assert_eq!(probe.calls.load(Ordering::Relaxed), 4);
        assert_eq!(probe.releases.load(Ordering::Relaxed), 1);
        let fallback = present(session, frame(2)).await.unwrap();
        assert!(fallback.texture_id.is_none());
        assert_eq!(fallback.rgba, [0, 0, 0, 255, 42, 0, 0, 255]);
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn wrapped_atlas_preserves_exact_damage_and_row_order() {
        use crate::desktop_frame::FrameEncoder;
        for first in 1..13 {
            let mut encoder = FrameEncoder::new(15, 13);
            let mut base = encoder.snapshot_source(15, 13, 0);
            wrap_rows(&mut base, first);
            assert_eq!(base.tiles.len(), 2);
            let mut after = base.sequence;
            for y in 0..13 {
                for height in 1..=13 - y {
                    encoder.damage_region(3, y, 7, height);
                    let mut frame = encoder.snapshot_source(15, 13, after);
                    after = frame.sequence;
                    wrap_rows(&mut frame, first);
                    let mut next = y;
                    for tile in frame.tiles {
                        assert_eq!((tile.x, tile.y, tile.width, tile.source_x), (3, next, 7, 3));
                        assert_eq!(tile.source_y, (next + first) % 13);
                        assert!(tile.height > 0 && tile.source_y + tile.height <= 13);
                        next += tile.height;
                    }
                    assert_eq!(next, y + height);
                }
            }
        }
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[tokio::test]
    async fn rdp_borrows_the_original_image_and_recovers_on_skipped_or_failed_upload() {
        use crate::api::desktop::DesktopCursor;
        use crate::desktop::ImageLease;
        use crate::desktop_frame::FrameEncoder;
        use ironrdp::session::image::DecodedImage;

        unsafe extern "C" fn inspect(context: *mut c_void, view: *const FrameView) -> bool {
            let probe = unsafe { &*context.cast::<Probe>() };
            let view = unsafe { &*view };
            let index = probe.calls.fetch_add(1, Ordering::Relaxed);
            if index == 3 {
                return view.rgba_len == 0 && view.tile_count == 0 && view.source_stride == 0;
            }
            if view.rgba as usize != probe.address.load(Ordering::Relaxed)
                || view.source_stride != 128
                || view.rgba_len != 128 * 16
                || view.pixel_format != 0
            {
                return false;
            }
            match index {
                0 | 2 => view.tile_count == 0,
                1 if view.tile_count == 1 => {
                    let t = unsafe { &*view.tiles };
                    (t.x, t.y, t.source_x, t.source_y, t.width, t.height) == (8, 3, 8, 3, 2, 4)
                }
                _ => false,
            }
        }

        let session = u32::MAX - 2;
        let mut image = Arc::new(DecodedImage::new_opaque_rgba(32, 16));
        let probe = Arc::new(Probe::default());
        let address = image.data().as_ptr() as usize;
        probe.address.store(address, Ordering::Relaxed);
        let context = Arc::into_raw(Arc::clone(&probe))
            .cast_mut()
            .cast::<c_void>();
        assert!(pagashell_rdp_texture_attach(
            session,
            41,
            context,
            Some(inspect),
            Some(release)
        ));
        let mut encoder = FrameEncoder::new(32, 16);
        async fn upload(
            encoder: &mut FrameEncoder,
            image: &Arc<DecodedImage>,
            after: u32,
            session: u32,
        ) -> Result<DesktopFrame, ()> {
            let mut lease = ImageLease::default();
            let delivery = lease.snapshot(
                encoder,
                image,
                after,
                crate::desktop_frame::SnapshotMode::NativeBorrow,
                None,
            );
            let presenter = Presenter::for_session(session).unwrap();
            let work = present_source(session, presenter, delivery.frame, delivery.source.unwrap());
            let ((), frame) = tokio::join!(lease.released(), work);
            frame
        }
        let base = upload(&mut encoder, &image, 0, session).await.unwrap();
        encoder.damage_region(8, 3, 2, 4);
        let skipped = upload(&mut encoder, &image, base.sequence, session)
            .await
            .unwrap();
        let recovered = upload(&mut encoder, &image, base.sequence, session)
            .await
            .unwrap();
        encoder.cursor(DesktopCursor {
            kind: 1,
            width: 0,
            height: 0,
            hotspot_x: 0,
            hotspot_y: 0,
            rgba: vec![],
        });
        let cursor = upload(&mut encoder, &image, recovered.sequence, session)
            .await
            .unwrap();
        for frame in [&base, &skipped, &recovered] {
            assert_eq!(frame.texture_id, Some(41));
            assert!(frame.rgba.is_empty() && frame.tiles.is_empty());
        }
        // Cursor delivery keeps texture 41 live without advertising new pixels.
        assert!(cursor.texture_id.is_none() && cursor.rgba.is_empty() && cursor.tiles.is_empty());
        assert_eq!(cursor.cursor.as_ref().unwrap().kind, 1);
        assert_eq!(Presenter::for_session(session).unwrap().0.texture_id, 41);
        assert_eq!(probe.releases.load(Ordering::Relaxed), 0);
        assert_eq!(Arc::make_mut(&mut image).data().as_ptr() as usize, address);
        encoder.damage_region(4, 2, 1, 1);
        assert!(upload(&mut encoder, &image, cursor.sequence, session)
            .await
            .is_err());
        let cpu = ImageLease::default()
            .snapshot(
                &mut encoder,
                &image,
                0,
                crate::desktop_frame::SnapshotMode::FlutterAtlas,
                None,
            )
            .frame;
        assert!(cpu.texture_id.is_none() && cpu.tiles.is_empty());
        assert_eq!(cpu.rgba, image.data());
        assert_eq!(cpu.cursor.unwrap().kind, 1);
        assert_eq!(probe.releases.load(Ordering::Relaxed), 1);
        assert!(Presenter::for_session(session).is_none());
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[tokio::test]
    async fn timed_out_presenter_keeps_its_own_pixels_until_the_callback_finishes() {
        use crate::desktop_frame::FrameEncoder;
        use ironrdp::session::image::DecodedImage;

        struct Slow {
            resume: std::sync::mpsc::Receiver<()>,
            done: std::sync::mpsc::Sender<bool>,
        }
        unsafe extern "C" fn slow(context: *mut c_void, view: *const FrameView) -> bool {
            let state = unsafe { &*context.cast::<Slow>() };
            let view = unsafe { &*view };
            let resumed = state.resume.recv_timeout(Duration::from_secs(5)).is_ok();
            let pixels = unsafe { std::slice::from_raw_parts(view.rgba, view.rgba_len) };
            let _ = state.done.send(resumed && pixels == [0, 0, 0, 255]);
            true
        }
        unsafe extern "C" fn drop_slow(context: *mut c_void) {
            drop(unsafe { Box::from_raw(context.cast::<Slow>()) });
        }
        let (resume, wait) = std::sync::mpsc::channel();
        let (done, result) = std::sync::mpsc::channel();
        let session = u32::MAX - 3;
        let context = Box::into_raw(Box::new(Slow { resume: wait, done })).cast::<c_void>();
        assert!(pagashell_rdp_texture_attach(
            session,
            42,
            context,
            Some(slow),
            Some(drop_slow)
        ));
        let mut image = Arc::new(DecodedImage::new_opaque_rgba(1, 1));
        let old = image.data().as_ptr();
        let mut encoder = FrameEncoder::new(1, 1);
        let mut lease = crate::desktop::ImageLease::default();
        let delivery = lease.snapshot(
            &mut encoder,
            &image,
            0,
            crate::desktop_frame::SnapshotMode::NativeBorrow,
            None,
        );
        let presenter = Presenter::for_session(session).unwrap();
        let upload = tokio::spawn(present_source(
            session,
            presenter,
            delivery.frame,
            delivery.source.unwrap(),
        ));
        tokio::time::timeout(Duration::from_millis(200), lease.released())
            .await
            .unwrap();
        assert!(!upload.is_finished());
        // The protocol can write the next frame while the old upload is live.
        assert_ne!(old, Arc::make_mut(&mut image).data().as_ptr());
        drop(image);
        assert!(upload.await.unwrap().is_err());
        assert!(Presenter::for_session(session).is_none());
        resume.send(()).unwrap();
        assert!(result.recv_timeout(Duration::from_secs(2)).unwrap());
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[tokio::test]
    async fn vnc_input_and_writes_continue_while_a_texture_is_busy() {
        use crate::vnc::{
            self,
            tests::{next_frame, raw_frame, server},
        };
        use tokio::time::timeout;

        struct Gate {
            state: tokio::sync::mpsc::UnboundedSender<bool>,
            resume: std::sync::mpsc::Receiver<bool>,
        }
        unsafe extern "C" fn hold(context: *mut c_void, view: *const FrameView) -> bool {
            let gate = unsafe { &*context.cast::<Gate>() };
            let view = unsafe { &*view };
            let pixels = unsafe { std::slice::from_raw_parts(view.rgba, view.rgba_len) };
            let original = pixels.to_vec();
            let _ = gate.state.send(original.len() == 8);
            let ok = gate
                .resume
                .recv_timeout(Duration::from_secs(3))
                .unwrap_or(false);
            let _ = gate.state.send(pixels == original);
            ok
        }
        unsafe extern "C" fn drop_gate(context: *mut c_void) {
            drop(unsafe { Box::from_raw(context.cast::<Gate>()) });
        }

        // A late successful or failed callback must not affect a replacement
        // with the same texture ID. Also exercise the normal 500 ms timeout.
        for replaced in [Some(true), Some(false), None] {
            let (port, commands, mut events, worker) = server(8, false).await;
            let id = vnc::connect(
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
            commands
                .send(raw_frame(0, 2, &[0, 0, 255, 0, 0, 255, 0, 0]))
                .unwrap();
            let base = next_frame(id, 0, &[255, 0, 0, 255, 0, 255, 0, 255]).await;
            let (state, mut signals) = tokio::sync::mpsc::unbounded_channel();
            let (resume, wait) = std::sync::mpsc::channel();
            let gate = Box::into_raw(Box::new(Gate {
                state,
                resume: wait,
            }))
            .cast::<c_void>();
            assert!(pagashell_rdp_texture_attach(
                id,
                44,
                gate,
                Some(hold),
                Some(drop_gate)
            ));
            let upload = tokio::spawn(vnc::request_frame(id, 0, Some(id)));
            assert_eq!(
                timeout(Duration::from_secs(2), signals.recv())
                    .await
                    .unwrap(),
                Some(true)
            );
            let expected = [0, 0, 255, 255, 0, 255, 0, 255];
            timeout(Duration::from_millis(350), async {
                // Verify that the next key reaches the server before upload
                // finishes and the next pixel write cannot mutate the old view.
                vnc::input(id, 0, 0xff51, 0, 0, 0, String::new())
                    .await
                    .unwrap();
                loop {
                    let message = events.recv().await.unwrap();
                    if message[0] == 4 {
                        assert_eq!(message, [4, 1, 0, 0, 0, 0, 0xff, 0x51]);
                        break;
                    }
                }
                commands.send(raw_frame(0, 1, &[255, 0, 0, 0])).unwrap();
                next_frame(id, base.sequence, &expected).await;
            })
            .await
            .unwrap();
            assert!(!upload.is_finished());
            let probe = Arc::new(Probe::default());
            if let Some(ok) = replaced {
                pagashell_rdp_texture_detach(id);
                let context = Arc::into_raw(Arc::clone(&probe))
                    .cast_mut()
                    .cast::<c_void>();
                assert!(pagashell_rdp_texture_attach(
                    id,
                    44,
                    context,
                    Some(submit),
                    Some(release)
                ));
                resume.send(ok).unwrap();
            }
            let recovered = upload.await.unwrap().unwrap().unwrap();
            assert!(recovered.texture_id.is_none() && recovered.tiles.is_empty());
            assert_eq!(recovered.rgba, expected);
            assert_eq!(Presenter::for_session(id).is_some(), replaced.is_some());
            if replaced.is_none() {
                resume.send(true).unwrap();
            }
            assert_eq!(
                timeout(Duration::from_secs(2), signals.recv())
                    .await
                    .unwrap(),
                Some(true)
            );
            pagashell_rdp_texture_detach(id);
            assert_eq!(
                probe.releases.load(Ordering::Relaxed),
                usize::from(replaced.is_some())
            );
            vnc::disconnect(id).await;
            drop(commands);
            worker.await.unwrap();
        }
    }

    unsafe extern "C" fn submit_gpu_ok(
        _context: *mut c_void,
        surface: *const GpuSurfaceView,
    ) -> bool {
        let surface = unsafe { &*surface };
        surface.kind == GPU_SURFACE_DXGI_SHARED_HANDLE
            && surface.handle == 0x1234
            && surface.generation == 9
            && surface.width == 1280
            && surface.height == 720
    }

    #[test]
    fn gpu_surface_registration_exposes_adapter_luid_and_submits_metadata() {
        let session = u32::MAX - 1;
        let probe = Arc::new(Probe::default());
        let context = Arc::into_raw(Arc::clone(&probe))
            .cast_mut()
            .cast::<c_void>();
        assert!(pagashell_rdp_texture_attach(
            session,
            456,
            context,
            Some(submit),
            Some(release)
        ));
        let presenter = Presenter::for_session(session).unwrap();
        assert!(!presenter.supports_gpu());
        assert!(pagashell_rdp_texture_attach_gpu(
            session,
            Some(submit_gpu_ok),
            0xAABB_CCDD
        ));
        assert!(presenter.supports_gpu());
        assert_eq!(presenter.adapter_luid(), Some(0xAABB_CCDD));
        let mut frame = DesktopFrame {
            sequence: 1,
            width: 1280,
            height: 720,
            bitmap_width: 0,
            bitmap_height: 0,
            rgba: Vec::new(),
            tiles: Vec::new(),
            cursor: None,
            texture_id: None,
        };
        assert!(presenter
            .submit_gpu(&mut frame, GPU_SURFACE_DXGI_SHARED_HANDLE, 0x1234, 9)
            .is_ok());
        assert_eq!(frame.texture_id, Some(456));
        assert!(presenter
            .submit_gpu(&mut frame, GPU_SURFACE_DXGI_SHARED_HANDLE, 0x9999, 9)
            .is_err());
        pagashell_rdp_texture_detach(session);
        drop(presenter);
        assert_eq!(probe.releases.load(Ordering::Relaxed), 1);
    }

    #[tokio::test]
    async fn failing_or_late_upload_never_detaches_replacement_consumer_or_returns_stale_frame() {
        struct Gate {
            entered: tokio::sync::Notify,
            resume: std::sync::Mutex<std::sync::mpsc::Receiver<bool>>,
            released: tokio::sync::Notify,
        }
        unsafe extern "C" fn gated_submit(context: *mut c_void, _view: *const FrameView) -> bool {
            let gate = unsafe { &*context.cast::<Gate>() };
            gate.entered.notify_one();
            gate.resume
                .lock()
                .unwrap()
                .recv_timeout(Duration::from_secs(3))
                .unwrap_or(false)
        }
        unsafe extern "C" fn release_gate(context: *mut c_void) {
            let gate = unsafe { Arc::from_raw(context.cast::<Gate>()) };
            gate.released.notify_one();
        }

        let make_frame = || DesktopFrame {
            sequence: 7,
            width: 2,
            height: 1,
            bitmap_width: 2,
            bitmap_height: 1,
            rgba: vec![0, 0, 0, 255, 42, 0, 0, 255],
            tiles: vec![],
            cursor: None,
            texture_id: None,
        };

        // 1) Failing upload after detach+reattach must NOT detach the replacement texture.
        // 2) Succeeding upload after detach+reattach must NOT return Ok(frame) with stale ID.
        // 3) Timed-out upload after detach+reattach must NOT detach the replacement texture.
        for (offset, callback_ok) in [(10, Some(false)), (11, Some(true)), (12, None)] {
            let session = u32::MAX - offset;
            let (resume_tx, resume_rx) = std::sync::mpsc::channel();
            let old = Arc::new(Gate {
                entered: tokio::sync::Notify::new(),
                resume: std::sync::Mutex::new(resume_rx),
                released: tokio::sync::Notify::new(),
            });
            let old_ctx = Arc::into_raw(Arc::clone(&old)).cast_mut().cast::<c_void>();
            assert!(pagashell_rdp_texture_attach(
                session,
                100 + i64::from(offset),
                old_ctx,
                Some(gated_submit),
                Some(release_gate)
            ));

            let upload = tokio::spawn(present(session, make_frame()));
            tokio::time::timeout(Duration::from_secs(2), old.entered.notified())
                .await
                .expect("upload callback did not start");

            pagashell_rdp_texture_detach(session);
            let replacement = Arc::new(Probe::default());
            let new_ctx = Arc::into_raw(Arc::clone(&replacement))
                .cast_mut()
                .cast::<c_void>();
            let replacement_id = 200 + i64::from(offset);
            assert!(pagashell_rdp_texture_attach(
                session,
                replacement_id,
                new_ctx,
                Some(submit),
                Some(release)
            ));

            if let Some(ok) = callback_ok {
                resume_tx.send(ok).unwrap();
            }
            assert!(
                upload.await.unwrap().is_err(),
                "detached/replaced upload must never return Ok(frame)"
            );
            if callback_ok.is_none() {
                resume_tx.send(false).unwrap();
            }
            tokio::time::timeout(Duration::from_secs(2), old.released.notified())
                .await
                .expect("old texture was not released after the callback finished");

            assert!(
                Presenter::for_session(session).is_some(),
                "replacement consumer must remain attached"
            );
            assert_eq!(replacement.releases.load(Ordering::Relaxed), 0);
            let next = present(session, make_frame()).await.unwrap();
            assert_eq!(next.texture_id, Some(replacement_id));
            assert_eq!(replacement.calls.load(Ordering::Relaxed), 1);

            pagashell_rdp_texture_detach(session);
            assert_eq!(replacement.releases.load(Ordering::Relaxed), 1);
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn metal_frames_preserve_queued_patches_and_the_previous_snapshot() {
        use ironrdp_egfx::gpu::{ExclusiveRectangle, GpuCompositor};
        use ironrdp_egfx_native::{MetalGpuCompositor, MetalPresentedFrame};

        unsafe extern "C" {
            fn MTLCreateSystemDefaultDevice() -> *mut c_void;
            fn CFRelease(object: *mut c_void);
            fn CVPixelBufferLockBaseAddress(buffer: *mut c_void, flags: u64) -> i32;
            fn CVPixelBufferUnlockBaseAddress(buffer: *mut c_void, flags: u64) -> i32;
            fn CVPixelBufferGetBaseAddress(buffer: *mut c_void) -> *const u8;
        }

        let device = unsafe { MTLCreateSystemDefaultDevice() };
        if device.is_null() {
            eprintln!("Metal device unavailable; skipping native pixel validation");
            return;
        }
        unsafe { CFRelease(device) };
        let mut metal = MetalGpuCompositor::new().expect("pipelines on the available Metal device");
        assert!(metal.reset(16, 16));
        assert!(metal.create_surface(1, 16, 16));
        assert!(metal.map_surface_scaled(1, (0, 0), (16, 16)));
        assert!(
            metal.end_frame().is_none(),
            "a newly mapped surface has no content"
        );

        let patch = |left| ExclusiveRectangle {
            left,
            top: 0,
            right: left + 1,
            bottom: 1,
        };
        assert!(metal.apply_rgba_region(1, &patch(0), &[10, 20, 30, 0], 4, (0, 0)));
        assert!(metal.apply_rgba_region(1, &patch(1), &[40, 50, 60, 0], 4, (0, 0)));
        let first = metal.end_frame().expect("first submitted texture");
        assert!(metal.apply_clearcodec(1, &patch(0), &[70, 80, 90, 255]));
        let next = metal.end_frame().expect("second submitted texture");
        let read = |frame: &dyn ironrdp_egfx::gpu::GpuPresentedFrame| {
            assert!(frame.wait_ready());
            let buffer = frame
                .as_any()
                .downcast_ref::<MetalPresentedFrame>()
                .unwrap()
                .raw_pixel_buffer() as usize as *mut c_void;
            assert_eq!(unsafe { CVPixelBufferLockBaseAddress(buffer, 1) }, 0);
            let mut first_row = [0; 8];
            let base = unsafe { CVPixelBufferGetBaseAddress(buffer) };
            assert!(!base.is_null());
            first_row.copy_from_slice(unsafe { std::slice::from_raw_parts(base, 8) });
            assert_eq!(unsafe { CVPixelBufferUnlockBaseAddress(buffer, 1) }, 0);
            first_row
        };
        assert_eq!(read(&*next), [70, 80, 90, 255, 60, 50, 40, 255]);
        assert_eq!(read(&*first), [30, 20, 10, 255, 60, 50, 40, 255]);
    }
}
