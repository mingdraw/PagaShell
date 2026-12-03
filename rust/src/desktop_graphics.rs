//! Keep graphics codec state serial without decoding on the I/O loop.
use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

use anyhow::{Context, Result};
use ironrdp::core::impl_as_any;
use ironrdp::dvc::{DvcClientProcessor, DvcMessage, DvcProcessor};
use ironrdp::pdu::{pdu_other_err, PduResult};
use ironrdp_egfx::client::GraphicsPipelineClient;
use tokio::task::JoinHandle;
use tokio::time::Instant;

const READ_AHEAD: usize = 4;
const QUEUED_BYTES: usize = 32 * 1024 * 1024;

enum Message {
    Start,
    Data(Vec<u8>),
    Close,
}

struct Command {
    channel: u32,
    message: Message,
}

#[derive(Default)]
struct Inbox {
    queue: VecDeque<Command>,
    bytes: usize,
}

/// DRDYNVC/Soft-Sync still own message assembly and routing on the session.
/// Their callbacks only enqueue complete, ordered EGFX messages.
#[derive(Clone, Default)]
pub(crate) struct GraphicsChannel(Arc<Mutex<Inbox>>);

impl_as_any!(GraphicsChannel);
impl DvcClientProcessor for GraphicsChannel {}

impl DvcProcessor for GraphicsChannel {
    fn channel_name(&self) -> &str {
        ironrdp_egfx::CHANNEL_NAME
    }

    fn start(&mut self, channel: u32) -> PduResult<Vec<DvcMessage>> {
        self.0.lock().unwrap().queue.push_back(Command {
            channel,
            message: Message::Start,
        });
        Ok(Vec::new())
    }

    fn process(&mut self, channel: u32, data: &[u8]) -> PduResult<Vec<DvcMessage>> {
        let mut inbox = self.0.lock().unwrap();
        if inbox.queue.len() >= 64 || data.len() > QUEUED_BYTES - inbox.bytes {
            return Err(pdu_other_err!(
                "RDP graphics decode queue capacity exceeded"
            ));
        }
        inbox.bytes += data.len();
        inbox.queue.push_back(Command {
            channel,
            message: Message::Data(data.to_vec()),
        });
        Ok(Vec::new())
    }

    fn close(&mut self, channel: u32) {
        self.0.lock().unwrap().queue.push_back(Command {
            channel,
            message: Message::Close,
        });
    }
}

struct Decoder {
    client: GraphicsPipelineClient,
    diagnostics: crate::desktop_diagnostics::GraphicsDiagnostics,
    open_channel: Option<u32>,
}

impl Drop for Decoder {
    fn drop(&mut self) {
        if let Some(channel) = self.open_channel.take() {
            self.client.close(channel);
        }
    }
}

pub(crate) struct Decoded {
    pub channel: u32,
    pub started: Instant,
    pub elapsed: std::time::Duration,
    pub replies: Vec<DvcMessage>,
}

type DecodeJob = (Decoder, Result<Decoded>);

enum Work {
    Blocking(JoinHandle<DecodeJob>),
    Inline(Option<Box<DecodeJob>>),
}

pub(crate) struct GraphicsDecode {
    ingress: GraphicsChannel,
    // Exactly one job owns this state while decoding. The session can keep
    // processing non-graphics PDUs, and gets it back to commit dirty spans.
    decoder: Option<Decoder>,
    work: Option<Work>,
    offload: bool,
}

impl GraphicsDecode {
    pub fn new(ingress: GraphicsChannel, client: GraphicsPipelineClient, offload: bool) -> Self {
        Self {
            ingress,
            decoder: Some(Decoder {
                client,
                diagnostics: crate::desktop_diagnostics::GraphicsDiagnostics::new(),
                open_channel: None,
            }),
            work: None,
            offload,
        }
    }

    pub fn idle(&self) -> bool {
        self.work.is_none() && self.ingress.0.lock().unwrap().queue.is_empty()
    }

    pub fn can_read(&self) -> bool {
        let inbox = self.ingress.0.lock().unwrap();
        (self.offload || self.work.is_none())
            && inbox.queue.len() < READ_AHEAD
            && inbox.bytes < QUEUED_BYTES / 2
    }

    #[cfg(test)]
    fn client(&self) -> Option<&GraphicsPipelineClient> {
        self.decoder.as_ref().map(|decoder| &decoder.client)
    }

    pub fn client_mut(&mut self) -> &mut GraphicsPipelineClient {
        &mut self
            .decoder
            .as_mut()
            .expect("graphics decode has committed")
            .client
    }

