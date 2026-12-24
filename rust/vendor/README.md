# Local dependency patches

## IronRDP 0.19.0

The client uses [IronRDP 0.19.0](https://docs.rs/crate/ironrdp/0.19.0) from
crates.io. The individual crates have independent version numbers. Cargo.lock
pins the full set. Cargo.toml overrides the three shared graphics and session
crates under `[patch.crates-io]` and uses path dependencies for the native
decoder and UDP transport.

The published connector handles SSPI 0.24, CredSSP and cache negotiation.
The session uses upstream drawing orders, glyph and bitmap caches, offscreen
surfaces and server error codes. Apply the negotiated drawing order color
depth after initial activation and each reactivation. IronRDP also handles
Annex B splitting, top-down RGBA planar decoding and UDP probe replies.

Each patch under [patches/](patches/) is relative to the matching published
crate's source under `crates/<name>/`. They apply independently. Standalone
manifests are maintained here separately, including dependency paths, native
build dependencies and the UDP driver's SHA-2 version.

| Source patch | PagaShell additions |
| --- | --- |
| [ironrdp-session 0.15.0](patches/ironrdp-session-0.15.0.patch) | Preserve compression history during reactivation, sparse bitmap damage, direct framebuffer updates and snapshots for asynchronous uploads. |
| [ironrdp-graphics 0.12.0](patches/ironrdp-graphics-0.12.0.patch) | Reuse ClearCodec and Progressive buffers, retain subcodec coverage and write bottom-up planar rows into pitched desktop memory. |
| [ironrdp-egfx 0.6.0](patches/ironrdp-egfx-0.6.0.patch) | Direct CPU and GPU compositing, regional AVC conversion, decoder recovery, codec tracking and frame acknowledgement feedback. |
| [ironrdp-egfx-native 0.3.0](patches/ironrdp-egfx-native-0.3.0.patch) | VideoToolbox and Metal, Media Foundation and D3D11, optional VA-API, plus native build integration. |
| [ironrdp-rdpeudp-tokio 0.4.0](patches/ironrdp-rdpeudp-tokio-0.4.0.patch) | Supply the TLS configuration bound to the primary connection's certificate and expose live transport statistics. |

## VNC patches

- `0007-vnc-rs-apple-ard-and-macos-screen-sharing.patch` (based on `vnc-rs 0.6.0`)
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
- `0011-vnc-rs-reuse-frame-buffers.patch` (on the PagaShell `vnc-rs 0.6.0` snapshot)
    - Passes socket reads as `Bytes` and bounds pending chunks.
    - Recycles Raw and ZRLE rectangles within a two-buffer memory budget and
      decodes ZRLE tiles directly into their destination rows.
    - Emits opt-in per-update wire and encoding counters, with regressions for
      fragmented input, row layout, and buffer reuse.
- `0012-vnc-rs-extended-encodings-and-updates.patch` (after patch 0011)
    - Adds Hextile, RFB Zlib, and 16-/32-bit Tight decoding in the negotiated
      pixel order, including a bounded JPEG decoder based on `zune-jpeg`.
    - Adds live encoding priorities and compression/quality hints, plus
      ContinuousUpdates and Fence negotiation, messages, and frame counters.
- `0014-vnc-rs-zrle-indexed-rows.patch` (after patch 0012)
    - Expands packed palette bytes into groups of eight, four or two pixels
      at the negotiated pixel width. Validates every used index and skips
      low padding bits at row ends, including partial right-edge tiles. Shares
      fixed-width pixel fill and indexed expansion in the codec module.
- `0016-vnc-rs-tight-hextile-pixels.patch` (after patch 0014)
    - Uses the shared fill and palette routines for Tight and Hextile.
      Expands Tight compact RGB directly from the inflate buffer in bounded
      spans, retaining the four persistent streams and negotiated byte order.
- `0018-vnc-rs-zrle-runs.patch` (after patch 0016)
    - Decodes plain and indexed runs into destination rows at the negotiated
      pixel width. Reads a compact pixel and its first length byte together,
      including across a refill. Rejects runs that cross tile boundaries.
- `0021-vnc-rs-solid-rectangles.patch` (after patch 0018)
    - Adds opt-in 32-bit `VncEvent::Fill` for Tight, Hextile and ZRLE.
      Materializes deferred solid tiles on the first mixed tile, preserving
      palette, foreground, stream state, wire counters and event order.
- `0025-vnc-rs-pixel-payload-start.patch` (after patch 0021)
    - Adds an opt-in event after the validated header of a single pixel
      rectangle above a configurable size threshold. CopyRect, metadata and
      multi-rectangle updates are excluded. FrameComplete still follows all
      decoded pixels and remains the boundary for changing pixel format.
- `0026-vnc-rs-qemu-audio.patch` (after patch 0025)
    - Discovers QEMU audio support with pseudo-encoding -259 and sends
      SetFormat, Enable and Disable on demand. A dedicated callback delivers
      bounded stereo PCM blocks and bells independently of frame consumption.
      Repeated standalone capability replies preserve pending video requests.

## Local `netstack-smoltcp` patches (`rust/vendor/netstack-smoltcp/`)

Vendored from upstream `netstack-smoltcp 0.2.5` (MIT license preserved in-tree)
for the `pagashell-tun-helper` workspace member (`rust/virtual_adapter/`):

- `src/tcp.rs`: guards against closing a newly accepted `TcpSocket` while still
  in `SynReceived`, avoiding early-close stalls when clients pipeline or close
  rapidly.
- `src/udp.rs`: skips malformed IP/UDP frames cleanly inside the TUN receive
  loop instead of aborting UDP forwarding.

## Testing & rebasing

Run `cargo test --workspace --locked` in `rust/` for the application and
virtual adapter. Vendor crates are excluded from the workspace. Run
`cargo test --manifest-path vendor/<name>/Cargo.toml --lib` for each
component. Enable `openh264-bundled` for EGFX and `rustls-aws-lc-rs` for
the UDP driver. Native tests require the corresponding host.

For an upgrade, compare each patch against the new published crate, drop
changes already present upstream and refresh the standalone manifests and
lockfile together. Verify each patch with `git apply --check` in a scratch
tree containing the pristine `crates/<name>/src/`, then apply it and compare
the resulting source and any native `build.rs` with this directory.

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
