//! Exercise the real reconfiguration loop and Darwin route parser. Only
//! external commands and the SystemConfiguration write are simulated.
use super::*;
use std::cell::RefCell;
use std::collections::BTreeSet;

const IFACE: &str = "utun-test";
const CONTROL: &str = "198.51.100.19";

#[derive(Default)]
struct Network {
    external: Vec<HostRoute>,
    tun: BTreeSet<IpNet>,
    exceptions: Vec<String>,
    fail_delete: Option<IpNet>,
    fail_proxy: bool,
    proxy_host: Option<&'static str>,
    resolvers: Option<tempfile::TempDir>,
    last_dns: String,
}

tokio::task_local! { static NETWORK: RefCell<Network>; }

impl Network {
    fn add(&mut self, prefix: &str, iface: &str) {
        self.external.push(HostRoute {
            block: prefix.parse().unwrap(),
            iface: iface.into(),
        });
    }

    fn selected(&self, address: &str) -> &str {
        let ip = address.parse::<IpAddr>().unwrap();
        self.external
            .iter()
            .map(|r| (r.block, r.iface.as_str()))
            .chain(self.tun.iter().map(|r| (*r, IFACE)))
            .filter(|(r, _)| r.contains(&ip))
            .max_by_key(|(r, _)| r.prefix_len())
            .map_or("", |(_, iface)| iface)
    }

    fn command(&mut self, program: &str, args: &[&str]) -> Result<Vec<u8>> {
        match (program, args) {
            ("/usr/sbin/scutil", ["--dns"]) => {
                let mut text = "resolver #1\n domain : vpn.test\n nameserver[0] : 10.43.0.53\n nameserver[1] : 2001:db8:53::9%vpn\n".to_owned();
                if let Some(dir) = &self.resolvers {
                    for item in dir.path().read_dir()? {
                        let item = item?;
                        let domain = item.file_name();
                        let body = fs::read_to_string(item.path())?;
                        assert!(body.contains("nameserver 198.19.252.2"));
                        text.push_str(&format!(
                            "resolver #2\n domain : {}\n nameserver[0] : 198.19.252.2\n",
                            domain.to_string_lossy()
                        ));
                    }
                }
                // Simulate configd publishing each change one query later.
                let previous = std::mem::replace(&mut self.last_dns, text);
                Ok(if previous.is_empty() {
                    self.last_dns.clone()
                } else {
                    previous
                }
                .into_bytes())
            }
            ("/usr/bin/dscacheutil", ["-q", "host", "-a", "name", _]) => {
                Ok(b"ip_address: 198.19.0.1\n".to_vec())
            }
            ("/usr/sbin/scutil", ["--proxy"]) => {
                let host = self.proxy_host.unwrap_or("10.44.0.81");
                Ok(format!(" HTTPEnable : 1\n HTTPProxy : {host}\n SOCKSEnable : 0\n SOCKSProxy : 10.42.1.9\n").into_bytes())
            }
            ("/usr/sbin/netstat", ["-rn", "-W", "-f", family]) => {
                let mut output = String::new();
                for (net, iface) in self
                    .external
                    .iter()
                    .map(|r| (r.block, r.iface.as_str()))
                    .chain(self.tun.iter().map(|r| (*r, IFACE)))
                {
                    if net.addr().is_ipv6() == (*family == "inet6") {
                        let name = if net.prefix_len() == 0 {
                            "default".into()
                        } else {
                            net.to_string()
                        };
                        output.push_str(&format!("{name} link#1 U {iface}\n"));
                    }
                }
                Ok(output.into_bytes())
            }
            ("/sbin/route", ["-n", "get", _, address]) => {
                Ok(format!("interface: {}\n", self.selected(address)).into_bytes())
            }
            ("/sbin/route", ["-n", action, _, "-net", block, "-interface", iface]) => {
                assert_eq!(*iface, IFACE, "must never modify another interface");
                let block = block.parse::<IpNet>().unwrap();
                match *action {
                    "add" => {
                        assert!(!self.external.iter().any(|r| r.block == block));
                        assert!(self.tun.insert(block));
                    }
                    "delete" if self.fail_delete == Some(block) => {
                        self.fail_delete = None;
                        bail!("simulated withdrawal failure");
                    }
                    "delete" => assert!(self.tun.remove(&block)),
                    _ => panic!("unexpected route action"),
                }
                Ok(vec![])
            }
            _ => panic!("unexpected platform call in route test"),
        }
    }
}

