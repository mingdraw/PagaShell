//! Immutable native row indexes. Filtering sends only a handle and a count.
use crate::frb_generated::RustOpaque;

pub const OPERATION_PAGE_SIZE: u32 = 64;

pub struct RowIndexes(Vec<u32>);

pub struct RowSelection {
    pub count: u32,
    pub indices: RustOpaque<RowIndexes>,
}

impl FromIterator<u32> for RowSelection {
    fn from_iter<T: IntoIterator<Item = u32>>(iter: T) -> Self {
        let selected: Vec<_> = iter.into_iter().collect();
        Self {
            count: selected.len() as u32,
            indices: RustOpaque::new(RowIndexes(selected)),
        }
    }
}

pub(crate) fn page<T: Clone>(
    rows: &[T],
    offset: u32,
    order: Option<&[u32]>,
    selection: Option<&RowIndexes>,
) -> Vec<T> {
    const LIMIT: usize = OPERATION_PAGE_SIZE as usize;
    let start = offset as usize;
    if let Some(order) = selection.map(|s| s.0.as_slice()).or(order) {
        order
            .iter()
            .skip(start)
            .take(LIMIT)
            .filter_map(|&i| rows.get(i as usize).cloned())
            .collect()
    } else {
        rows.iter().skip(start).take(LIMIT).cloned().collect()
    }
}
