//! Run with cargo test --release --locked --lib daemon_catalog_cost -- --ignored --nocapture
//! Measures the real MCP resource serializer (without HTTP) and SSH request
//! preparation (without network). The same file also runs on commit 5601e78.
use super::{DaemonHub, McpDelegate, OpsMcpDelegate};
use crate::daemon::{
    ipc_server::NoopHostCallbacks,
    ssh_connect::build_connect_chain_from_state,
    state::{DaemonSnapshot, SyncedHost, SyncedKnownHost},
};
use std::{hint::black_box, sync::Arc, time::Instant};

fn catalog(count: usize) -> DaemonSnapshot {
    let mut data = DaemonSnapshot::default();
    for index in 0..count {
        let hostname = format!("host-{index:05}.example.test");
        data.hosts.push(SyncedHost {
            id: format!("h{index}"),
            name: format!("Service {index:05}"),
            hostname: hostname.clone(),
            username: "user".into(),
            port: 22,
            tags: vec![format!("group-{}", index % 16)],
            ssh_auth: Some("agent".into()),
            service_type: "ssh".into(),
            gateway_type: "ssh".into(),
            ..Default::default()
        });
        data.known_hosts.push(SyncedKnownHost {
            protocol: "ssh".into(),
            hostname,
            port: 22,
            key_type: "ssh-ed25519".into(),
            fingerprint: format!("test-{index}"),
        });
    }
    data
}

fn report(count: usize, name: &str, samples: &mut [u128]) {
    samples.sort_unstable();
    eprintln!(
        "{name} n={count} p50_ns={} p95_ns={}",
        samples[samples.len() / 2],
        samples[samples.len() * 95 / 100]
    );
}

#[tokio::test]
#[ignore = "manual release performance comparison of the daemon catalog"]
async fn daemon_catalog_cost() {
    for count in [32, 512, 4096] {
        let (tx, _rx) = tokio::sync::oneshot::channel();
        let hub = DaemonHub::new(Arc::new(NoopHostCallbacks), tx);
        let delegate = OpsMcpDelegate {
            manager: hub.ops_mcp.clone(),
        };
        let snapshot = catalog(count);
        let mut rebuild = Vec::new();
        let mut list = Vec::new();
        let mut prepare = Vec::new();
        let targets: Vec<_> = (0..64).map(|i| format!("h{}", i * 397 % count)).collect();
        for round in 0..23 {
            let data = snapshot.clone();
            let mut state = hub.state.write().await;
            let start = Instant::now();
            state.apply_snapshot(data);
            let elapsed = start.elapsed().as_nanos();
            let start = Instant::now();
            for id in &targets {
                black_box(build_connect_chain_from_state(&state, id, true).unwrap());
            }
            let prepared = start.elapsed().as_nanos() / targets.len() as u128;
            drop(state);
            let start = Instant::now();
            let response = delegate
                .read_resource("pagashell://hosts".into())
                .await
                .unwrap();
            let serialized = start.elapsed().as_nanos();
            let value: serde_json::Value = serde_json::from_str(&response.text).unwrap();
            let hosts = value["hosts"].as_array().unwrap();
            assert_eq!(hosts.len(), count);
            assert!(hosts.iter().all(|h| h["hostKeyTrusted"] == true));
            assert_eq!(hosts[0]["host_id"], "h0");
            if round >= 2 {
                rebuild.push(elapsed);
                list.push(serialized);
                prepare.push(prepared);
            }
        }
        report(count, "apply_snapshot", &mut rebuild);
        report(count, "mcp_hosts", &mut list);
        report(count, "ssh_prepare", &mut prepare);
    }
}
