use super::TerminalSize;

const IAC: u8 = 255;
const WILL: u8 = 251;
const WONT: u8 = 252;
const DO: u8 = 253;
const DONT: u8 = 254;
const SB: u8 = 250;
const SE: u8 = 240;
const BINARY: u8 = 0;
const ECHO: u8 = 1;
const SGA: u8 = 3;
const TTYPE: u8 = 24;
const NAWS: u8 = 31;

enum State {
    Data,
    Command,
    Option(u8),
    Sub,
    SubCommand,
}

/// RFC 854, 856, 1073 and 1091. All states survive TCP packet boundaries.
/// Only respond to the peer's requests; do not echo user input locally.
pub(super) struct Telnet {
    state: State,
    us: u32,
    peer: u32,
    sub: Vec<u8>,
    after_cr: bool,
}

impl Telnet {
    pub(super) fn new() -> Self {
        Self {
            state: State::Data,
            us: 0,
            peer: 0,
            sub: Vec::new(),
            after_cr: false,
        }
    }
    pub(super) fn receive(&mut self, data: &[u8], size: TerminalSize) -> (Vec<u8>, Vec<u8>) {
        // Plain data cannot change negotiation state or contain a CR-NUL pair.
        if matches!(self.state, State::Data)
            && !data.is_empty()
            && !data.contains(&IAC)
            && !data.contains(&0)
        {
            self.after_cr = self.peer & 1 == 0 && data.last() == Some(&b'\r');
            return (data.to_vec(), Vec::new());
        }
        let mut display = Vec::with_capacity(data.len());
        let mut reply = Vec::new();
        for &byte in data {
            self.state = match self.state {
                State::Data if byte == IAC => State::Command,
                State::Data => {
                    let binary = self.peer & 1 != 0;
                    if binary || !self.after_cr || byte != 0 {
                        display.push(byte);
                    }
                    self.after_cr = !binary && byte == b'\r';
                    State::Data
                }
                State::Command => match byte {
                    WILL | WONT | DO | DONT => State::Option(byte),
                    SB => {
                        self.sub.clear();
                        State::Sub
                    }
                    _ => {
                        if byte == IAC {
                            display.push(IAC);
                            self.after_cr = false;
                        }
                        State::Data
                    }
                },
                State::Option(verb) => {
                    let (enabled, yes, no, accept) = match verb {
                        DO | DONT => (
                            &mut self.us,
                            WILL,
                            WONT,
                            matches!(byte, BINARY | SGA | TTYPE | NAWS),
                        ),
                        _ => (
                            &mut self.peer,
                            DO,
                            DONT,
                            matches!(byte, BINARY | ECHO | SGA),
                        ),
                    };
                    let mask = 1u32.checked_shl(byte.into()).unwrap_or(0);
                    let was_enabled = *enabled & mask != 0;
                    if matches!(verb, DO | WILL) {
                        if !accept {
                            reply.extend([IAC, no, byte]);
                        } else if !was_enabled {
                            *enabled |= mask;
                            reply.extend([IAC, yes, byte]);
                            if verb == DO && byte == NAWS {
                                reply.extend(self.resize(size));
                            }
                        }
                    } else if was_enabled {
                        *enabled &= !mask;
                        reply.extend([IAC, no, byte]);
                    }
                    State::Data
                }
                State::Sub if byte == IAC => State::SubCommand,
                State::Sub => {
                    if self.sub.len() < 3 {
                        self.sub.push(byte);
                    }
                    State::Sub
                }
                State::SubCommand if byte == SE => {
                    if self.us & (1 << TTYPE) != 0 && self.sub == [TTYPE, 1] {
                        reply.extend([IAC, SB, TTYPE, 0]);
                        reply.extend(b"xterm-256color");
                        reply.extend([IAC, SE]);
                    }
                    State::Data
                }
                State::SubCommand => {
                    if self.sub.len() < 3 {
                        self.sub.push(byte);
                    }
                    State::Sub
                }
            };
        }
        (display, reply)
    }

    pub(super) fn resize(&self, size: TerminalSize) -> Vec<u8> {
        if self.us & (1 << NAWS) == 0 {
            return Vec::new();
        }
        let mut bytes = vec![IAC, SB, NAWS];
        for byte in size
            .cols
            .to_be_bytes()
            .into_iter()
            .chain(size.rows.to_be_bytes())
        {
            bytes.push(byte);
            if byte == IAC {
                bytes.push(IAC);
            }
        }
        bytes.extend([IAC, SE]);
        bytes
    }

    pub(super) fn send(&self, data: &[u8]) -> Vec<u8> {
        let mut bytes = Vec::with_capacity(data.len());
        let mut stream = data.iter().copied().peekable();
        while let Some(byte) = stream.next() {
            match byte {
                IAC => bytes.extend([IAC, IAC]),
                b'\r' if self.us & 1 == 0 => {
                    stream.next_if_eq(&b'\n');
                    bytes.extend(b"\r\n");
                }
                _ => bytes.push(byte),
            }
        }
        bytes
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn plain_data_preserves_cr_and_negotiation_across_packet_boundaries() {
        let mut telnet = Telnet::new();
        let size = TerminalSize { cols: 80, rows: 24 };
        assert_eq!(telnet.receive(b"log\r", size), (b"log\r".to_vec(), vec![]));
        assert_eq!(telnet.receive(b"", size), (vec![], vec![]));
        assert_eq!(telnet.receive(b"\0a\r", size), (b"a\r".to_vec(), vec![]));
        assert_eq!(telnet.receive(b"bc", size), (b"bc".to_vec(), vec![]));
        assert_eq!(telnet.receive(b"\0", size), (vec![0], vec![]));

        assert_eq!(telnet.receive(&[IAC], size), (vec![], vec![]));
        assert_eq!(telnet.receive(&[WILL], size), (vec![], vec![]));
        assert_eq!(
            telnet.receive(&[BINARY], size),
            (vec![], vec![IAC, DO, BINARY])
        );
        assert_eq!(telnet.receive(b"log\r", size), (b"log\r".to_vec(), vec![]));
        assert_eq!(telnet.receive(b"\0", size), (vec![0], vec![]));
    }

    #[test]
    fn fragmented_commands_and_window_negotiation() {
        let mut telnet = Telnet::new();
        let size = TerminalSize {
            cols: 255,
            rows: 25,
        };
        let (mut display, mut reply) = (Vec::new(), Vec::new());
        for byte in [
            65, IAC, IAC, IAC, DO, NAWS, IAC, DO, NAWS, IAC, WILL, ECHO, IAC, WILL, 42, IAC, DO,
            TTYPE, IAC, SB, TTYPE, 1, IAC, SE, 13, 0, 66,
        ] {
            let (text, answer) = telnet.receive(&[byte], size);
            display.extend(text);
            reply.extend(answer);
        }
        assert_eq!(display, [65, 255, 13, 66]);
        assert_eq!(
            reply,
            [
                &[
                    IAC, WILL, NAWS, IAC, SB, NAWS, 0, 255, 255, 0, 25, IAC, SE, IAC, DO, ECHO,
                    IAC, DONT, 42, IAC, WILL, TTYPE, IAC, SB, TTYPE, 0
                ][..],
                b"xterm-256color",
                &[IAC, SE]
            ]
            .concat()
        );
        assert_eq!(telnet.send(&[255, 13, 10, 13]), [255, 255, 13, 10, 13, 10]);
        telnet.receive(&[IAC, DONT, NAWS], size);
        assert!(telnet.resize(size).is_empty());
    }
}
