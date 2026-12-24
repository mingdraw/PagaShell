use crate::desktop_network::{QualityTier, QUALITY_MODE_LOW};
use ::vnc::{EncodingHints, PixelFormat, VncEncoding};

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) struct WireQuality {
    pub(super) format: PixelFormat,
    pub(super) hints: EncodingHints,
    order: [VncEncoding; 4],
}

impl WireQuality {
    pub(super) fn new(
        native: PixelFormat,
        apple: bool,
        tier: QualityTier,
        mode: u8,
        observed_jpeg: bool,
    ) -> Self {
        use VncEncoding::{Hextile, Tight, Zlib, Zrle};
        // Keep the explicit Smooth preset as RGB565. Auto avoids asking Apple
        // Screen Sharing to convert its native pixels just to save bandwidth.
        let rgb565 =
            tier == QualityTier::Low && (mode == QUALITY_MODE_LOW || (!apple && !observed_jpeg));
        let prefer_tight = !apple || (observed_jpeg && !rgb565 && tier != QualityTier::High);
        let order = if prefer_tight {
            [Tight, Zrle, Zlib, Hextile]
        } else {
            // Defaults for servers identified by the Apple RFB handshake. These
            // are preferences, not claims about codec support or measured speed.
            match tier {
                QualityTier::High => [Zrle, Hextile, Zlib, Tight],
                QualityTier::Balanced => [Zlib, Zrle, Hextile, Tight],
                QualityTier::Low => [Hextile, Zlib, Zrle, Tight],
            }
        };
        let (compression, jpeg) = match tier {
            QualityTier::High => (2, 9),
            QualityTier::Balanced => (if apple { 1 } else { 3 }, 6),
            QualityTier::Low => (if apple { 1 } else { 3 }, 3),
        };
        Self {
            format: if rgb565 {
                PixelFormat::rgb565()
            } else {
                native
            },
            order,
            hints: EncodingHints {
                compression: Some(compression),
                jpeg_quality: (!rgb565).then_some(jpeg),
            },
        }
    }

    pub(super) fn encodings(self) -> Vec<VncEncoding> {
        use VncEncoding::*;
        self.order
            .into_iter()
            .chain([
                CopyRect,
                Raw,
                CursorPseudo,
                DesktopSizePseudo,
                ExtendedDesktopSizePseudo,
                LastRectPseudo,
                ExtendedClipboardPseudo,
                // This probes support only. Capture requires a separate Enable,
                // which the toolbar can also send later on a muted connection.
                QemuAudioPseudo,
                FencePseudo,
                ContinuousUpdatesPseudo,
            ])
            .collect()
    }

    pub(super) fn encoding_preferences_changed(self, active: Self) -> bool {
        self.order != active.order || self.hints != active.hints
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::desktop_network::QUALITY_MODE_AUTO;

    #[test]
    fn auto_lowers_observed_jpeg_quality_and_preserves_apple_native_pixels() {
        let native = PixelFormat::bgra();
        let auto = |apple, jpeg| {
            WireQuality::new(native, apple, QualityTier::Low, QUALITY_MODE_AUTO, jpeg)
        };
        assert_eq!(auto(false, false).format, PixelFormat::rgb565());
        assert_eq!(auto(false, true).format, native);
        assert_eq!(auto(false, true).hints.jpeg_quality, Some(3));
        assert_eq!(auto(true, false).format, native);
        assert_eq!(auto(true, false).encodings()[0], VncEncoding::Hextile);
        assert_eq!(auto(true, true).encodings()[0], VncEncoding::Tight);
        let manual = WireQuality::new(native, true, QualityTier::Low, QUALITY_MODE_LOW, true);
        assert_eq!(manual.format, PixelFormat::rgb565());
        assert_eq!(manual.hints.jpeg_quality, None);
    }
}
