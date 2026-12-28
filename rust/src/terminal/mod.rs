//! Single-owner terminal emulator. Only changed rows cross the Flutter bridge.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

mod frame;
#[cfg(test)]
mod frame_tests;
pub(crate) mod recording;
pub(crate) mod stream;
mod tracking;
pub use frame::{TerminalCluster, TerminalFrame, TerminalLine};
use tracking::{Identities, TrackingHandler};

use alacritty_terminal::event::{Event, EventListener, WindowSize};
use alacritty_terminal::grid::{Dimensions, Grid};
use alacritty_terminal::index::{Column, Line, Point};
use alacritty_terminal::term::cell::{Cell, Flags};
use alacritty_terminal::term::color::{Colors, COUNT};
use alacritty_terminal::term::{Config, Term, TermMode};
use alacritty_terminal::vte::ansi::{Color, NamedColor, Processor, Rgb};

const MAX_COLUMNS: usize = 4096;
const MAX_ROWS: usize = 1024;
const MAX_HISTORY: usize = 10_000;

#[derive(Clone, Copy)]
struct Size(usize, usize);

impl Dimensions for Size {
    fn columns(&self) -> usize {
        self.0
    }
    fn screen_lines(&self) -> usize {
        self.1
    }
    fn total_lines(&self) -> usize {
        self.1
    }
}

#[derive(Clone, Default)]
struct Events {
    queue: Arc<Mutex<Vec<Event>>>,
    pending: Arc<AtomicBool>,
}

impl EventListener for Events {
    fn send_event(&self, event: Event) {
        self.queue.lock().unwrap().push(event);
        self.pending.store(true, Ordering::Release);
    }
}

struct ShrinkReflowPlan {
    pull: usize,
    cursor_point: Point,
    cursor_input_needs_wrap: bool,
}

pub struct TerminalCore {
    pub(crate) recorder: Option<Arc<recording::Recorder>>,
    term: Term<Events>,
    parser: Processor,
    events: Events,
    identities: Identities,
    scrolling_history: usize,
    palette: [Option<Rgb>; COUNT],
    pending: bool,
    title: Option<String>,
    bell: bool,
}

impl TerminalCore {
    pub fn new(columns: u32, rows: u32, history: u32) -> Self {
        let events = Events::default();
        let size = size(columns, rows);
        let scrolling_history = (history as usize).min(MAX_HISTORY);
        let config = Config {
            scrolling_history,
            ..Config::default()
        };
        Self {
            recorder: None,
            term: Term::new(config, &size, events.clone()),
            parser: Processor::new(),
            events,
            identities: Identities::new(size.1, scrolling_history),
            scrolling_history,
            palette: [None; COUNT],
            pending: true,
            title: None,
            bell: false,
        }
    }

    pub fn resize(&mut self, columns: u32, rows: u32) {
        let target = size(columns, rows);
        if self.term.columns() == target.0 && self.term.screen_lines() == target.1 {
            return;
        }
        if let Some(recorder) = &self.recorder {
            recorder.resize(target.0 as u32, target.1 as u32);
        }
        self.identities.record_cursor(&self.term);
        if self.term.columns() == target.0 {
            self.identities.resize_height(target.1);
            self.term.resize(target);
        } else {
            self.identities.resize(target.1);
            self.resize_with_width_change(target);
        }
        self.identities.record_cursor(&self.term);
        self.pending = true;
    }

    fn resize_with_width_change(&mut self, target: Size) {
        let old_cols = self.term.columns();
        let old_rows = self.term.screen_lines();
        if self.term.mode().contains(TermMode::ALT_SCREEN) || target.0 >= old_cols {
            self.term.resize(target);
            return;
        }
        if old_rows != target.1 {
            self.term.resize(Size(old_cols, target.1));
        }
        let plan = self.plan_shrink_reflow(target.0);
        self.term.resize(target);
        if let Some(plan) = plan {
            let pull = plan.pull.min(self.term.grid().history_size());
            if pull > 0 {
                let rows = target.1;
                let grid = self.term.grid_mut();
                grid.resize(false, rows - pull, target.0);
                grid.resize(false, rows, target.0);
                grid.cursor.point = plan.cursor_point;
                grid.cursor.input_needs_wrap = plan.cursor_input_needs_wrap;
            }
        }
    }

