# Local IronRDP patches

The vendored IronRDP crates are based on upstream
[IronRDP 85e88c2](https://github.com/Devolutions/IronRDP/commit/85e88c2424d8c36407f81540cc1f3cf8d3436a7d).
The crate manifests pin the exact same Git revision for all non-vendored
IronRDP crates so every crate shares identical protocol types. Licenses and
third-party notices are preserved in each vendored crate directory.

## Patch series (`rust/vendor/patches/`)

Each vendored crate's diff against upstream `85e88c2` (excluding standalone
`Cargo.toml` manifest adaptation) is also exported as a clean, reviewable
unified patch under `rust/vendor/patches/` to facilitate upstream PRs and
future IronRDP rebases:

1. `0001-ironrdp-graphics-clearcodec-coverage-and-progressive-scratch.patch`
   - Explicit ClearCodec pixel coverage convention so glyph cache hits preserve
     original coverage instead of importing a previous surface's background
     (fixes black-block artifacts).
   - Reuses ClearCodec and Progressive scratch storage and preserves valid
     Progressive tiles when another tile fails to decode.
2. `0002-ironrdp-egfx-compositor-gpu-hooks-and-avc-direct.patch`
   - Retains untouched ClearCodec pixels, reports missing cache entries, and
     reports exact remaining EGFX bytes in `FrameAcknowledge`.
   - Direct AVC420 YUV→RGBA decoding from borrowed OpenH264 planes and direct
     output blitting into an opaque framebuffer with deferred ordered ACKs.
   - Adds `ironrdp_egfx::gpu` (`HwVideoFrame`, `GpuPresentedFrame`,
     `GpuCompositor`) and `H264Decoder::decode_hw` hooks so hardware-decoded
     AVC420 / AVC444 / AVC444v2 and mixed EGFX surface commands can composite
     directly on the GPU with automatic CPU fallback.
   - Adds `GraphicsPipelineClient::request_quality_reset` for in-channel
     V10.3–V10.7 `AVC_THIN_CLIENT` / `SMALL_CACHE` adaptive quality switching.
3. `0003-ironrdp-egfx-native-hw-decoders-and-gpu-compositors.patch`
   - Hardware H.264 decoders: Media Foundation + D3D11 (Windows), VideoToolbox
     (macOS), and runtime-loaded FFmpeg VA-API (Linux).
   - Zero-readback GPU EGFX compositors:
     - macOS `MetalGpuCompositor` (VideoToolbox NV12 `CVPixelBuffer` → Metal
       compute shaders → pooled IOSurface-backed BGRA `CVPixelBuffer`).
     - Windows `D3D11GpuCompositor` (shared multithreaded `ID3D11Device` with
       Media Foundation → HLSL compute shaders → triple-buffered
       `D3D11_RESOURCE_MISC_SHARED` DXGI output ring + `ID3D11Fence`).