    pub fn start_next(&mut self) -> bool {
        if self.work.is_some() {
            return true;
        }
        let command = {
            let mut inbox = self.ingress.0.lock().unwrap();
            let Some(command) = inbox.queue.pop_front() else {
                return false;
            };
            if let Message::Data(data) = &command.message {
                inbox.bytes -= data.len();
            }
            command
        };
        let mut decoder = self
            .decoder
            .take()
            .expect("one graphics decode per session");
        let run = move || {
            let Command { channel, message } = command;
            let started = Instant::now();
            let replies = decoder.diagnostics.process(|| match message {
                Message::Start => {
                    decoder.open_channel = Some(channel);
                    decoder.client.start(channel)
                }
                Message::Data(data) => decoder.client.process(channel, &data),
                Message::Close => {
                    decoder.open_channel = None;
                    decoder.client.close(channel);
                    Ok(Vec::new())
                }
            });
            let elapsed = started.elapsed();
            (
                decoder,
                replies.map(|replies| Decoded {
                    channel,
                    started,
                    elapsed,
                    replies,
                }),
            )
        };
        self.work = Some(if self.offload {
            Work::Blocking(tokio::task::spawn_blocking(run))
        } else {
            Work::Inline(Some(Box::new(run())))
        });
        true
    }

    /// Cancellation safe: dropping the select arm leaves the job in place.
    pub async fn complete(&mut self) -> Result<Decoded> {
        let (decoder, result) = match self.work.as_mut().expect("graphics work available") {
            Work::Blocking(job) => job.await.context("RDP 图形解码任务异常退出")?,
            Work::Inline(job) => *job.take().expect("inline graphics work available"),
        };
        self.work = None;
        self.decoder = Some(decoder);
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ironrdp::core::{decode as decode_pdu, encode_vec};
    use ironrdp::graphics::zgfx::wrap_uncompressed;
    use ironrdp::pdu::geometry::ExclusiveRectangle;
    use ironrdp::session::{composite_graphics_pipeline, image::DecodedImage};
    use ironrdp_egfx::client::GraphicsPipelineHandler;
    use ironrdp_egfx::pdu::{
        CapabilitiesConfirmPdu, Color, CreateSurfacePdu, EndFramePdu, GfxPdu,
        MapSurfaceToOutputPdu, PixelFormat, ResetGraphicsPdu, SolidFillPdu,
    };

    struct Handler;
    impl GraphicsPipelineHandler for Handler {}

    #[tokio::test(flavor = "current_thread")]
    async fn decode_lane_returns_a_committed_frame_at_the_new_size_then_closes() {
        let mut ingress = GraphicsChannel::default();
        let mut decode = GraphicsDecode::new(
            ingress.clone(),
            GraphicsPipelineClient::new(Box::new(Handler), None)
                .with_deferred_frame_acks()
                .with_direct_output(),
            true,
        );
        assert!(ingress.start(17).unwrap().is_empty());
        assert!(decode.start_next());
        assert!(decode.client().is_none());
        let started = decode.complete().await.unwrap();
        assert_eq!(started.channel, 17);
        let GfxPdu::CapabilitiesAdvertise(caps) =
            decode_pdu(&encode_vec(started.replies[0].as_ref()).unwrap()).unwrap()
        else {
            panic!("expected graphics capabilities");
        };
        let capture = |pdu: GfxPdu| wrap_uncompressed(&encode_vec(&pdu).unwrap());
        let layout = [
            GfxPdu::CapabilitiesConfirm(CapabilitiesConfirmPdu(caps.0[0].clone())),
            GfxPdu::ResetGraphics(ResetGraphicsPdu {
                width: 16,
                height: 8,
                monitors: vec![],
            }),
            GfxPdu::CreateSurface(CreateSurfacePdu {
                surface_id: 1,
                width: 16,
                height: 8,
                pixel_format: PixelFormat::XRgb,
            }),
            GfxPdu::MapSurfaceToOutput(MapSurfaceToOutputPdu {
                surface_id: 1,
                output_origin_x: 0,
                output_origin_y: 0,
            }),
            GfxPdu::SolidFill(SolidFillPdu {
                surface_id: 1,
                fill_pixel: Color {
                    r: 11,
                    g: 22,
                    b: 33,
                    xa: 0,
                },
                rectangles: vec![ExclusiveRectangle {
                    left: 0,
                    top: 0,
                    right: 16,
                    bottom: 8,
                }],
            }),
            GfxPdu::EndFrame(EndFramePdu { frame_id: 6 }),
        ];
        for pdu in layout {
            assert!(ingress.process(17, &capture(pdu)).unwrap().is_empty());
        }
        assert!(!decode.can_read(), "graphics read-ahead is bounded");
        let mut image = DecodedImage::new_opaque_rgba(8, 8);
        let mut frame_ids = Vec::new();
        while decode.start_next() {
            decode.complete().await.unwrap();
            let client = decode.client_mut();
            let _ = composite_graphics_pipeline(client, &mut image).unwrap();
            frame_ids.extend(client.take_frame_acks().into_iter().map(|ack| ack.frame_id));
        }
        assert_eq!((image.width(), image.height()), (16, 8));
        assert_eq!(&image.data()[..4], &[11, 22, 33, 255]);
        assert_eq!(frame_ids, [6]);
        ingress.close(17);
        assert!(decode.start_next());
        assert!(decode.complete().await.unwrap().replies.is_empty());
        assert!(decode.idle());
    }
}