    /// 窄化主屏宽度时，若下方仍有空行，不应把顶行 prompt 挤进历史并让光标停在折行末位。
    fn plan_shrink_reflow(&self, new_cols: usize) -> Option<ShrinkReflowPlan> {
        let grid = self.term.grid();
        let old_cols = grid.columns();
        let rows = grid.screen_lines();
        if rows <= 1 || new_cols >= old_cols || self.scrolling_history == 0 {
            return None;
        }
        if grid.history_size() > 0
            && grid[Line(-1)][Column(old_cols - 1)]
                .flags
                .contains(Flags::WRAPLINE)
        {
            return None;
        }
        let cursor_line = grid.cursor.point.line.0.max(0) as usize;
        let saved_line = grid.saved_cursor.point.line.0.max(0) as usize;
        let occupied_bottom = (0..rows)
            .rev()
            .find(|&row| !grid[Line(row as i32)].is_clear())
            .map_or(0, |row| row + 1);
        let used_lines = occupied_bottom
            .max(cursor_line + 1)
            .max(saved_line + 1)
            .min(rows);
        let blank_bottom = rows - used_lines;
        let max_pull = blank_bottom.min(self.scrolling_history);
        if max_pull == 0 {
            return None;
        }

        let scratch_rows = used_lines + max_pull;
        let mut scratch = Grid::<Cell>::new(scratch_rows, old_cols, scratch_rows);
        for row in 0..used_lines {
            scratch[Line((max_pull + row) as i32)] = grid[Line(row as i32)].clone();
        }
        scratch.cursor.point = Point::new(
            Line((cursor_line + max_pull) as i32),
            grid.cursor.point.column,
        );
        scratch.cursor.input_needs_wrap = grid.cursor.input_needs_wrap;
        scratch.saved_cursor.point = Point::new(
            Line((saved_line + max_pull) as i32),
            grid.saved_cursor.point.column,
        );
        scratch.resize(true, scratch_rows, new_cols);

        let pull = scratch.history_size().min(max_pull);
        if pull == 0 {
            return None;
        }
        let shift = (max_pull - pull) as i32;
        let cursor_line_after = (scratch.cursor.point.line.0 - shift).clamp(0, rows as i32 - 1);
        Some(ShrinkReflowPlan {
            pull,
            cursor_point: Point::new(Line(cursor_line_after), scratch.cursor.point.column),
            cursor_input_needs_wrap: scratch.cursor.input_needs_wrap,
        })
    }

    pub fn record_output(&self, bytes: &[u8]) {
        if let Some(recorder) = &self.recorder {
            recorder.output(bytes);
        }
    }

    pub fn feed(&mut self, bytes: &[u8]) -> Vec<u8> {
        self.record_output(bytes);
        self.feed_parsed(bytes)
    }

    pub fn feed_parsed(&mut self, bytes: &[u8]) -> Vec<u8> {
        let mut handler = TrackingHandler::new(&mut self.term, &mut self.identities);
        // When é in "éX中" spans two reads, vte 0.15 can skip X if its
        // four-byte scratch buffer completes é but holds only the start of 中.
        // Finish the split scalar first only for continuation + ASCII + non-ASCII.
        let bytes = if let [0x80..=0xbf, 0..=0x7f, 0x80..=0xff, ..] = bytes {
            self.parser.advance(&mut handler, &bytes[..1]);
            &bytes[1..]
        } else {
            bytes
        };
        self.parser.advance(&mut handler, bytes);
        self.pending = true;
        self.drain_events()
    }

    pub fn pending(&self) -> bool {
        self.pending || self.parser.sync_bytes_count() != 0
    }

    pub fn cell_bytes_per_row(&self) -> usize {
        self.term.columns() * 4 * std::mem::size_of::<u32>()
    }

    pub fn pending_cell_bytes(&self) -> usize {
        self.identities
            .screen(self.term.mode().contains(TermMode::ALT_SCREEN))
            .pending_rows()
            * self.cell_bytes_per_row()
    }

    pub fn sync_deadline(&self) -> Option<std::time::Instant> {
        self.parser.sync_timeout().sync_timeout()
    }

    pub fn synchronizing(&self) -> bool {
        self.sync_deadline().is_some()
    }

    #[cfg(test)]
    fn row_order(&self, alternate: bool) -> Vec<u32> {
        self.identities
            .screen(alternate)
            .rows
            .iter()
            .map(|row| row.id)
            .collect()
    }

