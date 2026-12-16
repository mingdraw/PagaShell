use super::*;

fn entry(family: u16, host: &[u8], number: &[u8], protocol: &[u8], value: &[u8]) -> Vec<u8> {
    let mut data = family.to_be_bytes().to_vec();
    for field in [host, number, protocol, value] {
        data.extend_from_slice(&(field.len() as u16).to_be_bytes());
        data.extend_from_slice(field);
    }
    data
}

#[test]
fn display_accepts_only_local_endpoints_and_valid_numbers() {
    for invalid in [
        "",
        ":",
        ":0.",
        ":1.-2",
        ":2.3.4",
        "server:0",
        "192.0.2.1:0",
        "localhost:59536",
        "/tmp/unrelated:0",
        "0.0.0.0:0",
        "tcp/remote:1",
        "[::]:0",
    ] {
        assert_eq!(
            Display::parse(invalid),
            Err(Status::InvalidDisplay),
            "{invalid}"
        );
    }
    for (value, socket) in [
        ("localhost:4.1", "127.0.0.1:6004"),
        ("127.0.0.1:4.1", "127.0.0.1:6004"),
        ("[::1]:4.1", "[::1]:6004"),
        ("::1:4.1", "[::1]:6004"),
    ] {
        let display = Display::parse(value).unwrap();
        assert_eq!(display.endpoint, Endpoint::Tcp(socket.parse().unwrap()));
        assert_eq!((display.number, display.screen), (4, 1));
    }
    #[cfg(windows)]
    assert_eq!(Display::parse(":0"), Display::parse("127.0.0.1:0"));
    #[cfg(unix)]
    for value in [":2", "unix:2", "unix/:2.0"] {
        assert_eq!(
            Display::parse(value).unwrap().endpoint,
            Endpoint::Unix("/tmp/.X11-unix/X2".into())
        );
    }
    #[cfg(target_os = "macos")]
    assert_eq!(
        Display::parse("/private/tmp/com.apple.launchd.Example/org.xquartz:0.2")
            .unwrap()
            .endpoint,
        Endpoint::Unix("/private/tmp/com.apple.launchd.Example/org.xquartz:0".into())
    );
}

#[test]
fn selects_only_matching_authority_records_and_prefers_specific_matches() {
    let v4 = Display::parse("127.0.0.1:1").unwrap();
    let v6 = Display::parse("[::1]:1").unwrap();
    let host = b"workstation";
    let mut data = Vec::new();
    for invalid in [
        entry(256, b"elsewhere", b"1", MAGIC, &[1; 16]),
        entry(256, host, b"0", MAGIC, &[1; 16]),
        entry(256, host, b"1", MAGIC, &[1; 15]),
        entry(0, &[192, 0, 2, 1], b"1", MAGIC, &[1; 16]),
        entry(256, host, b"1", b"UNSUPPORTED", &[1; 16]),
    ] {
        data.extend(invalid);
    }
    assert!(v4.cookie(&data, host).is_none());
    data.extend(entry(65535, b"", b"", MAGIC, &[2; 16]));
    assert_eq!(*v4.cookie(&data, host).unwrap(), [2; 16]);
    data.extend(entry(256, host, b"1", MAGIC, &[3; 16]));
    data.extend(entry(256, host, b"", MAGIC, &[4; 16]));
    assert_eq!(*v4.cookie(&data, host).unwrap(), [3; 16]);
    data.extend(entry(
        0,
        &Ipv4Addr::LOCALHOST.octets(),
        b"1",
        MAGIC,
        &[5; 16],
    ));
    data.extend(entry(
        6,
        &Ipv6Addr::LOCALHOST.octets(),
        b"1",
        MAGIC,
        &[6; 16],
    ));
    assert_eq!(*v4.cookie(&data, host).unwrap(), [5; 16]);
    assert_eq!(*v6.cookie(&data, host).unwrap(), [6; 16]);
    #[cfg(unix)]
    assert_eq!(
        *Display::parse(":1").unwrap().cookie(&data, host).unwrap(),
        [3; 16]
    );
    let full = entry(256, host, b"1", MAGIC, &[7; 16]);
    for len in 0..full.len() {
        assert!(v4.cookie(&full[..len], host).is_none());
    }
}

#[tokio::test]
async fn authority_reader_rejects_non_files_and_large_or_truncated_records() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("fixture");
    let display = Display::parse("localhost:0").unwrap();
    for missing in [dir.path(), &path] {
        assert!(matches!(
            display.read_authority(missing, b"local").await,
            Err(Status::NoAuthority)
        ));
    }
    let record = entry(256, b"local", b"0", MAGIC, &[8; 16]);
    std::fs::write(&path, &record).unwrap();
    assert_eq!(
        *display.read_authority(&path, b"local").await.unwrap(),
        [8; 16]
    );
    std::fs::write(&path, &record[..record.len() - 1]).unwrap();
    assert!(matches!(
        display.read_authority(&path, b"local").await,
        Err(Status::NoAuthority)
    ));
    std::fs::File::create(&path)
        .unwrap()
        .set_len(MAX_AUTH_FILE + 1)
        .unwrap();
    assert!(matches!(
        display.read_authority(&path, b"local").await,
        Err(Status::NoAuthority)
    ));
}

#[cfg(unix)]
#[tokio::test]
async fn unix_probe_authenticates_and_checks_the_x11_version() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("X1");
    let listener = tokio::net::UnixListener::bind(&path).unwrap();
    let local = LocalDisplay {
        display: Display {
            endpoint: Endpoint::Unix(path),
            number: 1,
            screen: 0,
        },
        cookie: Zeroizing::new([9; 16]),
    };
    for (header, expected) in [
        ([1, 0, 11, 0, 0, 0, 8, 0], Ok(())),
        ([0; 8], Err(Status::AuthRejected)),
        ([1; 8], Err(Status::LocalUnavailable)),
    ] {
        let probe = async {
            let (mut client, _) = listener.accept().await.unwrap();
            let mut request = [0; SETUP_LEN];
            client.read_exact(&mut request).await.unwrap();
            assert!(crate::ssh_x11::valid_setup(&request, &[9; 16]));
            client.write_all(&header).await.unwrap();
        };
        let (result, ()) = tokio::join!(local.verify(), probe);
        assert_eq!(result, expected);
    }
}