4. `0004-ironrdp-session-direct-blit-and-gdi-caches.patch`
   - Direct opaque RGBA32 blitting from EGFX into `DecodedImage` and bypass of
     CPU draining when a `GpuCompositor` is active.
   - Classic MS-RDPEGDI drawing order decoder & renderer (`gdi.rs`) with
     memory-bounded `BitmapCache` / `BitmapCacheRev2` (32 MiB), `GlyphCache` +
     fragment cache (8 MiB), `OffscreenBitmapCache` (16 MiB), and primary /
     secondary / alternate-secondary orders (`DstBlt`, `PatBlt` with solid /
     hatched / 8×8 monochrome brushes, `ScrBlt`, `LineTo`, `Polyline`,
     `OpaqueRect`, `MultiOpaqueRect`, `MemBlt`, `FastIndex`, `FastGlyph`,
     `GlyphIndex`, `SwitchSurface`, `CreateOffscreenBitmap`, `FrameMarker`),
     reset cleanly on session reactivation.
   - Exposes `ActiveStage::prepare_fast_path_during_reactivation` and
     `ActiveStage::decompress_share_data` so bulk decompression history stays
     synchronized, compressed reactivation/finalization PDUs (such as xrdp's)
     decode cleanly, and post-`DemandActive` cache-populating orders (e.g.
     `CacheGlyph` / `CacheBitmap`) replay after reactivation.
5. `0005-ironrdp-connector-gdi-cache-capabilities.patch`
   - Adds opt-in `Config::enable_gdi_caches` (default `false`) to advertise
     classic MS-RDPEGDI `Order`, `BitmapCacheRev2`, `GlyphCache` (`Full`), and
     `OffscreenBitmapCache` capabilities for non-EGFX servers.
6. `0006-ironrdp-rdpeudp-tokio-pinned-tls-config.patch`
   - Allows supplying a complete client `rustls::ClientConfig` so PagaShell pins
     the UDP multitransport TLS handshake to the verified primary TCP leaf
     certificate.
   - Exposes lock-free `UdpTransport::stats()` (`UdpTransportStats`) for real-time
     smoothed RTT and packet retransmission telemetry.
7. `0007-vnc-rs-apple-ard-and-macos-screen-sharing.patch` (based on `vnc-rs 0.6.0`)
   - Negotiates `RFB 003.889` (macOS Screen Sharing) as RFB 3.8 instead of
     downgrading to RFB 3.3, and detects Apple servers for native Option/Command
     modifier mapping.
   - Implements Apple Remote Desktop Security Type `30` (Diffie-Hellman + MD5 +
     AES-128-ECB) with fixed-width big-endian zero padding, random credential
     padding, and graceful handling of immediate EOF after `SecurityResult = 1`.
   - Keeps native 32-bit true-color server pixel formats (LE BGRA / BE xRGB)
     without forcing `SetPixelFormat`, safely skips `SetColorMapEntries`, and
     raises the framebuffer pixel cap to 24M pixels for 5K/6K Retina displays.
   - Replaces per-byte ZRLE zlib decompression with a reusable 32 KiB buffered
     `ZlibReader`, coalesces multi-tile ZRLE rectangles into a single `RawImage`,
     adds opt-in `VncEvent::FrameComplete` & configurable output channel capacity,
     makes `VncClient::input`, `input_batch`, and `close` lock-free wrt
     `recv_event`, coalesces queued client socket writes in a 128 KiB I/O loop,
     adds dynamic mid-session `set_pixel_format` (including `PixelFormat::rgb565`
     and 16-bit cursor decoding), and preserves UTF-8 / ISO 8859-1 clipboard text.
8. `0008-ironrdp-session-preserve-server-error-info.patch`
   - Keeps the typed Set Error Info diagnostic in the active stage output so
     PagaShell can identify graphics failures during a display change.
9. `0009-ironrdp-egfx-track-observed-codecs.patch`
   - Tracks only the codec IDs on the wire since the last graphics reset, so a
     disconnect report can distinguish received codecs from negotiated support.
10. `0010-ironrdp-async-gpu-frames-and-decoder-recovery.patch`
    - Pools patch uploads and separates GPU completion from frame composition.
    - Holds D3D11 output slots until the frame consumer releases its lease.
    - Probes DXVA support and lets hardware decode failures request fresh output.
11. `0011-vnc-rs-reuse-frame-buffers.patch` (on the PagaShell `vnc-rs 0.6.0` snapshot)
    - Passes socket reads as `Bytes` and bounds pending chunks.
    - Recycles Raw and ZRLE rectangles within a two-buffer memory budget and
      decodes ZRLE tiles directly into their destination rows.
    - Emits opt-in per-update wire and encoding counters, with regressions for
      fragmented input, row layout, and buffer reuse.
12. `0012-vnc-rs-extended-encodings-and-updates.patch` (after patch 0011)
    - Adds Hextile, RFB Zlib, and 16-/32-bit Tight decoding in the negotiated
      pixel order, including a bounded JPEG decoder based on `zune-jpeg`.
    - Adds live encoding priorities and compression/quality hints, plus
      ContinuousUpdates and Fence negotiation, messages, and frame counters.
13. `0013-ironrdp-egfx-avc420-region-conversion.patch` (after patch 0010)
    - Keeps OpenH264 picture decoding and reference management intact. For
      sparse AVC420 updates, converts only the affected 2×2 chroma samples
      to RGBA with the original frame pitch. Other decoders retain the
      full-picture default. Empty or dense region lists use full conversion.
14. `0014-vnc-rs-zrle-indexed-rows.patch` (after patch 0012)
    - Expands packed palette bytes into groups of eight, four or two pixels
      at the negotiated pixel width. Validates every used index and skips
      low padding bits at row ends, including partial right-edge tiles. Shares
      fixed-width pixel fill and indexed expansion in the codec module.
15. `0015-ironrdp-session-sparse-bitmaps.patch` (after patch 0004)
    - Preserves separate regions in fast-path and slow-path bitmap updates.
      Merges consecutive runs without filling gaps, bounds damage output to
      1,024 entries per update and shares the padded and unpadded raw decoder.
16. `0016-vnc-rs-tight-hextile-pixels.patch` (after patch 0014)
    - Uses the shared fill and palette routines for Tight and Hextile.
      Expands Tight compact RGB directly from the inflate buffer in bounded
      spans, retaining the four persistent streams and negotiated byte order.
17. `0017-ironrdp-planar-pixels.patch` (after patches 0013 and 0015)
    - Expands RDP6 plane runs into bounded scanlines and interleaves the
      planes directly into opaque RGBA for classic updates, GDI caches and
      EGFX. Preserves the RGB24 API, source stride, subsampling and row order.
18. `0018-vnc-rs-zrle-runs.patch` (after patch 0016)
    - Decodes plain and indexed runs into destination rows at the negotiated
      pixel width. Reads a compact pixel and its first length byte together,
      including across a refill. Rejects runs that cross tile boundaries.
19. `0019-ironrdp-egfx-avc444-rows.patch` (after patch 0017)
    - Reconstructs AVC444 and AVC444v2 chroma in groups of columns, filters
      even rows before RGB conversion, and shares the session's bounded AVC
      output buffer. Preserves cropped edge samples and the hardware path.
20. `0020-ironrdp-egfx-scroll-and-fill.patch` (after patch 0019)
    - Moves a single scroll in overlap-safe order and reads across surfaces
      with the source pitch. Multiple destinations on the same surface retain
      a bounded snapshot. Fills clipped RGBA spans one row at a time.
21. `0021-vnc-rs-solid-rectangles.patch` (after patch 0018)
    - Adds opt-in 32-bit `VncEvent::Fill` for Tight, Hextile and ZRLE.
      Materializes deferred solid tiles on the first mixed tile, preserving
      palette, foreground, stream state, wire counters and event order.
22. `0022-ironrdp-planar-desktop-rows.patch` (after patch 0017)
    - Validates all RDP6 planes and destination bounds before interleaving
      into a pitched RGBA desktop. Preserves the buffered path for software
      cursors and other formats. Recognizes previously validated zero-delta
      scanlines by exact encoded bytes within one plane.
23. `0023-ironrdp-gdi-blits.patch` (after patch 0017)
    - Shares cached and offscreen bitmap storage. Copies screen rows in
      overlap-safe order, preserving the distinct missing-source behavior of
      ScrBlt and MemBlt. Compares all 256 raster operations with an immutable
      source and checks offscreen self-copy and delta-encoded orders.
24. `0024-ironrdp-session-image-clone.patch` (after patch 0022)
    - Allows an in-process texture upload to hold the decoded image. An
      outstanding upload after a timeout keeps its own snapshot when the
      session next writes to the image.
25. `0025-vnc-rs-pixel-payload-start.patch` (after patch 0021)
    - Adds an opt-in event after the validated header of a single pixel
      rectangle above a configurable size threshold. CopyRect, metadata and
      multi-rectangle updates are excluded. FrameComplete still follows all
      decoded pixels and remains the boundary for changing pixel format.

## Local `netstack-smoltcp` patches (`rust/vendor/netstack-smoltcp/`)

Vendored from upstream `netstack-smoltcp 0.2.5` (MIT license preserved in-tree)
for the `pagashell-tun-helper` workspace member (`rust/virtual_adapter/`):

- `src/tcp.rs`: guards against closing a newly accepted `TcpSocket` while still
  in `SynReceived`, avoiding early-close stalls when clients pipeline or close
  rapidly.
- `src/udp.rs`: skips malformed IP/UDP frames cleanly inside the TUN receive
  loop instead of aborting UDP forwarding.

## Testing & rebasing

Regression tests in `rust/src/desktop.rs`, `rust/src/rdp.rs`,
`rust/vendor/ironrdp-egfx`, and `rust/vendor/ironrdp-egfx-native` verify
ClearCodec coverage, EGFX H.264/AVC444/Progressive/ACKs, Metal GPU composition,
classic GDI caches/orders, and capability negotiation. When rebasing onto a
newer IronRDP commit, apply or drop merged patches from `rust/vendor/patches/`,
update all vendored `Cargo.toml` manifests to the new commit hash together, and
refresh `rust/Cargo.lock`.

The ignored `benchmark_4k_zrle` test in `vnc-rs` measures decoding into a
rectangle buffer using a synthetic 3840×2160 update. Run it in release mode
with `-- --ignored --nocapture`. Set `VNC_ZRLE_BENCH_FIXTURE` to a scratch file
to save the compressed input on the first run and feed the same bytes to later
runs, including a run with `--features flate2/zlib-rs` on the vendor manifest.

On the development Mac, 25 samples of the same 17.8 MB packet gave the
following timings (ms). These cover decoding and the buffer handoff.

| Decoder | P50 | P95 |
|---|---:|---:|
| Previous decoder with miniz_oxide | 73.23 | 74.35 |
| Direct rows and buffer reuse with miniz_oxide | 37.48 | 41.28 |
| Direct rows and buffer reuse with zlib-rs 0.6.9 | 39.50 | 40.02 |

These figures compare standalone builds. Check Cargo feature unification
before comparing with an application build. On the tested arm64 macOS target,
`winscard` enables `flate2/zlib` and the application uses the system zlib.
Use `--features flate2/zlib` in the standalone benchmark for that comparison.
