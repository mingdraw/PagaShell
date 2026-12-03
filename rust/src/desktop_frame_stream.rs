//! One credit per viewer: a patch is presented only after its base is consumed.
use std::collections::HashMap;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, LazyLock, Mutex};

use tokio::sync::{watch, Mutex as AsyncMutex};

#[derive(Clone, Copy, PartialEq, Eq)]
enum Credit {
    Idle,
    Granted,
    Awaiting(u32),
    Closed,
}

#[derive(Clone, Copy)]
struct State {
    credit: Credit,
    visible: bool,
}

impl State {
    fn producer_visible(self) -> bool {
        self.visible && matches!(self.credit, Credit::Granted | Credit::Awaiting(_))
    }
}

struct Entry {
    token: u32,
    state: watch::Sender<State>,
    upload: Arc<AsyncMutex<()>>,
    started: bool,
}

static NEXT_TOKEN: AtomicU32 = AtomicU32::new(1);
static STREAMS: LazyLock<Mutex<HashMap<u32, Entry>>> = LazyLock::new(Default::default);
type VisibilitySenders = HashMap<u32, watch::Sender<Option<bool>>>;
static PRODUCERS: LazyLock<Mutex<VisibilitySenders>> = LazyLock::new(Default::default);

/// VNC uses viewer visibility independently of delivery credit. None allows
/// the legacy one-shot frame API to request updates without a viewer token.
pub(crate) struct ProducerVisibility {
    session: u32,
    pub receiver: watch::Receiver<Option<bool>>,
}

pub(crate) fn watch_producer_visibility(session: u32) -> ProducerVisibility {
    let streams = STREAMS.lock().expect("frame streams");
    let initial = streams
        .get(&session)
        .map(|entry| entry.state.borrow().producer_visible());
    let (sender, receiver) = watch::channel(initial);
    PRODUCERS
        .lock()
        .expect("frame producers")
        .insert(session, sender);
    ProducerVisibility { session, receiver }
}

impl Drop for ProducerVisibility {
    fn drop(&mut self) {
        PRODUCERS
            .lock()
            .expect("frame producers")
            .remove(&self.session);
    }
}

/// Also used by the Windows child, where the viewer lives in the parent.
pub(crate) fn set_producer_visible(session: u32, visible: bool) {
    if let Some(sender) = PRODUCERS.lock().expect("frame producers").get(&session) {
        sender.send_if_modified(|state| {
            if *state == Some(visible) {
                return false;
            }
            *state = Some(visible);
            true
        });
    }
}

pub(crate) fn open(session: u32) -> u32 {
    let token = NEXT_TOKEN.fetch_add(1, Ordering::Relaxed);
    let mut streams = STREAMS.lock().expect("frame streams");
    let upload = streams.remove(&session).map_or_else(Arc::default, |old| {
        old.state.send_modify(|state| state.credit = Credit::Closed);
        // A replaced stream may still be inside a native upload. Preserve
        // submission order when a viewer is remounted on the same session.
        old.upload
    });
    streams.insert(
        session,
        Entry {
            token,
            state: watch::channel(State {
                credit: Credit::Idle,
                visible: true,
            })
            .0,
            upload,
            started: false,
        },
    );
    set_producer_visible(session, false);
    token
}

pub(crate) fn consume(session: u32, token: u32, sequence: u32) {
    if let Some(stream) = STREAMS.lock().expect("frame streams").get(&session) {
        if stream.token == token {
            stream.state.send_if_modified(|state| {
                if (state.credit != Credit::Idle || sequence != 0)
                    && state.credit != Credit::Awaiting(sequence)
                {
                    return false;
                }
                state.credit = Credit::Granted;
                true
            });
            set_producer_visible(session, stream.state.borrow().producer_visible());
        }
    }
}

pub(crate) fn set_visible(session: u32, token: u32, visible: bool) {
    if let Some(stream) = STREAMS.lock().expect("frame streams").get(&session) {
        if stream.token == token {
            stream.state.send_if_modified(|state| {
                if state.credit == Credit::Closed || state.visible == visible {
                    return false;
                }
                state.visible = visible;
                true
            });
            set_producer_visible(session, stream.state.borrow().producer_visible());
        }
    }
}

pub(crate) fn stop(session: u32, token: Option<u32>) {
    let mut streams = STREAMS.lock().expect("frame streams");
    if let Some(stream) = streams.get(&session) {
        if token.is_none_or(|token| stream.token == token) {
            stream
                .state
                .send_modify(|state| state.credit = Credit::Closed);
            set_producer_visible(session, false);
            if !stream.started {
                streams.remove(&session);
            }
        }
    }
}

pub(crate) struct FrameStream {
    session: u32,
    token: u32,
    state: watch::Sender<State>,
    pub upload: Arc<AsyncMutex<()>>,
}

impl FrameStream {
    pub fn start(session: u32, token: u32) -> Option<Self> {
        let mut streams = STREAMS.lock().expect("frame streams");
        let entry = streams.get_mut(&session)?;
        if entry.token != token || entry.started {
            return None;
        }
        entry.started = true;
        Some(Self {
            session,
            token,
            state: entry.state.clone(),
            upload: entry.upload.clone(),
        })
    }

    pub fn closed(&self) -> bool {
        self.state.borrow().credit == Credit::Closed
    }

    pub fn can_fetch(&self) -> bool {
        let state = *self.state.borrow();
        state.visible && state.credit == Credit::Granted
    }

    pub fn delivered(&self, sequence: u32) -> bool {
        self.state.send_if_modified(|state| {
            if state.credit != Credit::Granted {
                return false;
            }
            state.credit = Credit::Awaiting(sequence);
            true
        })
    }

    pub async fn ready(&self) -> bool {
        let mut state = self.state.subscribe();
        state
            .wait_for(|state| {
                state.credit == Credit::Closed || (state.visible && state.credit == Credit::Granted)
            })
            .await
            .is_ok_and(|state| state.credit == Credit::Granted)
    }
}

impl Drop for FrameStream {
    fn drop(&mut self) {
        let mut streams = STREAMS.lock().expect("frame streams");
        if streams
            .get(&self.session)
            .is_some_and(|s| s.token == self.token)
        {
            streams.remove(&self.session);
            set_producer_visible(self.session, false);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn only_the_current_frame_and_viewer_can_release_credit() {
        let session = u32::MAX - 1;
        let old = open(session);
        let old_stream = FrameStream::start(session, old).unwrap();
        consume(session, old, 0);
        assert!(old_stream.delivered(1));

        let token = open(session);
        let stream = FrameStream::start(session, token).unwrap();
        assert!(!old_stream.ready().await);
        drop(old_stream);
        assert!(!stream.delivered(2));
        consume(session, token, 0);
        assert!(stream.ready().await);
        assert!(stream.delivered(2));
        assert!(!stream.delivered(3));

        consume(session, old, 2);
        consume(session, token, 1);
        assert!(matches!(stream.state.borrow().credit, Credit::Awaiting(2)));
        set_visible(session, token, false);
        consume(session, token, 2);
        assert!(!stream.can_fetch());
        set_visible(session, token, true);
        assert!(stream.ready().await);
        assert!(stream.delivered(3));

        stop(session, Some(token));
        consume(session, token, 3);
        assert!(!stream.ready().await);
    }
}
