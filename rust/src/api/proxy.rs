//! Local explicit proxies, with a lifecycle independent of terminal/forward sessions.
use std::collections::HashMap;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, LazyLock};

use anyhow::{Context, Result};
use tokio::sync::Mutex;

use crate::api::page::PageGateway;
use crate::proxy::{self, RunningProxy};

static NEXT_ID: AtomicU32 = AtomicU32::new(1);
static PROXIES: LazyLock<Mutex<HashMap<u32, RunningProxy>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// Connects a logical gateway ID in multi-gateway routing config to its live tunnel handle.
/// Kept as a typed FFI struct so Page tokens never cross JSON config or logs.
#[derive(Clone)]
pub struct ProxyGatewayBinding {
    pub gateway_id: String,
    pub ssh_gateway_id: Option<u32>,
    pub page_gateway: Option<PageGateway>,
}

/// Cumulative bytes carried through a single logical gateway.
pub struct ProxyGatewayTraffic {
    pub gateway_id: String,
    pub sent: u64,
    pub received: u64,
}

/// Cumulative bytes carried by this listener instance, plus per-gateway breakdown.
pub struct ProxyTraffic {
    pub sent: u64,
    pub received: u64,
    pub gateways: Vec<ProxyGatewayTraffic>,
}

/// All enabled ports are bound before returning. Settings contain no credentials.
pub async fn proxy_start(
    config_json: String,
    ssh_gateway_id: Option<u32>,
    page_gateway: Option<PageGateway>,
) -> Result<u32> {
    let running = proxy::start(&config_json, ssh_gateway_id, page_gateway).await?;
    insert_proxy(running).await
}

/// Starts a global proxy listener routing across zero or more ordered gateways.
pub async fn proxy_start_multi(
    config_json: String,
    gateways: Vec<ProxyGatewayBinding>,
) -> Result<u32> {
    let running = proxy::start_multi(&config_json, gateways).await?;
    insert_proxy(running).await
}

async fn insert_proxy(running: RunningProxy) -> Result<u32> {
    let mut proxies = PROXIES.lock().await;
    let mut id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
    while proxies.contains_key(&id) {
        id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
    }
    proxies.insert(id, running);
    Ok(id)
}

/// None means an explicit stop; a message means the listener unexpectedly ended.
pub async fn proxy_wait(proxy_id: u32) -> Result<Option<String>> {
    let Some(mut status) = PROXIES
        .lock()
        .await
        .get(&proxy_id)
        .map(|p| p.status.clone())
    else {
        return Ok(None);
    };
    loop {
        if let Some(message) = status.borrow_and_update().clone() {
            return Ok((!message.is_empty()).then_some(message));
        }
        if status.changed().await.is_err() {
            return Ok(None);
        }
    }
}

/// Cumulative bytes carried by this listener instance.
pub async fn proxy_traffic(proxy_id: u32) -> Option<ProxyTraffic> {
    traffic_detail(proxy_id)
        .await
        .map(|(sent, received, gateways)| ProxyTraffic {
            sent,
            received,
            gateways: gateways
                .into_iter()
                .map(|(gateway_id, sent, received)| ProxyGatewayTraffic {
                    gateway_id,
                    sent,
                    received,
                })
                .collect(),
        })
}

pub(crate) async fn traffic_detail(proxy_id: u32) -> Option<proxy::TrafficDetail> {
    PROXIES
        .lock()
        .await
        .get(&proxy_id)
        .map(RunningProxy::traffic_detail)
}

async fn proxy_router(proxy_id: u32) -> Result<Arc<proxy::Router>> {
    PROXIES
        .lock()
        .await
        .get(&proxy_id)
        .map(|running| running.router.clone())
        .context("动态代理未运行")
}

/// Hot-reloads routing mode and rules for a running single-gateway proxy without touching listeners.
pub async fn proxy_update_rules(proxy_id: u32, config_json: String) -> Result<()> {
    let router = proxy_router(proxy_id).await?;
    proxy::update_routing(&router, &config_json)
}

/// Hot-reloads multi-gateway routing, upstream chaining, TUN metadata and live gateway bindings.
pub async fn proxy_update_routes(
    proxy_id: u32,
    config_json: String,
    gateways: Vec<ProxyGatewayBinding>,
) -> Result<()> {
    let router = proxy_router(proxy_id).await?;
    proxy::update_routes(&router, &config_json, gateways).await
}

/// Cancels negotiations, tunnels and HTTP drivers, then releases every listener.
pub async fn proxy_stop(proxy_id: u32) -> Result<()> {
    let running = PROXIES.lock().await.remove(&proxy_id);
    if let Some(running) = running {
        running.stop().await;
    }
    Ok(())
}

/// Resolves once the given SSH gateway session closes (remotely or locally).
pub async fn proxy_wait_ssh_gateway(ssh_gateway_id: u32) -> Result<()> {
    let handle = crate::api::ssh::ssh_gateway_handle(ssh_gateway_id).await?;
    let mut tick = tokio::time::interval(std::time::Duration::from_millis(250));
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    loop {
        tick.tick().await;
        if handle.is_closed() {
            return Ok(());
        }
    }
}