    /// Timed-out synchronized updates must complete even if the peer goes quiet.
    pub fn expire_sync(&mut self) -> Vec<u8> {
        if self
            .sync_deadline()
            .is_some_and(|deadline| std::time::Instant::now() >= deadline)
        {
            let mut handler = TrackingHandler::new(&mut self.term, &mut self.identities);
            self.parser.stop_sync(&mut handler);
            self.pending = true;
        }
        self.drain_events()
    }

    pub fn finish(&mut self) -> Vec<u8> {
        let mut handler = TrackingHandler::new(&mut self.term, &mut self.identities);
        self.parser.stop_sync(&mut handler);
        self.pending = true;
        self.drain_events()
    }

    fn drain_events(&mut self) -> Vec<u8> {
        if !self.events.pending.swap(false, Ordering::AcqRel) {
            return Vec::new();
        }
        let events = std::mem::take(&mut *self.events.queue.lock().unwrap());
        let mut replies = Vec::new();
        for event in events {
            match event {
                Event::PtyWrite(text) => replies.extend_from_slice(text.as_bytes()),
                Event::Title(title) => self.title = Some(title),
                Event::ResetTitle => self.title = Some(String::new()),
                Event::Bell => self.bell = true,
                Event::ColorRequest(index, formatter) => {
                    let color = self.term.colors()[index].unwrap_or_else(|| default_color(index));
                    replies.extend_from_slice(formatter(color).as_bytes());
                }
                Event::TextAreaSizeRequest(formatter) => {
                    replies.extend_from_slice(
                        formatter(WindowSize {
                            num_lines: self.term.screen_lines() as u16,
                            num_cols: self.term.columns() as u16,
                            cell_width: 0,
                            cell_height: 0,
                        })
                        .as_bytes(),
                    );
                }
                // Remote clipboard reads/writes remain disabled. The UI owns the
                // clipboard and does not grant OSC 52 access to remote programs.
                _ => {}
            }
        }
        replies
    }

    pub fn frame(&mut self) -> Option<TerminalFrame> {
        if !self.pending || self.synchronizing() {
            return None;
        }
        let alternate = self.term.mode().contains(TermMode::ALT_SCREEN);
        let palette = std::array::from_fn(|i| self.term.colors()[i]);
        let palette_changed = palette != self.palette;
        if palette_changed {
            // An inactive buffer must repaint too when it next becomes active.
            self.identities.damage_all();
            self.palette = palette;
        }
        let grid = self.term.grid();
        self.identities.ensure(alternate, grid.total_lines());
        let metadata = self.identities.screen_mut(alternate);
        let history = grid.history_size() as i32;
        let colors = self.term.colors();
        // A remote palette override makes even default cells carry explicit color.
        let compact =
            colors[NamedColor::Foreground].is_none() && colors[NamedColor::Background].is_none();
        let blank = Cell::default();
        let mut lines = Vec::new();
        let scan_from = metadata.take_damage_start();
        // Trimming history can orphan a wrapped first row without changing the
        // rest of the history. Check it separately from the damaged suffix.
        let first_unwrapped = scan_from > 0 && metadata.rows.front().is_some_and(|row| row.wrapped);
        for at in (0..usize::from(first_unwrapped)).chain(scan_from..metadata.rows.len()) {
            let index = Line(at as i32 - history);
            let wrapped = at > 0
                && grid[index - 1i32][Column(grid.columns() - 1)]
                    .flags
                    .contains(Flags::WRAPLINE);
            let meta = &mut metadata.rows[at];
            if meta.dirty || meta.wrapped != wrapped {
                let row = &grid[index];
                let encoded_end = if compact {
                    row.into_iter()
                        .rposition(|cell| cell != &blank)
                        .map_or(0, |i| i + 1)
                } else {
                    row.len()
                };
                let stored = &row[..Column(encoded_end)];
                // Styled padding stays in the delta, but is not copied as text.
                let text_end = stored
                    .iter()
                    .rposition(|c| c.c != ' ' || c.zerowidth().is_some_and(|z| !z.is_empty()))
                    .map_or(0, |i| i + 1);
                let mut cells = Vec::with_capacity(stored.len() * 4);
                let mut clusters = Vec::new();
                for (column, cell) in stored.iter().enumerate() {
                    encode_cell(cell, column < text_end, colors, &mut cells);
                    if let Some(extra) = cell.zerowidth().filter(|extra| !extra.is_empty()) {
                        let text: String = std::iter::once(cell.c)
                            .chain(extra.iter().copied())
                            .collect();
                        clusters.push(TerminalCluster {
                            column: column as u32,
                            text,
                        });
                    }
                }
                lines.push(TerminalLine {
                    id: meta.id,
                    wrapped,
                    cells,
                    clusters,
                });
                meta.dirty = false;
                meta.wrapped = wrapped;
            }
        }
        let (trim_front, keep_rows, append_rows) = metadata.take_order_delta();
        self.pending = false;
        let cursor = &grid.cursor.point;
        Some(TerminalFrame {
            columns: grid.columns() as u32,
            rows: grid.screen_lines() as u32,
            alternate,
            cursor_x: cursor.column.0 as u32,
            cursor_y: cursor.line.0.max(0) as u32,
            modes: self.term.mode().bits(),
            cursor_blink: self.term.cursor_style().blinking,
            trim_front: trim_front as u32,
            keep_rows: keep_rows as u32,
            append_rows,
            lines,
            title: self.title.take(),
            bell: std::mem::take(&mut self.bell),
        })
    }
}

