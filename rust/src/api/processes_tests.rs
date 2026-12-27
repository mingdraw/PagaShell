use super::*;

const START: &str = "Fri Nov 6 14:20:00 2026";
fn table(time: &str, rows: &str) -> Vec<u8> {
    format!("login banner\nPAGA_PROCESSES_V1\nTIME {time}\nMEMORY 1073741824\nPROCESSES\n{rows}\nPAGA_PROCESSES_END\n").into_bytes()
}

#[test]
fn compares_only_matching_session_pid_and_start_time() {
    let row = |seconds: u32, time: &str| format!("42 user 3.5 102400 0:{seconds} {time} My Worker");
    let first = parse_processes(&table("1000", &row(10, START)), Some(1), None).unwrap();
    for (session, time, seconds, start, expected) in [
        (1, "1003", 16, START, 200.0),
        (2, "1003", 16, START, 3.5),
        (1, "1000", 16, START, 3.5),
        (1, "999", 16, START, 3.5),
        (1, "1003", 1, START, 3.5),
        (1, "1003", 16, "Fri Nov 6 14:21:00 2026", 3.5),
    ] {
        let next = parse_processes(
            &table(time, &row(seconds, start)),
            Some(session),
            Some(&first.table),
        )
        .unwrap();
        let p = next.table.lookup(42).unwrap();
        assert_eq!(p.cpu_percent, expected);
        assert_eq!(p.memory_percent, 9.765625);
    }
}

#[test]
fn parses_linux_and_macos_without_duplicate_or_partial_processes() {
    let rows = "42 rocky 125.5 102400 2-01:02:03 Fri Nov  6 14:20:00 2026 /usr/bin/CPU Worker\n\
                81 user 12.3 2048 3:02.57 Fri Nov  6 14:20:00 2026 /Applications/My App.app/Contents/MacOS/My App\n\
                1 user 0.0 1024 10:01:02.10 Fri Nov  6 14:21:00 2026 launchd";
    let sample =
        decode_processes(table("1000.25", &format!("broken\n{rows}\n{rows}")), None).unwrap();
    assert_eq!(sample.count, 3);
    assert_eq!(sample.memory_total, 1073741824);
    assert_eq!(sample.sampled_at_seconds, 1000.25);
    let p = &sample.table.rows[0];
    assert_eq!(p.name, "/usr/bin/CPU Worker");
    assert_eq!(p.started_at, START);
    assert_eq!(p.user, "rocky");
    assert_eq!(p.memory_bytes, 104857600);
    assert_eq!(p.cpu_percent, 125.5);
    assert_eq!(p.cpu_seconds, 176523.0);
    assert_eq!(sample.table.rows[1].cpu_seconds, 182.57);
    assert!(sample.table.rows[1].name.ends_with("/My App"));
    assert_eq!(sample.table.rows[2].cpu_seconds, 36062.1);
    assert_eq!(decode_processes(table("1", ""), None).unwrap().count, 0);
    for raw in [
        vec![],
        table("1", "broken"),
        table("NaN", rows),
        table(
            "1",
            "42 root 0 9223372036854775807 0:00 Fri Nov 6 14:20:00 2026 huge",
        ),
        b"PAGA_PROCESSES_V1\nTIME 1\nMEMORY 1\nPROCESSES\n".to_vec(),
        b"PAGA_PROCESSES_V1\nTIME 1\nMEMORY 0\nPROCESSES\nPAGA_PROCESSES_END\n".to_vec(),
    ] {
        assert!(decode_processes(raw, None).is_err());
    }
    let unsupported = b"PAGA_PROCESSES_V1\nUNSUPPORTED\nPAGA_PROCESSES_END\n".to_vec();
    assert_eq!(
        decode_processes(unsupported, None)
            .err()
            .unwrap()
            .to_string(),
        "进程管理仅支持 Linux 和 macOS"
    );
}

