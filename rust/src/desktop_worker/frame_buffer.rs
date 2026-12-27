use std::{
    mem::size_of,
    sync::{
        atomic::{AtomicU32, Ordering},
        Arc, Mutex,
    },
};

use super::handles::{FrameMapping, FrameReader};
use crate::desktop_frame::FrameDestination;
use anyhow::{ensure, Result};

pub(super) const HEADER: usize = size_of::<AtomicU32>();
const SESSION: &str = if cfg!(windows) {
    "RDP 会话进程"
} else {
    "桌面会话进程"
};

// SAFETY: Each mapped view belongs to one endpoint under its frame mutex.
// Moving that view to another thread does not change its virtual address.
unsafe impl Send for FrameMapping {}

impl FrameMapping {
    fn sequence(&self) -> &AtomicU32 {
        // mmap and MapViewOfFile return page-aligned, writable views. All
        // accesses to the first word of the shared mapping are atomic.
        unsafe { AtomicU32::from_ptr(self.as_ptr().cast()) }
    }

    fn pixels(&self) -> *mut u8 {
        // Both platform constructors map the header plus the fixed capacity.
        unsafe { self.as_ptr().add(HEADER) }
    }
}

impl FrameReader {
    pub(super) fn capacity(&self) -> usize {
        self.view.capacity
    }

    pub(super) fn pixels(&self, len: usize, sequence: u32) -> Result<&[u8]> {
        ensure!(sequence != 0 && len <= self.capacity(), "{SESSION}画面无效");
        if len == 0 {
            return Ok(&[]);
        }
        ensure!(
            self.view.sequence().load(Ordering::Acquire) == sequence,
            "{SESSION}画面未就绪"
        );
        // A poll holds this slot until the borrow ends. Cancellation retires
        // the mapping so that the worker cannot reuse it for another frame.
        Ok(unsafe { std::slice::from_raw_parts(self.view.pixels(), len) })
    }
}

#[derive(Clone)]
pub(super) struct FrameWriter {
    mapping: Arc<Mutex<FrameMapping>>,
    capacity: usize,
}

impl FrameWriter {
    pub(super) fn new(mapping: FrameMapping) -> Self {
        Self {
            capacity: mapping.capacity,
            mapping: Arc::new(Mutex::new(mapping)),
        }
    }

    pub(super) fn destination(&self) -> Box<dyn FrameDestination> {
        Box::new(self.clone())
    }

    pub(super) fn publish(&mut self, bytes: &[u8], sequence: u32) {
        assert!(self.publish_with(bytes.len(), sequence, &mut |dst| dst.copy_from_slice(bytes)));
    }
}

impl FrameDestination for FrameWriter {
    fn capacity(&self) -> usize {
        self.capacity
    }

    fn publish_with(
        &mut self,
        len: usize,
        sequence: u32,
        write: &mut dyn FnMut(&mut [u8]),
    ) -> bool {
        if len > self.capacity {
            return false;
        }
        let guard = self.mapping.lock().unwrap_or_else(|e| e.into_inner());
        if len > 0 {
            // SAFETY: The mapping has the validated, fixed capacity above. Only
            // this worker writes, under the mutex, while holding a frame credit.
            // The parent waits for the matching sequence before reading.
            let pixels = unsafe { std::slice::from_raw_parts_mut(guard.pixels(), len) };
            write(pixels);
            guard.sequence().store(sequence, Ordering::Release);
        }
        true
    }
}
