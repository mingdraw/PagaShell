//! Immutable native row indexes. Filtering sends only a handle and a count.
use crate::frb_generated::RustOpaque;

pub const OPERATION_PAGE_SIZE: u32 = 64;

/// Trim and classify once per filter, not once per row or port owner.
pub(super) struct RowQuery {
    term: String,
    ascii: bool,
    numeric: bool,
}

impl RowQuery {
    pub(super) fn new(term: &str) -> Self {
        let term = term.trim().to_lowercase();
        Self {
            ascii: term.is_ascii(),
            numeric: term.bytes().all(|b| b.is_ascii_digit()),
            term,
        }
    }

    pub(super) fn matches_text(&self, text: &str) -> bool {
        if !self.ascii {
            return text.to_lowercase().contains(&self.term);
        }
        let query = self.term.as_bytes();
        query.is_empty()
            || text.as_bytes().windows(query.len()).any(|part| {
                part[0].to_ascii_lowercase() == query[0] && part.eq_ignore_ascii_case(query)
            })
    }

    pub(super) fn matches_number(&self, mut value: u32) -> bool {
        if self.term.is_empty() {
            return true;
        }
        if !self.numeric {
            return false;
        }
        // PID and port searches match decimal substrings, without allocating per row.
        let mut digits = [0; 10];
        let mut start = digits.len();
        loop {
            start -= 1;
            digits[start] = b'0' + (value % 10) as u8;
            value /= 10;
            if value == 0 {
                break;
            }
        }
        digits[start..]
            .windows(self.term.len())
            .any(|part| part == self.term.as_bytes())
    }
}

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
