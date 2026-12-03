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

Keep the existing miniz_oxide backend: zlib-rs did not offer a clear win on
this fixture.
