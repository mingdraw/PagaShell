use std::sync::{Arc, Mutex};

// Keep at most one full 24M-pixel/32bpp rectangle or two smaller
// rectangles. Reusing small tiles is cheaper than taking the pool lock.
const MIN_POOLED: usize = 64 * 1024;
const MAX_RETAINED: usize = 96_000_000;

#[derive(Clone, Default)]
pub(crate) struct RectanglePool(Arc<Mutex<Vec<Vec<u8>>>>);

impl RectanglePool {
    pub fn take(&self, len: usize) -> Vec<u8> {
        if len >= MIN_POOLED {
            let mut pool = self
                .0
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if let Some(index) = pool.iter().position(|buffer| {
                let capacity = buffer.capacity();
                capacity >= len && capacity <= len.saturating_mul(2)
            }) {
                let mut buffer = pool.remove(index);
                drop(pool);
                buffer.resize(len, 0);
                return buffer;
            }
        }
        vec![0; len]
    }

    pub fn recycle(&self, buffer: Vec<u8>) {
        if buffer.len() < MIN_POOLED || buffer.capacity() > MAX_RETAINED {
            return;
        }
        let mut pool = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        pool.push(buffer);
        pool.sort_unstable_by_key(Vec::capacity);
        while pool.len() > 2 || pool.iter().map(Vec::capacity).sum::<usize>() > MAX_RETAINED {
            pool.remove(0);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn returns_the_same_allocation_and_bounds_cached_rectangles() {
        let pool = RectanglePool::default();
        let first = pool.take(2 * MIN_POOLED);
        let address = first.as_ptr();
        pool.recycle(first);
        let reused = pool.take(2 * MIN_POOLED);
        assert_eq!(reused.as_ptr(), address);
        let second = pool.take(3 * MIN_POOLED);
        let third = pool.take(4 * MIN_POOLED);
        pool.recycle(reused);
        pool.recycle(second);
        pool.recycle(third);
        assert_eq!(pool.0.lock().unwrap().len(), 2);
        assert_eq!(pool.take(3 * MIN_POOLED).capacity(), 3 * MIN_POOLED);
        pool.recycle(vec![0; MIN_POOLED / 2]);
        assert_eq!(pool.0.lock().unwrap().len(), 1);
    }
}