fn size(columns: u32, rows: u32) -> Size {
    Size(
        (columns as usize).clamp(2, MAX_COLUMNS),
        (rows as usize).clamp(1, MAX_ROWS),
    )
}

fn encode_cell(cell: &Cell, has_text: bool, colors: &Colors, output: &mut Vec<u32>) {
    let f = cell.flags;
    let mut attrs = 0;
    for (flag, bit) in [
        (Flags::BOLD, 0),
        (Flags::DIM, 1),
        (Flags::ITALIC, 2),
        (Flags::ALL_UNDERLINES, 3),
        (Flags::INVERSE, 5),
        (Flags::HIDDEN, 6),
        (Flags::STRIKEOUT, 7),
    ] {
        if f.intersects(flag) {
            attrs |= 1 << bit;
        }
    }
    let spacer = f.intersects(Flags::WIDE_CHAR_SPACER | Flags::LEADING_WIDE_CHAR_SPACER);
    let width = if spacer {
        0
    } else if f.contains(Flags::WIDE_CHAR) {
        2
    } else {
        1
    };
    let codepoint = if has_text && !spacer {
        cell.c as u32
    } else {
        0
    };
    output.extend_from_slice(&[
        encode_color(cell.fg, colors),
        encode_color(cell.bg, colors),
        attrs,
        codepoint | (width << 22),
    ]);
}

fn encode_color(color: Color, colors: &Colors) -> u32 {
    let rgb = match color {
        Color::Spec(rgb) => Some(rgb),
        Color::Indexed(i) => colors[i as usize],
        Color::Named(i) => colors[i],
    };
    if let Some(Rgb { r, g, b }) = rgb {
        return (3 << 25) | ((r as u32) << 16) | ((g as u32) << 8) | b as u32;
    }
    match color {
        Color::Indexed(index) => (2 << 25) | index as u32,
        Color::Named(name) if (name as usize) < 16 => (1 << 25) | name as u32,
        _ => 0,
    }
}

