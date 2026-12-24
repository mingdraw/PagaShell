//! RDP desktop configuration, image limits, and certificate review.
use std::sync::{Arc, LazyLock};

use anyhow::{bail, Result};
use ironrdp::connector::{self, Credentials};
use ironrdp::pdu;
use ironrdp::pdu::rdp::server_error_info::{ErrorInfo, RdpSpecificCode};
use ironrdp::session::image::DecodedImage;
use tokio_rustls::rustls;

#[derive(Debug, Clone, Copy)]
pub(crate) struct ServerDisconnect(pub ErrorInfo);

impl ServerDisconnect {
    pub fn graphics_error_code(self) -> Option<u32> {
        match self.0 {
            ErrorInfo::RdpSpecificCode(
                code @ (RdpSpecificCode::GraphicsSubsystemResetFailed
                | RdpSpecificCode::GraphicsSubsystemFailed),
            ) => Some(code as u32),
            _ => None,
        }
    }
}

impl std::fmt::Display for ServerDisconnect {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "RDP 服务器结束了会话：{}", self.0.description())?;
        if let Some(code) = self.graphics_error_code() {
            write!(f, " (0x{code:08X})")?;
        }
        Ok(())
    }
}

impl std::error::Error for ServerDisconnect {}

pub(crate) fn validate_desktop_size(width: u16, height: u16) -> Result<()> {
    if width == 0 || height == 0 || u32::from(width) * u32::from(height) > 16_777_216 {
        bail!("RDP 桌面尺寸超限");
    }
    Ok(())
}

pub(crate) fn new_image(size: connector::DesktopSize) -> Result<DecodedImage> {
    validate_desktop_size(size.width, size.height)?;
    Ok(DecodedImage::new_opaque_rgba(size.width, size.height))
}

pub(crate) fn bitmap_config(drawing_orders: bool) -> Result<connector::BitmapConfig> {
    Ok(connector::BitmapConfig {
        color_depth: 32,
        lossy_compression: true,
        codecs: pdu::rdp::capability_sets::client_codecs_capabilities(&[])
            .map_err(|e| anyhow::anyhow!(e))?,
        drawing_orders,
    })
}

pub(crate) fn config() -> connector::Config {
    use pdu::gcc::{ConnectionType, KeyboardType, RdpVersion};
    use pdu::rdp::capability_sets::{MajorPlatformType, RailSupportLevel};
    use pdu::rdp::client_info::{CompressionType, PerformanceFlags, TimezoneInfo};
    #[allow(deprecated)] // IronRDP 0.19 still requires enable_audio_playback in the struct literal.
    connector::Config {
        credentials: Credentials::UsernamePassword {
            username: String::new(),
            password: String::new(),
        },
        domain: None,
        // Offer TLS as well as NLA, matching the upstream client and MS-RDPBCGR.
        // Some Windows hosts reject a request that advertises only HYBRID modes.
        enable_tls: true,
        enable_credssp: true,
        enable_standard_rdp_security: false,
        desktop_size: connector::DesktopSize {
            width: 640,
            height: 480,
        },
        monitor_layout: None,
        desktop_scale_factor: 0,
        desktop_physical_size: None,
        desktop_orientation: None,
        device_scale_factor: None,
        monitor_extended_layout: None,
        relative_mouse_input: false,
        rdp_version: RdpVersion::V5_PLUS,
        keyboard_type: KeyboardType::IBM_ENHANCED,
        keyboard_subtype: 0,
        keyboard_layout: 0,
        keyboard_functional_keys_count: 12,
        connection_type: ConnectionType::Lan,
        ime_file_name: String::new(),
        dig_product_id: String::new(),
        bitmap: None,
        // Advertise the standard RDP 5.x+ client build (`2600` / `0x0A28` per
        // MS-RDPBCGR 2.2.1.3.2), matching `RdpVersion::V5_PLUS`. xrdp v0.9
        // checks `client_info->build <= 419` in `libxrdp_reset` and
        // `server_reset`, silently skipping DeactivateAll/DemandActive resizes
        // when `client_build` is 0, whereas a Windows 10 build (18363) paired
        // with `V5_PLUS` mismatches the negotiated protocol version on Windows.
        client_build: 2600,
        client_name: "PagaShell".into(),
        client_dir: "C:\\Windows\\System32\\mstscax.dll".into(),
        platform: if cfg!(target_os = "windows") {
            MajorPlatformType::WINDOWS
        } else if cfg!(target_os = "macos") {
            MajorPlatformType::MACINTOSH
        } else {
            MajorPlatformType::UNIX
        },
        enable_server_pointer: false,
        request_data: None,
        autologon: true,
        enable_audio_playback: false,
        audio_playback_mode: Some(connector::AudioPlaybackMode::Disabled),
        enable_audio_capture: false,
        redirect_multiple_audio_devices: false,
        compression_type: Some(CompressionType::K64),
        pointer_software_rendering: false,
        multitransport_flags: None,
        support_dyn_vc_gfx_protocol: false,
        performance_flags: PerformanceFlags::default(),
        hardware_id: None,
        license_cache: None,
        timezone_info: TimezoneInfo::default(),
        dynamic_time_zone: None,
        alternate_shell: String::new(),
        work_dir: String::new(),
        remote_application_mode: false,
        rail_support_level: RailSupportLevel::empty(),
    }
}

