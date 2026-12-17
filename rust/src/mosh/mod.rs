//! PagaShell's client for Mosh SSP v2. SSH provides the trusted peer and a
//! one-session key. The UDP transport never needs credentials or a subprocess.
//!
//! Protocol references: https://mosh.org/mosh-paper.pdf and the wire schemas
//! at https://github.com/mobile-shell/mosh/tree/mosh-1.4.0/src/protobufs.

mod input;
mod packet;
mod paint;
mod protocol;
mod screen;
mod session;

use std::net::SocketAddr;

use base64::{engine::general_purpose::STANDARD_NO_PAD, Engine};
use zeroize::Zeroizing;

pub(crate) use session::Session;

/// Neither cloneable nor printable. In particular two senders must never
/// independently start their sequence numbers with the same session key.
pub(crate) struct Bootstrap {
    peer: SocketAddr,
    key: Zeroizing<[u8; 16]>,
}

impl Bootstrap {
    pub(crate) fn parse(mut peer: SocketAddr, stdout: &[u8]) -> Result<Self, ()> {
        let mut result = None;
        for line in stdout.split(|&b| b == b'\n') {
            let line = line.trim_ascii();
            let mut words = line
                .split(|b| b.is_ascii_whitespace())
                .filter(|w| !w.is_empty());
            if words.next() != Some(b"MOSH") || words.next() != Some(b"CONNECT") {
                continue;
            }
            let port = words.next().ok_or(())?;
            let encoded = words.next().ok_or(())?;
            if words.next().is_some()
                || result.is_some()
                || encoded.len() != 22
                || !port.iter().all(u8::is_ascii_digit)
                || port.starts_with(b"0")
            {
                return Err(());
            }
            let port = std::str::from_utf8(port)
                .map_err(|_| ())?
                .parse()
                .map_err(|_| ())?;
            let mut key = Zeroizing::new([0u8; 16]);
            STANDARD_NO_PAD
                .decode_slice(encoded, &mut *key)
                .map_err(|_| ())?;
            // Only the port comes from MOSH CONNECT. Keep the verified SSH
            // endpoint intact, including the interface for link-local IPv6.
            peer.set_port(port);
            result = Some(Self { peer, key });
        }
        result.ok_or(())
    }

    pub(crate) fn server_addr(&self) -> SocketAddr {
        self.peer
    }
}

#[cfg(test)]
impl std::fmt::Debug for Bootstrap {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Bootstrap { <redacted> }")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reject_malformed_or_ambiguous_bootstrap_keys_and_ports() {
        let token = "AAECAwQFBgcICQoLDA0ODw";
        let parse = |s: &str| Bootstrap::parse(([127, 0, 0, 1], 22).into(), s.as_bytes());
        let valid = format!("MOSH CONNECT 60000 {token}");
        let auth = parse(&format!("welcome\r\n{valid}\r\n")).unwrap();
        assert_eq!(*auth.key, std::array::from_fn(|i| i as u8));
        assert!(!format!("{auth:?}").contains(token));
        for line in [
            format!("{valid}\n{valid}"),
            format!("MOSH CONNECT 0 {token}"),
            format!("MOSH CONNECT 65536 {token}"),
            format!("MOSH CONNECT +1234 {token}"),
            format!("{valid}=="),
            format!("{valid} extra"),
            format!("{valid}\nMOSH CONNECT"),
            valid.replace("Dw", "Dx"),
            valid.replace("Dw", "$$"),
            format!("bogus {valid}"),
        ] {
            assert!(parse(&line).is_err());
        }
    }
}
