//! The display and its credentials come exclusively from the local process.
//! Neither an imported service nor a peer can supply an address or a path.
use std::env;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::path::{Path, PathBuf};
use std::time::Duration;

use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::time::timeout;
use zeroize::Zeroizing;

use super::{Cookie, Status, MAGIC, SETUP_LEN};

const MAX_AUTH_FILE: u64 = 1024 * 1024;

#[derive(Debug, PartialEq)]
enum Endpoint {
    #[cfg(unix)]
    Unix(PathBuf),
    Tcp(SocketAddr),
}

#[derive(Debug, PartialEq)]
struct Display {
    endpoint: Endpoint,
    number: u16,
    screen: u32,
}

impl Display {
    fn parse(value: &str) -> Result<Self, Status> {
        let (host, suffix) = value.rsplit_once(':').ok_or(Status::InvalidDisplay)?;
        let (number, screen) = suffix.split_once('.').unwrap_or((suffix, "0"));
        if !number
            .bytes()
            .chain(screen.bytes())
            .all(|c| c.is_ascii_digit())
        {
            return Err(Status::InvalidDisplay);
        }
        let number: u16 = number.parse().map_err(|_| Status::InvalidDisplay)?;
        let screen: u32 = screen.parse().map_err(|_| Status::InvalidDisplay)?;
        let tcp = |ip| -> Result<Endpoint, Status> {
            let port = 6000u16.checked_add(number).ok_or(Status::InvalidDisplay)?;
            Ok(Endpoint::Tcp(SocketAddr::new(ip, port)))
        };
        let endpoint = match host {
            #[cfg(unix)]
            "" | "unix" | "unix/" => Endpoint::Unix(format!("/tmp/.X11-unix/X{number}").into()),
            #[cfg(windows)]
            "" => tcp(Ipv4Addr::LOCALHOST.into())?,
            "localhost" | "127.0.0.1" => tcp(Ipv4Addr::LOCALHOST.into())?,
            "[::1]" | "::1" => tcp(Ipv6Addr::LOCALHOST.into())?,
            // XQuartz uses an absolute launchd socket ending in e.g. org.xquartz:0.
            #[cfg(target_os = "macos")]
            path if path.starts_with('/') && path.ends_with("/org.xquartz") => {
                Endpoint::Unix(format!("{path}:{number}").into())
            }
            _ => return Err(Status::InvalidDisplay),
        };
        Ok(Self {
            endpoint,
            number,
            screen,
        })
    }

    async fn local() -> Result<Self, Status> {
        if let Some(value) = env::var_os("DISPLAY").filter(|v| !v.is_empty()) {
            return Self::parse(value.to_str().ok_or(Status::InvalidDisplay)?);
        }
        #[cfg(target_os = "macos")]
        {
            // An already-running GUI app can predate XQuartz's launchd setup.
            let output = tokio::process::Command::new("/bin/launchctl")
                .args(["getenv", "DISPLAY"])
                .kill_on_drop(true)
                .output()
                .await
                .map_err(|_| Status::NoDisplay)?;
            let value = std::str::from_utf8(&output.stdout)
                .unwrap_or_default()
                .trim();
            if output.status.success() && !value.is_empty() {
                return Self::parse(value);
            }
        }
        #[cfg(windows)]
        return Self::parse("127.0.0.1:0");
        #[cfg(not(windows))]
        Err(Status::NoDisplay)
    }

    // Xauthority records use network byte order regardless of the X client's order.
    // Match the display number AND address. In particular, never grab the first
    // cookie for an unrelated host that happens to have the same display number.
    fn cookie(&self, mut data: &[u8], hostname: &[u8]) -> Option<Cookie> {
        fn number(data: &mut &[u8]) -> Option<u16> {
            Some(u16::from_be_bytes(data.split_off(..2)?.try_into().ok()?))
        }
        fn field<'a>(data: &mut &'a [u8]) -> Option<&'a [u8]> {
            let n = usize::from(number(data)?);
            data.split_off(..n)
        }

        let display = self.number.to_string();
        let mut best = None;
        let mut best_score = 0;
        while !data.is_empty() {
            let family = number(&mut data)?;
            let address = field(&mut data)?;
            let index = field(&mut data)?;
            let name = field(&mut data)?;
            let value = field(&mut data)?;
            if name != MAGIC
                || value.len() != 16
                || (!index.is_empty() && index != display.as_bytes())
            {
                continue;
            }
            let score = match (family, &self.endpoint) {
                (0, Endpoint::Tcp(addr))
                    if addr.ip() == IpAddr::V4(Ipv4Addr::LOCALHOST)
                        && address == Ipv4Addr::LOCALHOST.octets() =>
                {
                    6
                }
                (6, Endpoint::Tcp(addr))
                    if addr.ip() == IpAddr::V6(Ipv6Addr::LOCALHOST)
                        && address == Ipv6Addr::LOCALHOST.octets() =>
                {
                    6
                }
                (256, _) if !hostname.is_empty() && address == hostname => 4,
                (65535, _) => 2,
                _ => continue,
            } + u8::from(!index.is_empty());
            if score > best_score {
                best_score = score;
                best = Some(Zeroizing::new(value.try_into().ok()?));
            }
        }
        best
    }

    async fn authority(&self) -> Result<Cookie, Status> {
        let path = env::var_os("XAUTHORITY")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .or_else(|| env::home_dir().map(|dir| dir.join(".Xauthority")))
            .ok_or(Status::NoAuthority)?;
        self.read_authority(&path, &local_hostname()).await
    }

    async fn read_authority(&self, path: &Path, hostname: &[u8]) -> Result<Cookie, Status> {
        let meta = tokio::fs::metadata(path)
            .await
            .map_err(|_| Status::NoAuthority)?;
        if !meta.is_file() || meta.len() > MAX_AUTH_FILE {
            return Err(Status::NoAuthority);
        }
        let mut data = Zeroizing::new(Vec::with_capacity(meta.len() as usize));
        tokio::fs::File::open(path)
            .await
            .map_err(|_| Status::NoAuthority)?
            .take(MAX_AUTH_FILE + 1)
            .read_to_end(&mut data)
            .await
            .map_err(|_| Status::NoAuthority)?;
        if data.len() as u64 > MAX_AUTH_FILE {
            return Err(Status::NoAuthority);
        }
        self.cookie(&data, hostname).ok_or(Status::NoAuthority)
    }
}

