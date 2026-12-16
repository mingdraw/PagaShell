use super::*;
use std::io::Write;
use std::process::{Command, Output, Stdio};
use tempfile::TempDir;

// Only run against a shell function scoped to the disposable test directory.
// The function takes precedence over the machine's crontab executable.
const FIXTURE: &str = r#"
crontab() {
    case "$1" in
        -l)
            if [ -f denied ]; then echo 'denied: private diagnostics' >&2; return 1; fi
            if [ -f table ]; then cat table; return; fi
            echo "no crontab for $(id -un)" >&2
            return 1 ;;
        -)
            if [ -f refuse ]; then echo 'invalid private content' >&2; return 1; fi
            cat >table
            if [ -f race ]; then echo '# concurrent edit' >>table; fi
            return 0 ;;
        *) exit 99 ;;
    esac
}
"#;

fn run(home: &TempDir, args: &str, input: &[u8]) -> Output {
    let script = format!("{FIXTURE}\n{}", include_str!("crontab.sh"));
    let mut child = Command::new("/bin/sh")
        .args(["-c", &script, "test-crontab"])
        .args(args.split_whitespace())
        .current_dir(home.path())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(input).unwrap();
    child.wait_with_output().unwrap()
}

fn write(home: &TempDir, before: &str, after: &str) -> Output {
    let args = format!("write {} {}", before.len(), after.len());
    run(home, &args, [before, after].concat().as_bytes())
}

#[test]
fn edits_are_literal_and_an_empty_table_is_not_a_read_error() {
    let dir = tempfile::tempdir().unwrap();
    let read = run(&dir, "read", &[]);
    assert!(read.status.success());
    assert!(parse(&read.stdout).unwrap().content.is_empty());
    let text =
        "# 备份\nPATH=/usr/bin\n0 8 * * * echo '$(touch unexpected)' \"quoted\" \\% # note\n";
    let added = write(&dir, "", text);
    assert!(added.status.success(), "{added:?}");
    assert_eq!(parse(&added.stdout).unwrap().content, text);
    assert!(!dir.path().join("unexpected").exists());
    let edited = write(&dir, text, "@weekly echo ok\n");
    assert_eq!(parse(&edited.stdout).unwrap().content, "@weekly echo ok\n");
    let deleted = write(&dir, "@weekly echo ok\n", "");
    assert!(parse(&deleted.stdout).unwrap().content.is_empty());
}

#[test]
fn conflicts_incomplete_input_and_failures_do_not_overwrite_the_table() {
    let dir = tempfile::tempdir().unwrap();
    let table = dir.path().join("table");
    std::fs::write(&table, "# original\n").unwrap();
    assert_eq!(write(&dir, "# outdated\n", "").status.code(), Some(42));
    assert_eq!(
        run(&dir, "write 11 2", b"# original\n").status.code(),
        Some(41)
    );
    std::fs::write(dir.path().join("refuse"), "").unwrap();
    let rejected = write(&dir, "# original\n", "");
    assert_eq!(rejected.status.code(), Some(43));
    assert!(rejected.stderr.is_empty());
    std::fs::write(dir.path().join("denied"), "").unwrap();
    let denied = run(&dir, "read", &[]);
    assert_eq!(denied.status.code(), Some(41));
    assert!(denied.stderr.is_empty());
    assert_eq!(write(&dir, "", "# new\n").status.code(), Some(41));
    assert_eq!(std::fs::read_to_string(table).unwrap(), "# original\n");
}

#[test]
fn install_is_verified_and_invalid_frames_are_rejected() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("race"), "").unwrap();
    assert_eq!(write(&dir, "", "# new\n").status.code(), Some(49));
    let frame = b"PAGASHELL_CRON\tu\t2026-01-01T00:00:00\tUTC +0000\t1\n";
    for suffix in [b"".as_slice(), b"xx", b"\0", b"\xff"] {
        assert!(parse(&[frame.as_slice(), suffix].concat()).is_err());
    }
    assert!(parse(b"banner\n").is_err());
}
