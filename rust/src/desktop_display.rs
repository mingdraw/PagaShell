use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{bail, Context, Result};
use ironrdp::displaycontrol::client::DisplayControlClient;
use ironrdp::dvc::DvcMessageBatch;
use ironrdp::session::ActiveStage;
use tokio::sync::oneshot;
use tokio::time::Instant;

// Some Windows servers do not apply layouts sent immediately after Caps.
// Start the grace period on the protocol event, independent of UI debounce.
const CAPS_SETTLE_TIME: Duration = Duration::from_millis(500);

pub(crate) struct ResizeRequest {
    pub width: u16,
    pub height: u16,
    pub reply: oneshot::Sender<Result<bool>>,
}

#[derive(Default)]
pub(crate) struct DisplayControl {
    limits: Arc<Mutex<Option<DisplayLimits>>>,
}

#[derive(Clone, Copy)]
struct DisplayLimits {
    max_area: u64,
    resize_ready_at: Instant,
}

pub(crate) enum PreparedResize {
    WaitingForCaps,
    WaitUntil(Instant),
    Ready(Result<DvcMessageBatch>),
}

impl DisplayControl {
    pub fn client(&self) -> DisplayControlClient {
        let limits = self.limits.clone();
        DisplayControlClient::new(move |caps| {
            *limits.lock().expect("display limits") = Some(DisplayLimits {
                max_area: caps.max_monitor_area(),
                resize_ready_at: Instant::now() + CAPS_SETTLE_TIME,
            });
            Ok(Vec::new())
        })
    }

    pub fn validate_size(width: u16, height: u16) -> Result<()> {
        if !(200..=8192).contains(&width)
            || !(200..=8192).contains(&height)
            || !width.is_multiple_of(2)
        {
            bail!("无效的 RDP 分辨率");
        }
        crate::rdp::validate_desktop_size(width, height)
    }

    fn validate_server_limit(max_area: u64, width: u16, height: u16) -> Result<()> {
        Self::validate_size(width, height)?;
        if u64::from(width) * u64::from(height) > max_area {
            bail!("远端不支持所选分辨率，请选择较小的尺寸");
        }
        Ok(())
    }

    pub fn prepare_resize(
        &self,
        stage: &mut ActiveStage,
        width: u16,
        height: u16,
        now: Instant,
    ) -> PreparedResize {
        if stage.display_control_ready() != Some(true) {
            return PreparedResize::WaitingForCaps;
        }
        let Some(limits) = *self.limits.lock().expect("display limits") else {
            return PreparedResize::WaitingForCaps;
        };
        if let Err(error) = Self::validate_server_limit(limits.max_area, width, height) {
            return PreparedResize::Ready(Err(error));
        }
        if now < limits.resize_ready_at {
            return PreparedResize::WaitUntil(limits.resize_ready_at);
        }
        // The layout describes the viewport. Leave physical monitor size and
        // DPI unspecified so that resizing does not change the remote scale.
        stage
            .prepare_resize(u32::from(width), u32::from(height), None, None)
            .map_or(PreparedResize::WaitingForCaps, |result| {
                PreparedResize::Ready(result.context("RDP 分辨率请求编码失败"))
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ironrdp::core::encode_vec;
    use ironrdp::displaycontrol::pdu::{DisplayControlCapabilities, DisplayControlPdu};

    #[test]
    fn resize_enforces_protocol_limits_and_client_pixel_budget() {
        for (width, height) in [
            (0, 800),
            (1281, 800),
            (8194, 200),
            (200, 8193),
            (8192, 8192),
        ] {
            assert!(DisplayControl::validate_size(width, height).is_err());
        }
        assert!(DisplayControl::validate_size(3840, 2160).is_ok());
    }

    #[test]
    fn resize_waits_for_caps_and_grace_period_then_encodes_the_layout() {
        use ironrdp::core::decode;
        use ironrdp::dvc::pdu::{CreateRequestPdu, DataPdu, DrdynvcDataPdu, DrdynvcServerPdu};
        use ironrdp::dvc::DrdynvcClient;
        use ironrdp::session::ActiveStageBuilder;
        use ironrdp::svc::{StaticChannelSet, SvcProcessor};

        let display = DisplayControl::default();
        let mut drdynvc = DrdynvcClient::new().with_dynamic_channel(display.client());
        let create = DrdynvcServerPdu::Create(CreateRequestPdu::new(
            7,
            ironrdp::displaycontrol::CHANNEL_NAME.to_owned(),
        ));
        drdynvc.process(&encode_vec(&create).unwrap()).unwrap();

        let mut static_channels = StaticChannelSet::new();
        static_channels.insert(drdynvc);
        static_channels.attach_channel_id(std::any::TypeId::of::<DrdynvcClient>(), 1004);
        let mut stage = ActiveStageBuilder {
            static_channels,
            user_channel_id: 1001,
            io_channel_id: 1003,
            message_channel_id: None,
            share_id: 1,
            compression_type: None,
            enable_server_pointer: false,
            pointer_software_rendering: false,
        }
        .build();

        let before_caps = Instant::now();
        assert!(matches!(
            display.prepare_resize(&mut stage, 1366, 768, before_caps),
            PreparedResize::WaitingForCaps
        ));
        let caps = DisplayControlPdu::Caps(DisplayControlCapabilities::new(1, 1920, 1080).unwrap());
        let caps_data = DrdynvcServerPdu::Data(DrdynvcDataPdu::Data(DataPdu::new(
            7,
            encode_vec(&caps).unwrap(),
        )));
        stage
            .get_svc_processor_mut::<DrdynvcClient>()
            .unwrap()
            .process(&encode_vec(&caps_data).unwrap())
            .unwrap();
        assert!(matches!(
            display.prepare_resize(&mut stage, 2560, 1440, before_caps),
            PreparedResize::Ready(Err(_))
        ));
        let PreparedResize::WaitUntil(ready_at) =
            display.prepare_resize(&mut stage, 1366, 768, before_caps)
        else {
            panic!("layout must wait after CAPS");
        };
        assert!(ready_at - before_caps >= CAPS_SETTLE_TIME);
        assert!(matches!(
            display.prepare_resize(&mut stage, 1366, 768, ready_at - Duration::from_millis(1)),
            PreparedResize::WaitUntil(_)
        ));
        let PreparedResize::Ready(Ok(batch)) =
            display.prepare_resize(&mut stage, 1366, 768, ready_at)
        else {
            panic!("layout must be ready after the grace period");
        };
        assert_eq!(batch.channel_id(), 7);
        let dvc_bytes = batch.messages()[0].encode_unframed_pdu().unwrap();
        // Skip DVC Data header (cbId=1 byte channel_id + 1 byte cmd = 2 bytes).
        let DisplayControlPdu::MonitorLayout(layout) = decode(&dvc_bytes[2..]).unwrap() else {
            panic!("expected DISPLAYCONTROL_MONITOR_LAYOUT_PDU");
        };
        let monitor = &layout.monitors()[0];
        assert_eq!(monitor.dimensions(), (1366, 768));
        assert_eq!(monitor.desktop_scale_factor(), None);
        assert_eq!(monitor.device_scale_factor(), None);
        assert_eq!(monitor.physical_dimensions(), None);
    }
}
