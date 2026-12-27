use super::*;

fn frame(rows: &str) -> String {
    format!("PAGA_NETWORK_PORTS_V1\nACCESS FULL\n{rows}\nEND_PORTS\n")
}

#[test]
fn ss_combines_families_and_preserves_scopes_and_owner_order() {
    let sample = parse_ports(&frame(
        r#"SS4
tcp LISTEN 0 80 *:80 *:* users:(("previous",pid=30,fd=3),("worker \"A\"",pid=20,fd=9),("nginx",pid=30,fd=4))
SS6
tcp LISTEN 0 80 *:80 *:* users:(("nginx",pid=30,fd=4),("worker \"A\"",pid=20,fd=8))
udp UNCONN 0 0 [fe80::1%en0]:53 [::]:*
udp UNCONN 0 0 [fe80::1]%en0:53 [::]:*"#,
    )).unwrap();
    assert_eq!(sample.count, 2);
    assert!(sample.missing_owners);
    let dns = &sample.table.rows[0];
    assert_eq!(dns.port, 53);
    assert_eq!(dns.addresses.len(), 1);
    assert_eq!(dns.addresses[0].address, "fe80::1%en0");
    assert!(!dns.terminable);
    let http = &sample.table.rows[1];
    assert!(http.terminable);
    assert_eq!(http.addresses.len(), 2);
    assert_eq!(http.addresses[0].address, "0.0.0.0");
    assert_eq!(http.addresses[1].address, "::");
    assert_eq!(http.processes.len(), 2);
    assert_eq!(http.processes[0].pid, 20);
    assert_eq!(http.processes[0].name, "worker \"A\"");
    assert_eq!(http.processes[1].name, "nginx");
}

#[test]
fn missing_conflicting_or_protected_owners_disable_only_that_protocol_and_port() {
    let sample = parse_ports(&frame(
        r#"SS4
tcp LISTEN 0 0 *:53 *:* users:(("named",pid=42,fd=3))
tcp LISTEN 0 0 127.0.0.1:53 *:*
udp UNCONN 0 0 *:53 *:* users:(("named",pid=42,fd=4))
tcp LISTEN 0 0 *:54 *:* users:(("one",pid=99,fd=5))
tcp LISTEN 0 0 127.0.0.1:54 *:* users:(("two",pid=99,fd=6))
tcp LISTEN 0 0 *:55 *:* users:(("init",pid=1,fd=7))"#,
    ))
    .unwrap();
    assert_eq!(sample.count, 6);
    for row in &sample.table.rows {
        assert_eq!(row.terminable, row.protocol == PortProtocol::Udp);
    }
    let tcp = network_port_group(sample.table.clone(), PortProtocol::Tcp, 53);
    assert_eq!(tcp.len(), 2);
    assert!(network_port_group(sample.table, PortProtocol::Udp, 54).is_empty());
}

#[test]
fn lsof_excludes_connected_sockets_and_filters_control_characters() {
    let raw = frame(
        "LSOF\np42\ncTe\u{202e}st\nf1\ntIPv6\nPTCP\nn*:9000\nTST=LISTEN\n\
        f2\ntIPv4\nPTCP\nn127.0.0.1:100->127.0.0.1:200\nTST=ESTABLISHED\n\
        f3\ntIPv4\nPUDP\nn127.0.0.1:110->127.0.0.1:210\n\
        f4\ntIPv6\nPUDP\nn127.0.0.1:5353",
    )
    .replace("ACCESS FULL", "ACCESS LIMITED");
    let sample = parse_ports(&raw).unwrap();
    assert!(sample.limited);
    assert!(!sample.missing_owners);
    assert_eq!(sample.count, 2);
    let rows = &sample.table.rows;
    assert_eq!(rows[0].port, 5353);
    assert!(!rows[0].addresses[0].ipv6);
    assert_eq!(rows[1].addresses[0].address, "::");
    assert_eq!(rows[1].processes[0].name, "Test");
}

#[test]
fn filtered_pages_have_stable_numeric_order_and_bounded_size() {
    let mut rows = String::from("SS4");
    for port in (1..=140).rev() {
        let name = if port % 2 == 0 { "Worker" } else { "Other" };
        rows.push_str(&format!(
            "\ntcp LISTEN 0 1 *:{port} *:* users:((\"{name}\",pid=42,fd=3))"
        ));
    }
    let sample = parse_ports(&frame(&rows)).unwrap();
    let table = sample.table;
    let found = network_port_matches(table.clone(), Some(PortProtocol::Tcp), " WORKer ".into());
    assert_eq!(found.count, 70);
    let first = network_port_page(table.clone(), 0, Some(found.indices.clone()));
    let second = network_port_page(table.clone(), 64, Some(found.indices));
    assert_eq!(first.len(), 64);
    assert_eq!(first[63].port, 128);
    assert_eq!(second.len(), 6);
    assert_eq!(second[0].port, 130);
    assert!(network_port_page(table.clone(), u32::MAX, None).is_empty());
    let numeric = network_port_matches(table.clone(), None, "139".into());
    assert_eq!(numeric.count, 1);
    assert_eq!(
        network_port_page(table, 0, Some(numeric.indices))[0].port,
        139
    );
}

#[test]
fn search_keeps_ownerless_ports_and_respects_protocol_with_empty_query() {
    let raw = frame("SS4\ntcp LISTEN 0 1 *:65535 *:*\nudp UNCONN 0 0 *:123 *:*");
    let table = parse_ports(&raw).unwrap().table;
    let count =
        |protocol, term: &str| network_port_matches(table.clone(), protocol, term.into()).count;
    assert_eq!(count(None, "  "), 2);
    assert_eq!(count(Some(PortProtocol::Udp), ""), 1);
    assert_eq!(count(Some(PortProtocol::Udp), "553"), 0);
    assert_eq!(count(None, "553"), 1);
    assert_eq!(count(None, "065535"), 0);
}

#[test]
fn invalid_frames_are_rejected_without_echoing_input() {
    for invalid in [
        "SS6\ntcp LISTEN 0 0 [fe80::1%en0]%en1:80 *:*",
        "SS6\ntcp LISTEN 0 0 [fe80::1%]:80 *:*",
        "SS4\ntcp LISTEN 0 0 10.0.0.256:22 *:*",
        "SS4\ntcp LISTEN 0 0 *:65536 *:*",
        "SS4\ntcp LISTEN 0 0 *:22 *:* users:((\"private\",pid=0,fd=2))",
        "LSOF\np42\ncprivate\nf3\ntIPv4\nPTCP",
        "SS4\nEND_PORTS\nprivate",
    ] {
        assert_eq!(
            parse_ports(&frame(invalid)).err().unwrap().to_string(),
            INVALID
        );
    }
    assert!(decode_network_ports(vec![0; 2 * 1024 * 1024 + 1]).is_err());
}