fn local_hostname() -> Vec<u8> {
    if let Some(value) = env::var_os("XAUTHLOCALHOSTNAME").filter(|v| !v.is_empty()) {
        return value.as_encoded_bytes().to_vec();
    }
    #[cfg(unix)]
    {
        let mut name = [0u8; 256];
        // SAFETY: gethostname receives a writable buffer and its exact capacity.
        if unsafe { libc::gethostname(name.as_mut_ptr().cast(), name.len()) } == 0 {
            return name
                .split(|ch| *ch == 0)
                .next()
                .unwrap_or_default()
                .to_vec();
        }
    }
    env::var("COMPUTERNAME").unwrap_or_default().into_bytes()
}

pub(super) trait XSocket: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> XSocket for T {}

pub(crate) struct LocalDisplay {
    display: Display,
    cookie: Cookie,
}

impl LocalDisplay {
    pub(super) fn screen(&self) -> u32 {
        self.display.screen
    }

    pub(super) async fn discover() -> Result<Self, Status> {
        timeout(Duration::from_secs(3), async {
            let display = Display::local().await?;
            let cookie = display.authority().await?;
            let local = Self { display, cookie };
            local.verify().await?;
            Ok(local)
        })
        .await
        .unwrap_or(Err(Status::LocalUnavailable))
    }

    // Check the server and authentication before reporting success to the UI.
    async fn verify(&self) -> Result<(), Status> {
        let mut setup = Zeroizing::new([0; SETUP_LEN]);
        setup[0] = b'l';
        setup[2] = 11;
        setup[6] = MAGIC.len() as u8;
        setup[8] = 16;
        setup[12..12 + MAGIC.len()].copy_from_slice(MAGIC);
        self.connect(&mut setup).await?;
        Ok(())
    }

    pub(super) async fn connect(
        &self,
        setup: &mut [u8; SETUP_LEN],
    ) -> Result<(Box<dyn XSocket>, [u8; 8]), Status> {
        let mut socket: Box<dyn XSocket> = match &self.display.endpoint {
            #[cfg(unix)]
            Endpoint::Unix(path) => Box::new(
                tokio::net::UnixStream::connect(path)
                    .await
                    .map_err(|_| Status::LocalUnavailable)?,
            ),
            Endpoint::Tcp(address) => {
                let socket = TcpStream::connect(address)
                    .await
                    .map_err(|_| Status::LocalUnavailable)?;
                let _ = socket.set_nodelay(true);
                Box::new(socket)
            }
        };
        setup[SETUP_LEN - 16..].copy_from_slice(self.cookie.as_slice());
        let written = socket.write_all(setup).await;
        setup[SETUP_LEN - 16..].fill(0);
        written.map_err(|_| Status::LocalUnavailable)?;
        let mut response = [0; 8];
        socket
            .read_exact(&mut response)
            .await
            .map_err(|_| Status::LocalUnavailable)?;
        if response[0] != 1 {
            return Err(Status::AuthRejected);
        }
        let decode = if setup[0] == b'l' {
            u16::from_le_bytes
        } else {
            u16::from_be_bytes
        };
        if decode([response[2], response[3]]) != 11 || decode([response[4], response[5]]) != 0 {
            return Err(Status::LocalUnavailable);
        }
        Ok((socket, response))
    }

    #[cfg(test)]
    pub(crate) fn test_server(address: SocketAddr, cookie: [u8; 16]) -> Self {
        Self {
            display: Display {
                endpoint: Endpoint::Tcp(address),
                number: 0,
                screen: 2,
            },
            cookie: Zeroizing::new(cookie),
        }
    }
}

#[cfg(test)]
mod tests;