#[tokio::test]
#[ignore = "read-only host snapshot, requires the documentation ranges and global scope to be free"]
async fn replay_host_snapshot_after_global_to_rule() {
    let baseline = Network {
        external: platform::read_routes(Duration::from_secs(5)).await.unwrap(),
        ..Default::default()
    };
    let rules = Plan {
        routes: vec!["192.0.2.17/32".into(), "2001:db8:77::/48".into()],
        suffix: vec!["office.test".into()],
        control_ips: vec![CONTROL.into()],
        ..Default::default()
    };
    let global = Plan {
        global: true,
        routes: vec![],
        ..rules.clone()
    };
    let services = platform::check_rule_services(&rules, Duration::from_secs(5))
        .await
        .expect("system service conflict");
    let addresses =
        choose_addresses(&global, &baseline.external, &services).expect("global route conflict");
    let start = capture_routes(&global, addresses, &baseline.external).unwrap();
    let mut replay = Network {
        external: baseline.external.clone(),
        tun: prefixes(&start).into_iter().collect(),
        ..Default::default()
    };
    let snapshot = RouteSnapshot {
        external: replay.external.clone(),
        installed: replay.tun.iter().copied().collect(),
    };
    let next = snapshot.capture(&rules, addresses).unwrap();
    let (add, remove) = route_delta(&snapshot.present(&start), &next);
    replay.tun.extend(prefixes(&add));
    for net in prefixes(&remove) {
        assert!(replay.tun.remove(&net));
    }
    assert_eq!(
        replay.tun,
        prefixes(&rules.explicit_routes(addresses))
            .into_iter()
            .collect()
    );
    for target in ["192.0.2.17", "2001:db8:77::99"] {
        assert_eq!(replay.selected(target), IFACE);
    }
    for service in &services {
        let ip = service.to_string();
        assert_eq!(replay.selected(&ip), baseline.selected(&ip));
    }
    // Sample every high 16-bit value in each family. None of the suffixes
    // below falls within our rules or the private adapter address pools.
    for n in 0..=u16::MAX {
        for ip in [
            format!("{}.{}.253.17", n >> 8, n & 255),
            format!("{n:x}:dead:beef::9"),
        ] {
            assert_eq!(
                replay.selected(&ip),
                baseline.selected(&ip),
                "changed path for {ip}"
            );
        }
    }
    println!(
        "{} host routes, {} global prefixes -> {} rule prefixes, {} unchanged service endpoints, 131072 unchanged samples",
        baseline.external.len(),
        start.len(),
        next.len(),
        services.len()
    );
}

pub(super) fn command(program: &str, args: &[&str]) -> Option<Result<Vec<u8>>> {
    NETWORK
        .try_with(|n| n.borrow_mut().command(program, args))
        .ok()
}

pub(super) fn resolver_dir() -> Result<std::path::PathBuf> {
    NETWORK.with(|n| {
        let mut n = n.borrow_mut();
        if n.resolvers.is_none() {
            n.resolvers = Some(tempfile::tempdir()?);
        }
        Ok(n.resolvers.as_ref().unwrap().path().to_owned())
    })
}

pub(super) fn set_exceptions(entries: &[String]) -> Option<Result<()>> {
    NETWORK
        .try_with(|n| {
            let mut n = n.borrow_mut();
            n.exceptions = entries.to_vec();
            if std::mem::take(&mut n.fail_proxy) {
                bail!("simulated proxy publication failure");
            }
            Ok(())
        })
        .ok()
}

async fn update(
    state: &mut ActiveState,
    resources: &mut ActiveResources,
    global: bool,
    routes: &[&str],
) -> Option<&'static str> {
    update_with_dns(state, resources, global, routes, &[]).await
}

