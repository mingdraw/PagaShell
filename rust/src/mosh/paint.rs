//! Rare SSP branch recovery and history compaction. Reconstruct a *visible*
//! screen with the application's existing terminal emulator, without scrollback
//! or event listeners. No past escape sequence is sent to the renderer twice.
use std::fmt::Write;

use alacritty_terminal::event::VoidListener;
use alacritty_terminal::grid::Dimensions as GridSize;
use alacritty_terminal::index::{Column, Line};
use alacritty_terminal::term::cell::{Cell, Flags};
use alacritty_terminal::term::{Config, Term, TermMode};
use alacritty_terminal::vte::ansi::{Color, Processor};

use super::protocol::{Dimensions, MAX_MESSAGE};
use super::screen::Image;

impl GridSize for Dimensions {
    fn columns(&self) -> usize {
        self.cols as usize
    }
    fn screen_lines(&self) -> usize {
        self.rows as usize
    }
    fn total_lines(&self) -> usize {
        self.screen_lines()
    }
}

pub(super) fn redraw(image: &Image) -> Option<Vec<u8>> {
    let mut edits = vec![image];
    let mut first = image;
    while let Some(parent) = first.parent.as_deref() {
        first = parent;
        edits.push(parent);
    }
    let config = Config {
        scrolling_history: 0,
        ..Default::default()
    };
    let mut term = Term::new(config, &first.size, VoidListener);
    let mut parser: Processor = Processor::new();
    let mut size = first.size;
    for edit in edits.into_iter().rev() {
        if size != edit.size {
            term.resize(edit.size);
            size = edit.size;
        }
        parser.advance(&mut term, &edit.vt);
    }
    parser.stop_sync(&mut term);
    paint(&term)
}

fn paint(term: &Term<VoidListener>) -> Option<Vec<u8>> {
    let mode = term.mode();
    // Switch screen buffer BEFORE clearing or painting cells/cursor so ?1049h
    // never wipes the just-painted alternate screen or writes to the wrong buffer.
    let mut out = String::from(if mode.contains(TermMode::ALT_SCREEN) {
        "\x1b[?1049h"
    } else {
        "\x1b[?1049l"
    });
    // Clear from home to the end of the viewport, preserving scrollback.
    out.push_str("\x1b[?25l\x1b[?6l\x1b[4l\x1b[?7h\x1b[r\x1b[0m\x1b[H\x1b[J");
    let grid = term.grid();
    let blank = Cell::default();
    let mut previous = &blank;
    for y in 0..grid.screen_lines() {
        let row = &grid[Line(y as i32)];
        let Some(end) = (0..grid.columns()).rfind(|&x| row[Column(x)] != blank) else {
            continue;
        };
        write!(out, "\x1b[{};1H", y + 1).ok()?;
        for x in 0..=end {
            let cell = &row[Column(x)];
            if cell.flags.contains(Flags::WIDE_CHAR_SPACER) {
                continue;
            }
            if cell.fg != previous.fg || cell.bg != previous.bg || cell.flags != previous.flags {
                style(&mut out, cell);
                previous = cell;
            }
            glyph(&mut out, cell);
        }
        if out.len() > MAX_MESSAGE {
            return None;
        }
    }

    out.push_str("\x1b[?1000;1002;1003;1005;1006l");
    for (flag, code) in [
        (TermMode::APP_CURSOR, 1),
        (TermMode::ORIGIN, 6),
        (TermMode::LINE_WRAP, 7),
        (TermMode::MOUSE_REPORT_CLICK, 1000),
        (TermMode::MOUSE_DRAG, 1002),
        (TermMode::MOUSE_MOTION, 1003),
        (TermMode::FOCUS_IN_OUT, 1004),
        (TermMode::UTF8_MOUSE, 1005),
        (TermMode::SGR_MOUSE, 1006),
        (TermMode::BRACKETED_PASTE, 2004),
        (TermMode::SHOW_CURSOR, 25),
    ] {
        let toggle = if mode.contains(flag) { 'h' } else { 'l' };
        write!(out, "\x1b[?{code}{toggle}").ok()?;
    }
    out.push_str(if mode.contains(TermMode::APP_KEYPAD) {
        "\x1b="
    } else {
        "\x1b>"
    });
    let cursor = &grid.cursor;
    let y = cursor.point.line;
    let mut x = cursor.point.column.0;
    if cursor.input_needs_wrap && grid[y][Column(x)].flags.contains(Flags::WIDE_CHAR_SPACER) {
        x = x.saturating_sub(1);
    }
    write!(out, "\x1b[{};{}H", y.0 + 1, x + 1).ok()?;
    if cursor.input_needs_wrap {
        let last = &grid[y][Column(x)];
        style(&mut out, last);
        glyph(&mut out, last);
    }
    if mode.contains(TermMode::INSERT) {
        out.push_str("\x1b[4h");
    }
    style(&mut out, &cursor.template);
    Some(out.into_bytes())
}