#[test]
fn pages_are_bounded_sorted_and_searchable() {
    let rows = (1..=151)
        .map(|pid| format!("{pid} User {pid} 10 0:10 {START} worker {pid}"))
        .collect::<Vec<_>>()
        .join("\n");
    let sample = decode_processes(table("1", &rows), None).unwrap();
    let t = sample.table;
    let first = process_page(t.clone(), 0, Some(false), None);
    assert_eq!(first.len(), 64);
    assert_eq!(first[0].pid, 151);
    let last = process_page(t.clone(), 128, Some(true), None);
    assert_eq!(last.len(), 23);
    assert_eq!(last[0].pid, 129);
    let matches = process_matches(t.clone(), false, " WORKER 15 ".into());
    let matches = process_page(t.clone(), 0, None, Some(matches.indices));
    assert_eq!(
        matches.iter().map(|r| r.pid).collect::<Vec<_>>(),
        [151, 150, 15]
    );
    assert_eq!(process_matches(t.clone(), true, "user".into()).count, 151);
    assert!(process_page(t.clone(), u32::MAX, None, None).is_empty());
    assert!(process_by_pid(t, 900).is_none());
}

#[test]
fn search_matches_unicode_names_and_decimal_substrings_without_padding() {
    let rows = format!("2147483647 Üser 1 10 0:10 {START} 工作Ê程");
    let t = decode_processes(table("1", &rows), None).unwrap().table;
    for (query, count) in [
        (" ", 1),
        (" 作ê ", 1),
        ("üSE", 1),
        ("4748", 1),
        ("2147483647", 1),
        ("02147483647", 0),
        ("2147483648", 0),
        ("user", 0),
    ] {
        assert_eq!(
            process_matches(t.clone(), false, query.into()).count,
            count,
            "{query}"
        );
    }
}

#[test]
fn details_validate_identity_framing_and_scrub_controls() {
    let data = |path: &str| {
        format!("PAGA_PROCESS_DETAILS_V1\n42 12 rocky 125.5 9.8 102400 2097152 S+ -5 1-02:03:04 3:02.57 {START} worker\nPAGA_PROCESS_PATH\0{path}\0\nPAGA_PROCESS_DETAILS_END\n")
    };
    for path in [
        "/usr/bin/worker (deleted)",
        "/Apps/My\nApp\tFile",
        "worker",
        "",
    ] {
        let info = decode_process_details(data(path).into_bytes(), 42, START.into()).unwrap();
        assert_eq!(info.process.pid, 42);
        assert_eq!(info.process.memory_percent, 9.8);
        assert_eq!(info.process.cpu_seconds, 182.57);
        assert_eq!(info.process.memory_bytes, 104857600);
        assert_eq!(info.process.cpu_percent, 125.5);
        assert_eq!(info.process.name, "worker");
        assert_eq!(info.parent_pid, 12);
        assert_eq!(info.nice, -5);
        assert_eq!(info.state, "S+");
        assert_eq!(info.elapsed, "1-02:03:04");
        assert_eq!(info.virtual_memory_bytes, 2147483648);
        assert_eq!(
            info.executable_path,
            path.starts_with('/')
                .then(|| path.replace(['\n', '\t'], "�"))
        );
    }
    for path in [
        String::new(),
        data("/bin/x\0bad"),
        data("").replace("125.5", "NaN"),
        data("").replace("\0\nPAGA_PROCESS_DETAILS_END", "\nPAGA_PROCESS_DETAILS_END"),
        data("").replace("PAGA_PROCESS_DETAILS_END", ""),
    ] {
        assert!(decode_process_details(path.into_bytes(), 42, START.into()).is_err());
    }
    for (pid, start) in [(81, START), (42, "Fri Nov 6 14:21:00 2026")] {
        assert_eq!(
            decode_process_details(data("").into_bytes(), pid, start.into())
                .unwrap_err()
                .to_string(),
            CHANGED
        );
    }
}