async fn update_with_dns(
    state: &mut ActiveState,
    resources: &mut ActiveResources,
    global: bool,
    routes: &[&str],
    suffix: &[&str],
) -> Option<&'static str> {
    let request = serde_json::json!({
        "id": state.plan.id, "port": state.plan.port, "token": "test", "controlIps": [CONTROL],
        "global": global, "standaloneRules": !global, "routes": routes, "suffix": suffix,
    });
    reconfigure_adapter(
        &request.to_string(),
        "test",
        state,
        resources,
        &CancellationToken::new(),
    )
    .await
}

#[tokio::test(start_paused = true)]
async fn hot_edits_and_global_round_trips_preserve_live_vpn_and_proxy_scope() {
    let mut network = Network::default();
    network.add("0.0.0.0/0", "en0");
    network.add("::/0", "en0");
    network.add("10.0.0.0/8", "vpn");
    network.add("2001:db8:88::/48", "vpn");
    let addresses = config::ADDRESS_SETS[0];
    network.add("198.19.252.1/32", "lo0");
    network.add("fdac:198:19:ffff::1/128", "lo0");
    network
        .tun
        .extend(prefixes(&["fe80::/64", "ff00::/8", "198.19.252.2/32"]));
    NETWORK
        .scope(RefCell::new(network), async {
            let plan = Plan {
                id: "ab".repeat(24),
                port: 18080,
                ..Default::default()
            };
            let direct = OriginalDirectDialer::discover(&[], Duration::ZERO, false)
                .await
                .unwrap();
            let mut state = ActiveState {
                plane: PacketPlane::new(plan.clone(), addresses, direct),
                plan,
                addresses,
                applied_routes: vec![],
                iface: IFACE.into(),
            };
            let mut resources = ActiveResources::new();
            let rules = ["10.42.0.0/16", "2001:db8:77::/48"];
            let success = Some("reconfigured");
            assert_eq!(
                update(&mut state, &mut resources, false, &rules).await,
                success
            );
            NETWORK.with(|n| {
                let mut n = n.borrow_mut();
                assert_eq!(n.selected(CONTROL), "en0");
                // A VPN takes over the control path and adds a more specific
                // network away from the first sample address of a proposed rule.
                n.add("198.51.100.0/24", "vpn");
                n.add("10.50.70.0/24", "vpn");
            });
            assert_eq!(
                update(&mut state, &mut resources, false, &["10.50.0.0/16"]).await,
                Some("reconfigure-failed:conflict")
            );
            for overlap in ["10.43.0.0/16", "2001:db8:53::/48", "10.44.0.0/16"] {
                assert_eq!(
                    update(&mut state, &mut resources, false, &[overlap]).await,
                    Some("reconfigure-failed:conflict"),
                    "must not capture an existing resolver or proxy"
                );
            }
            let verify_rules = || {
                NETWORK.with(|n| {
                    let n = n.borrow();
                    assert_eq!(n.exceptions, rules);
                    for ip in ["10.42.1.9", "2001:db8:77::9"] {
                        assert_eq!(n.selected(ip), IFACE);
                    }
                    for ip in [
                        CONTROL,
                        "10.50.70.9",
                        "10.43.0.53",
                        "10.44.0.81",
                        "2001:db8:88::9",
                    ] {
                        assert_eq!(n.selected(ip), "vpn");
                    }
                    for ip in [SAMPLE4, SAMPLE6, "203.0.113.19", "2001:db8:76::1"] {
                        assert_eq!(n.selected(ip), "en0");
                    }
                })
            };
            verify_rules();
            // A proxy reachable through the default route can collide with a
            // new fake address pool even when no route table entry mentions it.
            NETWORK.with(|n| n.borrow_mut().proxy_host = Some("198.19.0.81"));
            assert_eq!(
                update_with_dns(&mut state, &mut resources, false, &rules, &["alpha.test"]).await,
                Some("reconfigure-failed:conflict")
            );
            NETWORK.with(|n| {
                let mut n = n.borrow_mut();
                assert_eq!(n.selected("198.19.0.81"), "en0");
                n.proxy_host = None;
            });
            verify_rules();
            assert_eq!(
                update_with_dns(&mut state, &mut resources, false, &rules, &["alpha.test"]).await,
                success
            );
            let dir = resolver_dir().unwrap();
            assert!(dir.join("alpha.test").exists());
            assert_eq!(
                update_with_dns(&mut state, &mut resources, false, &rules, &["vpn.test"]).await,
                Some("reconfigure-failed:conflict")
            );
            assert!(dir.join("alpha.test").exists());
            assert!(!dir.join("vpn.test").exists());
            assert_eq!(
                update_with_dns(&mut state, &mut resources, false, &rules, &["beta.test"]).await,
                success
            );
            assert!(dir.join("beta.test").exists() && !dir.join("alpha.test").exists());
            assert_eq!(
                update(&mut state, &mut resources, false, &rules).await,
                success
            );
            assert!(dir.read_dir().unwrap().next().is_none());
            NETWORK.with(|n| assert!(!n.borrow().last_dns.contains("198.19.252.2")));
            verify_rules();
            NETWORK.with(|n| n.borrow_mut().fail_delete = Some(rules[0].parse().unwrap()));
            assert_eq!(
                update(&mut state, &mut resources, false, &["203.0.113.19/32"]).await,
                Some("reconfigure-failed:failed")
            );
            verify_rules();
            NETWORK.with(|n| n.borrow_mut().fail_proxy = true);
            assert_eq!(
                update(&mut state, &mut resources, true, &[]).await,
                Some("reconfigure-failed:proxy-bypass")
            );
            verify_rules();
            for _ in 0..8 {
                assert_eq!(
                    update(&mut state, &mut resources, false, &["203.0.113.19/32"]).await,
                    success
                );
                NETWORK.with(|n| {
                    let n = n.borrow();
                    assert_eq!(n.selected("10.42.1.9"), "vpn");
                    assert_eq!(n.selected("2001:db8:77::9"), "en0");
                    assert_eq!(n.selected("203.0.113.19"), IFACE);
                    assert_eq!(n.exceptions, ["203.0.113.19"]);
                });
                assert_eq!(update(&mut state, &mut resources, true, &[]).await, success);
                NETWORK.with(|n| {
                    let n = n.borrow();
                    assert!(n.exceptions.is_empty());
                    assert_eq!(n.selected(SAMPLE4), IFACE);
                    assert_eq!(n.selected(SAMPLE6), IFACE);
                    assert_eq!(n.selected(CONTROL), "vpn");
                });
                assert_eq!(
                    update(&mut state, &mut resources, false, &rules).await,
                    success
                );
                verify_rules();
            }
            NETWORK.with(|n| {
                let mut n = n.borrow_mut();
                n.tun.remove(&rules[0].parse().unwrap());
            });
            // Re-applying an identical plan repairs a dropped route.
            assert_eq!(
                update(&mut state, &mut resources, false, &rules).await,
                success
            );
            verify_rules();
            assert_eq!(update(&mut state, &mut resources, true, &[]).await, success);
            NETWORK.with(|n| {
                let mut n = n.borrow_mut();
                n.add("0.0.0.0/1", "vpn");
                n.add("128.0.0.0/1", "vpn");
            });
            // A split-default VPN connected during global mode must not
            // prevent us withdrawing default coverage and returning to rules.
            assert_eq!(
                update(&mut state, &mut resources, false, &rules).await,
                success
            );
            assert_eq!(
                update(&mut state, &mut resources, true, &[]).await,
                Some("reconfigure-failed:conflict")
            );
            NETWORK.with(|n| assert_eq!(n.borrow().selected("10.42.1.9"), IFACE));
            assert_eq!(
                update(&mut state, &mut resources, false, &[]).await,
                success
            );
            NETWORK.with(|n| {
                let n = n.borrow();
                assert!(n.exceptions.is_empty());
                assert_eq!(n.selected("10.42.1.9"), "vpn");
                assert_eq!(n.selected(SAMPLE4), "vpn");
                assert_eq!(n.selected(SAMPLE6), "en0");
            });
        })
        .await;
}
