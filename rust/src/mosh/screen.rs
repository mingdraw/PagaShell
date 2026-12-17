//! Server updates can branch from a previously acknowledged screen when our
//! ACK is lost. Keep short, shared chains of VT edits keyed by exact state ID.
use std::collections::BTreeMap;
use std::sync::Arc;

use super::paint::redraw;
use super::protocol::{decode_screen, Dimensions, Update, MAX_MESSAGE};

const MAX_STATES: usize = 64;
const MAX_EDITS: usize = 128;
const CHECKPOINT_BYTES: usize = 512 * 1024;

pub(super) struct Image {
    pub parent: Option<Arc<Image>>,
    pub size: Dimensions,
    pub vt: Vec<u8>,
    depth: usize,
    cost: usize,
}

pub(super) struct Screen {
    pub current: u64,
    states: BTreeMap<u64, Arc<Image>>,
    future: BTreeMap<u64, Update>,
}

impl Screen {
    pub(super) fn new(cols: u16, rows: u16) -> Self {
        let blank = Image {
            parent: None,
            size: Dimensions::new(cols, rows),
            vt: vec![],
            depth: 0,
            cost: 0,
        };
        Self {
            current: 0,
            states: BTreeMap::from([(0, Arc::new(blank))]),
            future: BTreeMap::new(),
        }
    }

    pub(super) fn accept(&mut self, update: Update) -> Option<Vec<u8>> {
        if update.base >= update.target
            || update.discard_before > update.base
            || update.target <= self.current
        {
            return None;
        }
        if update.base > self.current {
            // A predicted predecessor may still be in flight. Bound both the
            // count and aggregate plaintext while waiting for its arrival.
            if self.future.len() < MAX_STATES
                && self.future.values().map(|u| u.delta.len()).sum::<usize>() + update.delta.len()
                    <= MAX_MESSAGE
            {
                self.future.insert(update.target, update);
            }
            return None;
        }
        let mut frame = self.commit(update)?;
        self.future.retain(|&id, _| id > self.current);
        while let Some(id) = self
            .future
            .values()
            .rev()
            .find(|next| self.states.contains_key(&next.base))
            .map(|u| u.target)
        {
            let next = self.future.remove(&id)?;
            if let Some(bytes) = self.commit(next) {
                frame.extend(bytes);
                self.future.retain(|&id, _| id > self.current);
                if frame.len() >= MAX_MESSAGE {
                    break;
                }
            }
        }
        Some(frame)
    }

    fn commit(&mut self, update: Update) -> Option<Vec<u8>> {
        let base = self.states.get(&update.base)?;
        let edit = decode_screen(&update.delta)?;
        let size = edit.size.unwrap_or(base.size);
        let direct = Arc::ptr_eq(base, &self.states[&self.current]);
        // Almost all edits go straight to the renderer. On a branch, restore
        // the base's visible cells and modes without replaying old side effects
        // (bell, title, clipboard or device queries) to the user's terminal.
        let mut bytes = if direct { Vec::new() } else { redraw(base)? };
        let image = if edit.vt.is_empty() && size == base.size {
            base.clone()
        } else {
            let mut image = Image {
                parent: Some(base.clone()),
                size,
                depth: base.depth + 1,
                cost: base.cost + edit.vt.len(),
                vt: edit.vt,
            };
            bytes.extend_from_slice(&image.vt);
            if image.depth >= MAX_EDITS || (image.depth > 1 && image.cost > CHECKPOINT_BYTES) {
                image.vt = redraw(&image)?;
                image.parent = None;
                image.depth = 0;
                image.cost = image.vt.len();
            }
            Arc::new(image)
        };
        self.current = update.target;
        self.states.insert(self.current, image);
        self.states.retain(|&id, _| id >= update.discard_before);
        self.trim();
        Some(bytes)
    }

    fn trim(&mut self) {
        // Preserve the oldest known ACK base even during a long one-way
        // outage. Charge shared ancestors conservatively against the budget.
        let mut cost = self.states.values().map(|state| state.cost).sum::<usize>();
        while self.states.len() > 2 && (self.states.len() > MAX_STATES || cost > 2 * MAX_MESSAGE) {
            let id = *self.states.keys().nth(1).unwrap();
            cost -= self.states.remove(&id).unwrap().cost;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mosh::protocol::{Action, Data, VERSION};

    fn patch(base: u64, target: u64, text: &[u8]) -> Update {
        let mut delta = Vec::new();
        if !text.is_empty() {
            Action {
                data: Some(Data {
                    bytes: text.to_vec(),
                }),
                resize: None,
            }
            .append_to(&mut delta);
        }
        Update {
            version: VERSION,
            base,
            target,
            delta,
            ..Default::default()
        }
    }

    #[test]
    fn hold_unseen_predecessors_and_never_reapply_screen_edits() {
        let mut s = Screen::new(80, 24);
        assert!(s.accept(patch(1, 2, b"two")).is_none());
        assert_eq!(s.current, 0);
        assert_eq!(s.accept(patch(0, 1, b"one")).unwrap(), b"onetwo");
        assert!(s.accept(patch(0, 2, b"onetwo")).is_none());
        let restored = s.accept(patch(1, 3, b"twothree")).unwrap();
        assert!(restored.ends_with(b"twothree"));
        assert_eq!(s.current, 3);
        assert!(s.accept(patch(2, 3, b"three")).is_none());
        s.accept(patch(3, 4, b"")).unwrap();
        assert_eq!(s.accept(patch(3, 5, b"five")).unwrap(), b"five");
        let mut broken = patch(5, 6, b"bad");
        broken.delta.pop();
        assert!(s.accept(broken).is_none());
        assert_eq!(s.current, 5);
    }

    #[test]
    fn skipped_state_ids_are_not_assumed_identical_and_history_is_bounded() {
        let mut s = Screen::new(80, 24);
        s.accept(patch(0, 2, b"")).unwrap();
        assert!(s.accept(patch(1, 3, b"unknown source")).is_none());
        assert_eq!(s.current, 2);
        for n in 3..400 {
            assert_eq!(s.accept(patch(n - 1, n, b"x")).unwrap(), b"x");
            assert!(s.states.len() <= MAX_STATES);
            assert!(s.states[&n].depth < MAX_EDITS);
        }
        assert!(s.states.contains_key(&0));
        let mut next = patch(399, 400, b"ok");
        next.discard_before = 399;
        s.accept(next).unwrap();
        assert_eq!(s.states.len(), 2);
        assert!(s.accept(patch(0, 401, b"stale")).is_none());
        assert_eq!(s.current, 400);
    }

    #[test]
    fn unconfirmed_intermediate_screen_never_leaks_into_a_different_branch() {
        let mut s = Screen::new(80, 24);
        s.accept(patch(0, 1, b"old\x07")).unwrap();
        s.accept(patch(1, 2, b"obsolete")).unwrap();
        let recovered = s.accept(patch(1, 3, b"latest")).unwrap();
        assert!(!recovered.contains(&7));
        assert!(!recovered.windows(8).any(|part| part == b"obsolete"));
        assert!(recovered.windows(3).any(|part| part == b"old"));
        assert!(recovered.ends_with(b"latest"));
    }
}