#[derive(Default, serde::Serialize, serde::Deserialize)]
pub(crate) struct ClientPreferences {
    pub keyboard_layout: Option<u32>,
    pub performance_mode: bool,
    #[serde(default)]
    pub audio_playback: bool,
    #[serde(default)]
    pub h264_hardware_decoding: bool,
    #[serde(default)]
    pub rdp_drive_mappings: Vec<crate::api::desktop::DesktopDriveMapping>,
    #[serde(default)]
    pub bitmap_cache: Option<crate::api::desktop::DesktopBitmapCache>,
}

impl ClientPreferences {
    pub fn apply_to(&self, config: &mut connector::Config) {
        use pdu::rdp::client_info::PerformanceFlags;
        config.audio_playback_mode = Some(if self.audio_playback {
            connector::AudioPlaybackMode::Client
        } else {
            connector::AudioPlaybackMode::Disabled
        });
        if let Some(layout) = self.keyboard_layout {
            config.keyboard_layout = layout;
        }
        if self.performance_mode {
            config.connection_type = pdu::gcc::ConnectionType::Wan;
            config.performance_flags |= PerformanceFlags::DISABLE_WALLPAPER
                | PerformanceFlags::DISABLE_FULLWINDOWDRAG
                | PerformanceFlags::DISABLE_MENUANIMATIONS
                | PerformanceFlags::DISABLE_THEMING
                | PerformanceFlags::DISABLE_CURSOR_SHADOW;
        }
    }
}

/// Collect PKI failures for explicit UI consent on this exact TLS stream before
/// CredSSP. TLS handshake signatures remain mandatory and cannot be overridden.
#[derive(Debug)]
pub(crate) struct FingerprintVerifier {
    provider: Arc<rustls::crypto::CryptoProvider>,
    verifier: Option<Arc<rustls::client::WebPkiServerVerifier>>,
    error: std::sync::Mutex<Option<String>>,
}

impl FingerprintVerifier {
    pub(crate) fn new(provider: Arc<rustls::crypto::CryptoProvider>) -> Self {
        // Snapshot once; native roots include locally installed enterprise CAs.
        static ROOTS: LazyLock<Arc<rustls::RootCertStore>> = LazyLock::new(|| {
            let mut roots = rustls::RootCertStore::empty();
            roots.add_parsable_certificates(rustls_native_certs::load_native_certs().certs);
            Arc::new(roots)
        });
        Self::with_roots(provider, ROOTS.clone())
    }

    fn with_roots(
        provider: Arc<rustls::crypto::CryptoProvider>,
        roots: Arc<rustls::RootCertStore>,
    ) -> Self {
        let verifier =
            rustls::client::WebPkiServerVerifier::builder_with_provider(roots, provider.clone())
                .build()
                .ok();
        Self {
            provider,
            verifier,
            error: std::sync::Mutex::new(None),
        }
    }

    pub(crate) fn certificate_error(&self) -> Option<String> {
        self.error.lock().unwrap().clone()
    }
}

