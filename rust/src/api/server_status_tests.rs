use super::*;

const LINUX: &str = "PAGASHELL_STATUS_OS\nLinux\nPAGASHELL_STATUS_UPTIME\n100\nPAGASHELL_STATUS_CPU\ncpu 100 20 30 800 10 5 5 30 15 2\ncpu0 50 10 15 400 5 2 3 15 7 1\nPAGASHELL_STATUS_MEMORY\nMemTotal: 1000 kB\nMemAvailable: 500 kB\nPAGASHELL_STATUS_NETWORK\neth0: 100 1 0 0 0 0 0 0 200 1 0 0 0 0 0 0\nPAGASHELL_STATUS_DISKS\nnvme0n1 10 0 100 5 20 0 200 10 0 15 15\nPAGASHELL_STATUS_FILESYSTEMS\n/dev/sda1 1000 400 500 44% /\nPAGASHELL_STATUS_END\n";

#[test]
fn inconsistent_linux_memory_statistics_clamp_to_available_range() {
    let text = LINUX.replace(
        "MemAvailable: 500 kB",
        "MemFree: 2 kB\nBuffers: 1 kB\nShmem: 100 kB\nSwapTotal: 100 kB\nSwapFree: 120 kB",
    );
    let sample = parse_status(&text, None, None).unwrap();
    assert_eq!(sample.memory_available, 0);
    assert_eq!(sample.swap_used, Some(0));
    let high = LINUX.replace("MemAvailable: 500 kB", "MemAvailable: 1100 kB");
    let sample = parse_status(&high, None, None).unwrap();
    assert_eq!(sample.memory_available, sample.memory_total);
}

#[test]
fn status_deltas_use_only_the_last_accepted_sample_from_the_same_session() {
    let old = parse_status(LINUX, Some(3), None).unwrap();
    assert!(old.cpu_fraction.is_none());
    assert_eq!(old.baseline.counters.cpu.total, 1000);
    assert_eq!(old.baseline.counters.cpu.idle, 810);
    assert_eq!(old.baseline.counters.cores[&0].idle, 405);
    assert_eq!(old.baseline.counters.cores[&0].total, 500);
    assert_eq!(
        old.baseline.counters.disks.entries["nvme0n1"],
        (51200, 102400)
    );
    assert_eq!(old.storage.as_ref().unwrap().disks.len(), 1);
    let text = LINUX
        .replace("\n100\n", "\n102\n")
        .replace("cpu 100 20 30 800", "cpu 250 20 30 850")
        .replace("cpu0 50 10 15 400", "cpu0 100 10 15 450")
        .replace("eth0: 100 ", "eth0: 200 ")
        .replace("10 0 100 5", "10 0 102 5");
    let next = parse_status(&text, Some(3), Some(&old.baseline)).unwrap();
    assert_eq!(next.cpu_fraction, Some(0.75));
    assert_eq!(next.cores[0].fraction, Some(0.5));
    assert_eq!(next.network[0].read_per_second, Some(50.0));
    assert_eq!(next.disks[0].read_per_second, Some(512.0));
    assert!(next.storage.is_none());
    let switched = parse_status(&text, Some(4), Some(&old.baseline)).unwrap();
    assert!(switched.cpu_fraction.is_none());
    assert!(switched.network[0].read_per_second.is_none());
    assert!(switched.storage.is_some());
    let updated = parse_status(
        &text.replace("400 500", "405 495"),
        Some(3),
        Some(&old.baseline),
    )
    .unwrap();
    assert_eq!(
        updated.storage.unwrap().disks[0].available,
        Some(495 * 1024)
    );
}

#[test]
fn same_uptime_reboots_and_partial_reset_never_produce_negative_rates() {
    let previous = parse_status(LINUX, None, None).unwrap();
    for time in ["100", "1"] {
        let sample = LINUX.replace("\n100\n", &format!("\n{time}\n"));
        let next = parse_status(&sample, None, Some(&previous.baseline)).unwrap();
        assert!(next.cpu_fraction.is_none());
        assert!(next.cores[0].fraction.is_none());
        assert!(next.network[0].write_per_second.is_none());
    }
    let text = LINUX
        .replace("\n100\n", "\n101\n")
        .replace("eth0: 100", "eth0: 1")
        .replace("nvme0n1", "nvme1n1");
    let next = parse_status(&text, None, Some(&previous.baseline)).unwrap();
    assert_eq!(next.network[0].write_per_second, Some(0.0));
    assert!(next.network[0].read_per_second.is_none());
    assert!(next.disks[0].write_per_second.is_none());
}