fn default_color(index: usize) -> Rgb {
    let value = match index {
        0..=15 => [
            0x000000, 0xcd0000, 0x00cd00, 0xcdcd00, 0x0000ee, 0xcd00cd, 0x00cdcd, 0xe5e5e5,
            0x7f7f7f, 0xff0000, 0x00ff00, 0xffff00, 0x5c5cff, 0xff00ff, 0x00ffff, 0xffffff,
        ][index],
        16..=231 => {
            let n = index - 16;
            let component = |v: usize| if v == 0 { 0 } else { 55 + v * 40 };
            (component(n / 36) << 16) | (component(n / 6 % 6) << 8) | component(n % 6)
        }
        232..=255 => (8 + (index - 232) * 10) * 0x010101,
        i if i == NamedColor::Background as usize => 0,
        _ => 0xcccccc,
    };
    Rgb {
        r: (value >> 16) as u8,
        g: (value >> 8) as u8,
        b: value as u8,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    fn text(line: &TerminalLine) -> String {
        line.cells
            .as_chunks::<4>()
            .0
            .iter()
            .filter_map(|c| char::from_u32(c[3] & 0x1fffff))
            .filter(|c| *c != '\0')
            .collect()
    }

    #[test]
    fn cursor_motion_does_not_encode_rows_after_scrollback_fills() {
        let mut core = TerminalCore::new(80, 24, 10000);
        core.feed(&b"row\r\n".repeat(10_100));
        let rows = core.frame().unwrap().append_rows.len();
        assert_eq!(rows, 10_024);
        core.feed(b"\x1b[H\x1b[7B\x1b[9C\x1b[31m");
        assert_eq!(core.pending_cell_bytes(), 0);
        let frame = core.frame().unwrap();
        assert_eq!((frame.cursor_x, frame.cursor_y), (9, 7));
        assert_eq!(frame.keep_rows as usize, rows);
        assert!(frame.append_rows.is_empty());
        assert!(frame.lines.is_empty());
    }

    #[test]
    fn short_logs_omit_default_padding_but_keep_styled_blank_cells() {
        let mut core = TerminalCore::new(160, 24, 10_000);
        core.feed(&b"2026-12-09 INFO request completed\r\n".repeat(10_000));
        let frame = core.frame().unwrap();
        let old_bytes = frame.lines.len() * 160 * 16;
        let encoded_bytes = frame
            .lines
            .iter()
            .map(|line| line.cells.len() * 4)
            .sum::<usize>();
        assert_eq!(frame.lines.len(), 10_001);
        assert_eq!(encoded_bytes, 10_000 * 33 * 16);
        assert!(encoded_bytes * 4 < old_bytes);

        core.feed(b"\x1b[44m\x1b[K");
        let frame = core.frame().unwrap();
        assert_eq!(frame.lines.len(), 1);
        assert_eq!(frame.lines[0].cells.len(), 160 * 4);
        assert_eq!(frame.lines[0].cells[159 * 4 + 1], (1 << 25) | 4);
    }

    /// Shared native-generated frames exercise the real parser on Rust and the
    /// unchanged Flutter renderer/selection/IME on Dart without a remote host.
    #[test]
    fn flutter_render_fixture_matches_native_parser() {
        let mut core = TerminalCore::new(48, 12, 32);
        let mut frames = Vec::new();
        for n in 0..100 {
            core.feed(format!("row-{n:03} abcdefghijklmnop\r\n").as_bytes());
        }
        frames.push(core.frame().unwrap());
        core.feed(b"row-100 abcdefghijklmnop\r\n");
        frames.push(core.frame().unwrap());
        core.feed("\x1b[?1049h\x1b[?2004h\x1b[?1h\x1b[?1006h\x1b[?1002h\x1b[2J\x1b[H\x1b[38;2;18;52;86m中e\u{301} 🙂".as_bytes());
        frames.push(core.frame().unwrap());
        core.feed(b"\x1b[?1049l\x1b[?2004l\x1b[?1l\x1b[?1006l\x1b[?1002l");
        frames.push(core.frame().unwrap());
        core.resize(32, 10);
        frames.push(core.frame().unwrap());
        core.feed(b"\x1b[?1049h\x1b[2J\x1b[HA\r\nB\r\nC");
        frames.push(core.frame().unwrap());
        core.feed(b"\x1b[H\x1b[T");
        frames.push(core.frame().unwrap());
        let fixture = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../test/fixtures/native_terminal_frames.json");
        let actual = serde_json::to_value(&frames).unwrap();
        if std::env::var_os("PAGASHELL_UPDATE_TERMINAL_FIXTURE").is_some() {
            std::fs::write(&fixture, serde_json::to_string(&actual).unwrap() + "\n").unwrap();
        }
        let expected: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(fixture).unwrap()).unwrap();
        assert!(
            actual == expected,
            "Native frame fixture changed; regenerate it with PAGASHELL_UPDATE_TERMINAL_FIXTURE=1"
        );
    }

    #[test]
    fn flutter_short_screen_resize_fixture_matches_native_parser() {
        let mut core = TerminalCore::new(48, 24, 32);
        core.feed(b"Last login: resize fixture\r\n\x1b[32mrocky@host:~$ \x1b[0m");
        let mut frames = vec![core.frame().unwrap()];
        for (columns, rows) in [(48, 10), (48, 18), (32, 8), (64, 20)] {
            core.resize(columns, rows);
            let frame = core.frame().unwrap();
            assert_eq!(frame.cursor_y, 1);
            assert_eq!(core.term.grid().history_size(), 0);
            frames.push(frame);
        }
        let fixture = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../test/fixtures/native_terminal_resize_frames.json");
        let actual = serde_json::to_value(&frames).unwrap();
        if std::env::var_os("PAGASHELL_UPDATE_TERMINAL_FIXTURE").is_some() {
            std::fs::write(&fixture, serde_json::to_string(&actual).unwrap() + "\n").unwrap();
        }
        let expected: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(fixture).unwrap()).unwrap();
        assert!(
            actual == expected,
            "Native resize fixture changed; regenerate it with PAGASHELL_UPDATE_TERMINAL_FIXTURE=1"
        );
    }

    #[test]
    fn split_utf8_ansi_styles_combining_and_device_replies() {
        let mut core = TerminalCore::new(20, 3, 100);
        let bytes = "\x1b[31;1m中e\u{301}\x1b[0m".as_bytes();
        for byte in bytes {
            core.feed(&[*byte]);
        }
        let frame = core.frame().unwrap();
        let line = &frame.lines[0];
        assert_eq!(text(line), "中e");
        assert_eq!(line.cells[0], (1 << 25) | 1);
        assert_eq!(line.cells[2] & 1, 1);
        assert_eq!(line.cells[3] >> 22, 2);
        assert_eq!(line.cells[7] & 0x1fffff, 0);
        assert_eq!(line.clusters[0].column, 2);
        assert_eq!(line.clusters[0].text, "e\u{301}");
        assert_eq!(core.feed(b"\x1b[6n"), b"\x1b[1;4R");
        assert!(!core.feed(b"\x1b[c").is_empty());
    }

    #[test]
    fn packet_boundaries_preserve_ascii_between_multibyte_characters() {
        let bytes = "éX中 a\u{301} 🙂\r\né\n界\x1b[6n".as_bytes();
        let mut whole = TerminalCore::new(20, 4, 10);
        let reply = whole.feed(bytes);
        let expected = serde_json::to_value(whole.frame().unwrap()).unwrap();

        for split in 1..bytes.len() {
            let mut core = TerminalCore::new(20, 4, 10);
            let mut actual = core.feed(&bytes[..split]);
            actual.extend(core.feed(&bytes[split..]));
            let frame = core.frame().unwrap();
            assert_eq!(text(&frame.lines[0]), "éX中 a 🙂", "split at {split}");
            assert_eq!(actual, reply, "reply at split {split}");
            assert_eq!(
                serde_json::to_value(frame).unwrap(),
                expected,
                "split at {split}"
            );
        }
    }

    #[test]
    fn synchronized_updates_preserve_split_text_and_control_characters() {
        let mut core = TerminalCore::new(20, 4, 10);
        core.feed(b"\x1b[?2026h");
        for line in ["éX中\r\n", "é\n界"] {
            let (lead, rest) = line.as_bytes().split_at(1);
            core.feed(lead);
            core.feed(rest);
        }
        assert!(core.frame().is_none());
        assert_eq!(core.feed(b"\x1b[?2026l\x1b[6n"), b"\x1b[3;4R");
        let frame = core.frame().unwrap();
        assert_eq!(text(&frame.lines[0]), "éX中");
        assert_eq!(text(&frame.lines[1]), "é");
        assert_eq!(text(&frame.lines[2]), " 界");
    }

    #[test]
    fn incremental_rows_preserve_history_identity_and_bound_scrollback() {
        let mut core = TerminalCore::new(16, 3, 3);
        core.feed(b"zero\r\none\r\ntwo");
        let first = core.frame().unwrap();
        let zero = first.append_rows[0];
        let one = first.append_rows[1];
        core.feed(b"\r\nthree");
        let second = core.frame().unwrap();
        assert_eq!(second.trim_front, 0);
        assert_eq!(second.keep_rows, 3);
        assert_eq!(second.append_rows.len(), 1);
        assert!(!second
            .lines
            .iter()
            .any(|line| line.id == zero || line.id == one));
        // More than an entire ring of output between frames must not recycle IDs.
        let old_ids: HashSet<_> = core.row_order(false).iter().copied().collect();
        for n in 0..30 {
            core.feed(format!("\r\nline-{n}").as_bytes());
        }
        let third = core.frame().unwrap();
        assert_eq!(core.row_order(false).len(), 6);
        assert!(core.row_order(false).iter().all(|id| !old_ids.contains(id)));
        assert!(third.lines.iter().any(|line| text(line) == "line-29"));
        core.feed(b"!");
        let fourth = core.frame().unwrap();
        assert_eq!(fourth.lines.len(), 1);
        assert_eq!(fourth.keep_rows, 6);
        assert!(fourth.append_rows.is_empty());
    }

    #[test]
    fn scroll_region_row_swaps_move_identity_with_contents() {
        let mut core = TerminalCore::new(8, 3, 5);
        core.feed(b"A\r\nB\r\nC");
        core.frame();
        let ids = core.row_order(false);
        core.feed(b"\x1b[H\x1b[T");
        let frame = core.frame().unwrap();
        assert_eq!(core.row_order(false)[1], ids[0]);
        assert_eq!(core.row_order(false)[2], ids[1]);
        assert!(!core.row_order(false).contains(&ids[2]));
        assert_eq!(frame.append_rows[1..], ids[..2]);
        assert_eq!(core.term.grid()[Line(1)][Column(0)].c, 'A');
        assert_eq!(core.term.grid()[Line(2)][Column(0)].c, 'B');
    }

    #[test]
    fn alternate_screen_modes_resize_reflow_and_title() {
        let mut core = TerminalCore::new(8, 3, 100);
        core.feed(b"abcdefghijkl");
        let main = core.frame().unwrap();
        assert!(main.lines[1].wrapped);
        let ids = core.row_order(false);
        core.feed(b"\x1b[?1049h\x1b[?2004h\x1b[?1h\x1b[?1006h\x1b[?1002h\x1b[2J\x1b[Hvim");
        let alt = core.frame().unwrap();
        assert!(alt.alternate);
        assert_eq!(core.row_order(true).len(), 3);
        assert_ne!(alt.modes & TermMode::BRACKETED_PASTE.bits(), 0);
        assert_ne!(alt.modes & TermMode::APP_CURSOR.bits(), 0);
        assert_ne!(alt.modes & TermMode::SGR_MOUSE.bits(), 0);
        assert_ne!(alt.modes & TermMode::MOUSE_DRAG.bits(), 0);
        core.feed(b"\x1b[?1049l\x1b]2;title\x07\x07");
        let restored = core.frame().unwrap();
        assert!(!restored.alternate);
        assert_eq!(core.row_order(false), ids);
        assert_eq!(restored.title.as_deref(), Some("title"));
        assert!(restored.bell);
        core.resize(16, 4);
        let resized = core.frame().unwrap();
        assert_eq!((resized.columns, resized.rows), (16, 4));
        assert!(resized
            .lines
            .iter()
            .any(|line| text(line).starts_with("abcdefghijkl")));
    }

    #[test]
    fn synchronized_updates_wait_for_end_or_timeout_and_flush_on_exit() {
        let mut core = TerminalCore::new(10, 2, 10);
        core.frame();
        core.feed(b"\x1b[?2026hpartial");
        assert!(core.frame().is_none());
        core.feed(b"\x1b[?2026l");
        assert!(core
            .frame()
            .unwrap()
            .lines
            .iter()
            .any(|line| text(line) == "partial"));
        core.feed(b"\x1b[?2026h!");
        assert!(core.frame().is_none());
        core.finish();
        assert!(core
            .frame()
            .unwrap()
            .lines
            .iter()
            .any(|line| text(line) == "partial!"));
    }

    #[test]
    fn palette_changes_invalidate_existing_rows_and_ris_clears_stale_ids() {
        let mut core = TerminalCore::new(12, 3, 10);
        core.feed(b"\x1b[31mred");
        core.frame();
        core.feed(b"\x1b]4;1;rgb:12/34/56\x07");
        let palette = core.frame().unwrap();
        assert_eq!(palette.lines[0].cells[0], (3 << 25) | 0x123456);
        let old_ids: HashSet<_> = core.row_order(false).iter().copied().collect();
        core.feed(b"\x1bc");
        core.frame();
        assert!(core.row_order(false).iter().all(|id| !old_ids.contains(id)));
    }

    #[test]
    fn synchronized_update_reports_synchronizing_and_flushes_on_expire() {
        let mut core = TerminalCore::new(16, 3, 10);
        core.frame();
        assert!(!core.synchronizing());
        core.feed(b"\x1b[?2026hhello");
        assert!(core.synchronizing());
        assert!(core.frame().is_none());
        std::thread::sleep(std::time::Duration::from_millis(160));
        let _ = core.expire_sync();
        assert!(!core.synchronizing());
        assert!(core
            .frame()
            .unwrap()
            .lines
            .iter()
            .any(|line| text(line) == "hello"));
    }
}