fn glyph(out: &mut String, cell: &Cell) {
    out.push(if cell.c.is_control() { ' ' } else { cell.c });
    if let Some(extra) = cell.zerowidth() {
        out.extend(extra.iter().filter(|c| !c.is_control()));
    }
}

fn style(out: &mut String, cell: &Cell) {
    out.push_str("\x1b[0");
    for (flag, code) in [
        (Flags::BOLD, ";1"),
        (Flags::DIM, ";2"),
        (Flags::ITALIC, ";3"),
        (Flags::ALL_UNDERLINES, ";4"),
        (Flags::INVERSE, ";7"),
        (Flags::HIDDEN, ";8"),
        (Flags::STRIKEOUT, ";9"),
    ] {
        if cell.flags.intersects(flag) {
            out.push_str(code);
        }
    }
    for (color, code) in [(cell.fg, 38), (cell.bg, 48)] {
        match color {
            Color::Indexed(index) => write!(out, ";{code};5;{index}").unwrap(),
            Color::Spec(rgb) => write!(out, ";{code};2;{};{};{}", rgb.r, rgb.g, rgb.b).unwrap(),
            Color::Named(name) if (name as usize) < 16 => {
                let index = name as usize;
                let normal = if code == 38 { 30 } else { 40 };
                let ansi = normal + index % 8 + if index >= 8 { 60 } else { 0 };
                write!(out, ";{ansi}").unwrap();
            }
            Color::Named(_) => (),
        }
    }
    out.push('m');
}

#[cfg(test)]
mod tests {
    use super::*;

    fn render(bytes: &[u8]) -> Term<VoidListener> {
        let mut term = Term::new(Config::default(), &Dimensions::new(20, 4), VoidListener);
        let mut parser: Processor = Processor::new();
        parser.advance(&mut term, bytes);
        term
    }

    #[test]
    fn repaint_restores_cursor_modes_color_and_unicode_without_replaying_events() {
        let source = render(
            concat!(
                "\x1b]0;old title\x07\x07\x1b[?25l\x1b[?2004h\x1b[?1h",
                "\x1b[1;3;31;48;5;26m中文e\u{301}",
                "\x1b[3;2H\x1b[0;38;2;9;80;190;4mtext",
            )
            .as_bytes(),
        );
        let snapshot = paint(&source).unwrap();
        assert!(!snapshot.contains(&7));
        assert!(!snapshot.windows(9).any(|w| w == b"old title"));
        let restored = render(&snapshot);
        assert_eq!(source.mode(), restored.mode());
        assert_eq!(source.grid().cursor.point, restored.grid().cursor.point);
        assert_eq!(
            source.grid().cursor.template,
            restored.grid().cursor.template
        );
        for y in 0..4 {
            for x in 0..20 {
                assert_eq!(
                    source.grid()[Line(y)][Column(x)],
                    restored.grid()[Line(y)][Column(x)]
                );
            }
        }
    }

    #[test]
    fn repaint_preserves_pending_wrap_at_the_right_margin() {
        let source = render("123456789012345678中".as_bytes());
        assert!(source.grid().cursor.input_needs_wrap);
        let restored = render(&paint(&source).unwrap());
        assert_eq!(restored.grid().cursor.point, source.grid().cursor.point);
        assert!(restored.grid().cursor.input_needs_wrap);
    }

    #[test]
    fn repaint_preserves_alt_screen_origin_and_insert_modes_without_clobbering_cells() {
        let source = render(
            concat!(
                "\x1b[?1049h",
                "\x1b[2;4r\x1b[?6h\x1b[4h",
                "\x1b[2;3Halt-cell",
            )
            .as_bytes(),
        );
        assert!(source.mode().contains(TermMode::ALT_SCREEN));
        assert!(source.mode().contains(TermMode::ORIGIN));
        assert!(source.mode().contains(TermMode::INSERT));

        let snapshot = paint(&source).unwrap();
        let restored = render(&snapshot);
        assert_eq!(restored.mode(), source.mode());
        assert_eq!(restored.grid().cursor.point, source.grid().cursor.point);
        for y in 0..4 {
            for x in 0..20 {
                assert_eq!(
                    restored.grid()[Line(y)][Column(x)],
                    source.grid()[Line(y)][Column(x)]
                );
            }
        }

        // Branch recovery from alt screen back to primary screen must exit ?1049
        // before painting primary cells.
        let primary = render(b"main-prompt");
        let back_to_primary = paint(&primary).unwrap();
        let mut live = source;
        let mut parser: Processor = Processor::new();
        parser.advance(&mut live, &back_to_primary);
        assert!(!live.mode().contains(TermMode::ALT_SCREEN));
        assert_eq!(live.grid()[Line(0)][Column(0)].c, 'm');
    }
}