impl rustls::client::danger::ServerCertVerifier for FingerprintVerifier {
    fn verify_server_cert(
        &self,
        cert: &rustls::pki_types::CertificateDer<'_>,
        intermediates: &[rustls::pki_types::CertificateDer<'_>],
        name: &rustls::pki_types::ServerName<'_>,
        ocsp: &[u8],
        now: rustls::pki_types::UnixTime,
    ) -> std::result::Result<rustls::client::danger::ServerCertVerified, rustls::Error> {
        let error = match &self.verifier {
            None => Some("trustStoreUnavailable"),
            Some(verifier) => {
                use rustls::CertificateError as Cert;
                match verifier.verify_server_cert(cert, intermediates, name, ocsp, now) {
                    Ok(_) => None,
                    Err(rustls::Error::InvalidCertificate(error)) => Some(match error {
                        Cert::UnknownIssuer => "unknownIssuer",
                        Cert::Expired | Cert::ExpiredContext { .. } => "expired",
                        Cert::NotValidYet | Cert::NotValidYetContext { .. } => "notValidYet",
                        Cert::NotValidForName | Cert::NotValidForNameContext { .. } => {
                            "nameMismatch"
                        }
                        _ => "invalidCertificate",
                    }),
                    Err(_) => Some("invalidCertificate"),
                }
            }
        };
        *self.error.lock().unwrap() = error.map(str::to_owned);
        Ok(rustls::client::danger::ServerCertVerified::assertion())
    }
    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &rustls::pki_types::CertificateDer<'_>,
        dss: &rustls::DigitallySignedStruct,
    ) -> std::result::Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(
            message,
            cert,
            dss,
            &self.provider.signature_verification_algorithms,
        )
    }
    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &rustls::pki_types::CertificateDer<'_>,
        dss: &rustls::DigitallySignedStruct,
    ) -> std::result::Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(
            message,
            cert,
            dss,
            &self.provider.signature_verification_algorithms,
        )
    }
    fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
        self.provider
            .signature_verification_algorithms
            .supported_schemes()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rustls::client::danger::ServerCertVerifier;
    use std::time::Duration;

    #[test]
    fn performance_mode_requests_all_expensive_visuals_disabled() {
        use pdu::rdp::client_info::PerformanceFlags;

        let mut config = super::config();
        // Do not let IronRDP's current defaults mask an incomplete request.
        config.performance_flags = PerformanceFlags::ENABLE_FONT_SMOOTHING;
        super::ClientPreferences {
            performance_mode: true,
            ..Default::default()
        }
        .apply_to(&mut config);
        assert_eq!(
            config.performance_flags,
            PerformanceFlags::ENABLE_FONT_SMOOTHING
                | PerformanceFlags::DISABLE_WALLPAPER
                | PerformanceFlags::DISABLE_FULLWINDOWDRAG
                | PerformanceFlags::DISABLE_MENUANIMATIONS
                | PerformanceFlags::DISABLE_THEMING
                | PerformanceFlags::DISABLE_CURSOR_SHADOW
        );
    }

    #[test]
    fn certificate_validation_reports_failures_for_ui_consent() {
        let certificate = |from, to| {
            let mut params = rcgen::CertificateParams::new(vec!["windows.test".into()]).unwrap();
            params.not_before = rcgen::date_time_ymd(from, 1, 1);
            params.not_after = rcgen::date_time_ymd(to, 1, 1);
            params
                .self_signed(&rcgen::KeyPair::generate().unwrap())
                .unwrap()
        };
        let cert = certificate(2010, 2040);
        let mut roots = rustls::RootCertStore::empty();
        roots.add(cert.der().clone()).unwrap();
        let verifier = FingerprintVerifier::with_roots(
            Arc::new(rustls::crypto::aws_lc_rs::default_provider()),
            Arc::new(roots),
        );
        let now = rustls::pki_types::UnixTime::since_unix_epoch(Duration::from_secs(1_577_836_800));
        let check = |cert: &rustls::pki_types::CertificateDer<'_>, name: &str| {
            verifier
                .verify_server_cert(cert, &[], &name.to_owned().try_into().unwrap(), &[], now)
                .unwrap();
            verifier.certificate_error()
        };
        assert_eq!(check(cert.der(), "windows.test"), None);
        assert_eq!(
            check(cert.der(), "other.test").as_deref(),
            Some("nameMismatch")
        );
        assert_eq!(
            check(certificate(2000, 2001).der(), "windows.test").as_deref(),
            Some("expired")
        );
        assert_eq!(
            check(certificate(2030, 2040).der(), "windows.test").as_deref(),
            Some("notValidYet")
        );
        let mut untrusted = rcgen::CertificateParams::new(vec!["windows.test".into()]).unwrap();
        untrusted
            .distinguished_name
            .push(rcgen::DnType::CommonName, "untrusted issuer");
        let untrusted = untrusted
            .self_signed(&rcgen::KeyPair::generate().unwrap())
            .unwrap();
        assert_eq!(
            check(untrusted.der(), "windows.test").as_deref(),
            Some("unknownIssuer")
        );
        // A successful later validation must clear an earlier failure.
        assert_eq!(check(cert.der(), "windows.test"), None);
        assert!(!verifier.supported_verify_schemes().is_empty());
        let missing_roots = FingerprintVerifier::with_roots(
            Arc::new(rustls::crypto::aws_lc_rs::default_provider()),
            Arc::new(rustls::RootCertStore::empty()),
        );
        missing_roots
            .verify_server_cert(
                cert.der(),
                &[],
                &"windows.test".try_into().unwrap(),
                &[],
                now,
            )
            .unwrap();
        assert_eq!(
            missing_roots.certificate_error().as_deref(),
            Some("trustStoreUnavailable")
        );
    }

    #[test]
    fn gdi_caches_capability_flag_toggles_order_bitmap_glyph_and_offscreen_caps() {
        use ironrdp::connector::connection_activation::ConnectionActivationSequence;
        use ironrdp::connector::Sequence as _;
        use ironrdp::core::{decode, encode_vec, WriteBuf};
        use ironrdp::pdu::mcs::{McsMessage, SendDataIndication};
        use ironrdp::pdu::rdp::capability_sets::{
            CapabilitySet, ClientConfirmActive, DemandActive, GlyphSupportLevel, OrderSupportIndex,
            ServerDemandActive,
        };
        use ironrdp::pdu::rdp::headers::{ShareControlHeader, ShareControlPdu};
        use ironrdp::pdu::x224::X224;

        let run_exchange = |enable_gdi_caches: bool| -> ClientConfirmActive {
            let mut cfg = config();
            cfg.bitmap = Some(bitmap_config(enable_gdi_caches).unwrap());
            let mut seq = ConnectionActivationSequence::new(cfg, 1003, 1001);
            let demand = ShareControlHeader {
                share_control_pdu: ShareControlPdu::ServerDemandActive(ServerDemandActive {
                    pdu: DemandActive {
                        source_descriptor: "RDP".into(),
                        capability_sets: vec![],
                    },
                }),
                pdu_source: 1001,
                share_id: 1,
            };
            let sdi = SendDataIndication {
                initiator_id: 1001,
                channel_id: 1003,
                user_data: encode_vec(&demand).unwrap().into(),
            };
            let demand_bytes = encode_vec(&X224(sdi)).unwrap();
            let mut reply_buf = WriteBuf::new();
            seq.step(&demand_bytes, None, &mut reply_buf).unwrap();
            let McsMessage::SendDataRequest(sdr) =
                decode::<X224<McsMessage<'_>>>(reply_buf.filled())
                    .unwrap()
                    .0
            else {
                panic!("expected SendDataRequest");
            };
            let header: ShareControlHeader = decode(&sdr.user_data).unwrap();
            let ShareControlPdu::ClientConfirmActive(confirm) = header.share_control_pdu else {
                panic!("expected ClientConfirmActive");
            };
            confirm
        };

        let enabled = run_exchange(true);
        let caps = &enabled.pdu.capability_sets;
        assert!(caps
            .iter()
            .any(|c| matches!(c, CapabilitySet::BitmapCacheRev2(bc) if bc.num_cell_caches == 3)));
        assert!(caps.iter().any(|c| matches!(
            c,
            CapabilitySet::GlyphCache(gc) if gc.glyph_support_level == GlyphSupportLevel::Full
        )));
        assert!(caps.iter().any(|c| matches!(
            c,
            CapabilitySet::OffscreenBitmapCache(oc) if oc.is_supported && oc.cache_size == 7680
        )));
        let mut order = caps
            .iter()
            .find_map(|c| match c {
                CapabilitySet::Order(o) => Some(o.clone()),
                _ => None,
            })
            .expect("Order capability set");
        assert!(order.get_support_flag(OrderSupportIndex::MemBlt));
        assert!(order.get_support_flag(OrderSupportIndex::ScrBlt));
        assert!(order.get_support_flag(OrderSupportIndex::LineTo));
        assert!(order.get_support_flag(OrderSupportIndex::Polyline));
        assert!(order.get_support_flag(OrderSupportIndex::Fast));
        assert!(order.get_support_flag(OrderSupportIndex::FastGlyph));
        assert!(order.get_support_flag(OrderSupportIndex::Index));

        let disabled = run_exchange(false);
        assert!(disabled
            .pdu
            .capability_sets
            .iter()
            .any(|c| matches!(c, CapabilitySet::BitmapCache(_))));
        assert!(disabled.pdu.capability_sets.iter().any(|c| matches!(
            c,
            CapabilitySet::GlyphCache(gc) if gc.glyph_support_level == GlyphSupportLevel::None
        )));
        assert!(disabled.pdu.capability_sets.iter().any(|c| matches!(
            c,
            CapabilitySet::OffscreenBitmapCache(oc) if !oc.is_supported
        )));
    }

    #[test]
    fn client_config_advertises_v5_plus_build_for_dynamic_resize() {
        // xrdp v0.9 skips DeactivateAll/DemandActive resizes when clientBuild <= 419,
        // while 2600 matches RdpVersion::V5_PLUS per MS-RDPBCGR 2.2.1.3.2.
        let cfg = config();
        assert_eq!(cfg.client_build, 2600);
        assert!(cfg.client_build > 419);
    }
}