#[test]
fn linux_topology_groups_multipath_volumes_and_handles_alias_cycles() {
    let sample = LINUX.replace(
        "PAGASHELL_STATUS_FILESYSTEMS\n/dev/sda1 1000 400 500 44% /",
        r#"PAGASHELL_STATUS_LINUX_STORAGE
{"blockdevices":[
  {"name":"sdb","type":"disk","children":[{"kname":"dm-0","name":"mapper/data","uuid":"data"}]},
  {"name":"sda","type":"disk","children":[{"kname":"dm-0","name":"mapper/data","uuid":"data"}]},
  {"name":"other","type":"disk","size":"1024"},
  {"name":"a","pkname":"b"},{"name":"b","pkname":"a"}]}
PAGASHELL_STATUS_FILESYSTEMS
/dev/mapper/data 1000 400 500 44% /
/dev/dm-0 1000 400 500 44% /second mount
/dev/a 500 200 200 50% /local"#,
    );
    let storage = parse_status(&sample, None, None).unwrap().storage.unwrap();
    assert_eq!(storage.filesystems[1].mount, "/second mount");
    assert_eq!(storage.disks.len(), 3);
    let group = &storage.disks[0];
    assert_eq!(group.id, "sda+sdb");
    assert_eq!(group.filesystem_indices, [0, 1]);
    assert_eq!(group.total, 1000 * 1024);
    assert_eq!(storage.disks[1].id, "a");
    assert_eq!(storage.disks[2].total, 1024);
    assert!(storage.disks[2].used.is_none());
}

#[test]
fn mac_mach_ticks_interface_and_disk_counters_exclude_auxiliary_mounts() {
    let text = r#"PAGASHELL_STATUS_OS
Darwin
PAGASHELL_STATUS_MAC_VERSION
15.0
PAGASHELL_STATUS_MAC_CPU_CORES
cpu1 1200 900
cpu0 1000 800
PAGASHELL_STATUS_MAC_MEMORY_TOTAL
1073741824
PAGASHELL_STATUS_MAC_MEMORY
Mach Virtual Memory Statistics: (page size of 16384 bytes)
Pages free: 4096.
Pages inactive: 8192.
Pages speculative: 4096.
PAGASHELL_STATUS_UPTIME
100
PAGASHELL_STATUS_MAC_NETWORK
lo0 16384 <Link#1> 100 0 10000 100 0 10000 0
en0 1500 <Link#2> aa:bb:cc:dd:ee:ff 10 0 4096 20 0 2048 0
utun0 1380 <Link#3> 10 0 1024 20 0 512 0
PAGASHELL_STATUS_MAC_DISKS
"Statistics" = {"Bytes (Read)"=8192,"Bytes (Write)"=4096}
"BSD Name" = "disk0"
PAGASHELL_STATUS_FILESYSTEMS
/dev/disk3s1s1 1000 20 400 5% /
/dev/disk3s2 1000 500 400 56% /System/Volumes/Data
/dev/disk3s3 1000 10 400 3% /System/Volumes/VM
PAGASHELL_STATUS_END"#;
    let result = parse_status(text, None, None).unwrap();
    assert!(result.cpu_fraction.is_none());
    assert_eq!(result.cores[0].id, 0);
    assert_eq!(result.baseline.counters.cpu.total, 2200);
    assert_eq!(result.memory_available, 268435456);
    assert_eq!(result.network.len(), 2);
    assert_eq!(
        result.baseline.counters.network.entries["en0"],
        (4096, 2048)
    );
    assert_eq!(
        result.baseline.counters.network.entries["utun0"],
        (1024, 512)
    );
    assert_eq!(
        result.baseline.counters.disks.entries["disk0"],
        (8192, 4096)
    );
    let storage = result.storage.unwrap();
    assert_eq!(storage.filesystems.len(), 2);
    assert_eq!(storage.disks[0].used, Some(600 * 1024));
    let next = text
        .replace("\n100\n", "\n103\n")
        .replace("1000 800", "1100 820")
        .replace("1200 900", "1300 970");
    let parsed = parse_status(&next, None, Some(&result.baseline)).unwrap();
    assert_eq!(parsed.cpu_fraction, Some(0.55));
    assert!(parsed.storage.is_none());
}

#[test]
fn malformed_or_truncated_samples_do_not_echo_collector_output() {
    for bad in [
        LINUX.replace("PAGASHELL_STATUS_END", "private-remote-message"),
        LINUX.replace("\n100\n", "\nNaN\n"),
        LINUX.replace("cpu 100", "cpu 9223372036854775807"),
        LINUX.replace("MemTotal: 1000", "MemTotal: 9223372036854775807"),
    ] {
        assert_eq!(
            parse_status(&bad, None, None).err().unwrap().to_string(),
            INVALID
        );
    }
    assert!(decode_server_status(vec![0; 512 * 1024 + 1], None).is_err());
}
