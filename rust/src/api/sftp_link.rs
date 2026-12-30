//! One authenticated OpenSSH batch client per unordered SSH session pair.
//! The monitor and file jobs share the same lane. A job may only send its
//! command after the previous command has completed, including on cancellation.
use super::*;
use SftpCopyRoute::*;

const IDLE_CHECK: Duration = Duration::from_secs(20);
const UNUSED_TIMEOUT: Duration = Duration::from_secs(60);
// Give the preferred direction a head start. A blocked VPN endpoint must not
// consume a separate full timeout for each direction and authentication mode.
const REVERSE_DELAY: Duration = Duration::from_millis(450);
const AUTO_PROBE: Duration = Duration::from_secs(3);

pub(crate) struct Link {
    first: u32,
    route: watch::Sender<Option<SftpCopyRoute>>,
    client: Mutex<Option<Client>>,
    retired: CancellationToken,
    closed: CancellationToken,
    used: AtomicBool,
}

struct Lease {
    link: Arc<Link>,
    updates: watch::Receiver<Option<SftpCopyRoute>>,
}

impl Link {
    fn lease(self: &Arc<Self>) -> Lease {
        Lease {
            link: self.clone(),
            updates: self.route.subscribe(),
        }
    }

    async fn acquire(first: u32, second: u32, refresh: bool) -> Result<Lease> {
        anyhow::ensure!(first != second, "请选择另一台 SSH 服务");
        let mut sessions = SESSIONS.lock().await;
        let [Some(Connection::Ready(a)), Some(Connection::Ready(b))] =
            sessions.get_disjoint_mut([&first, &second])
        else {
            anyhow::bail!(SSH_CONNECTION_CLOSED);
        };
        anyhow::ensure!(
            a.peer.paga_link_profile.is_none() && b.peer.paga_link_profile.is_none(),
            "PagaLink 文件会话不支持服务器间直连"
        );
        if let Some(current) = a.copy_links.get(&second) {
            let failed = matches!(
                *current.route.borrow(),
                Some(RelayUnsupported | RelayInterrupted | RelayUnreachable)
            );
            if !current.retired.is_cancelled() && !(refresh && failed) {
                current.used.store(true, Ordering::Release);
                return Ok(current.lease());
            }
            current.retire();
        }
        let peers = (a.peer.clone(), b.peer.clone());
        let link = Arc::new(Self {
            first,
            route: watch::channel(None).0,
            client: Mutex::new(None),
            retired: CancellationToken::new(),
            closed: CancellationToken::new(),
            used: AtomicBool::new(false),
        });
        // Publish first, before scheduling any I/O. Selection, reverse drag and
        // concurrent directory tasks all join this exact same handshake.
        a.copy_links.insert(second, link.clone());
        b.copy_links.insert(first, link.clone());
        tokio::spawn(link.clone().run(second, peers, refresh));
        Ok(link.lease())
    }

    pub(crate) fn retire(&self) {
        self.retired.cancel();
    }

    async fn cancel_unobserved_login(&self) -> bool {
        let _sessions = SESSIONS.lock().await;
        if self.route.receiver_count() == 1 && self.route.borrow().is_none() {
            self.retire();
            return true;
        }
        false
    }

    // Called only while holding the idle client. Recheck use under the same
    // registry lock as acquire so a concurrent drag can't lose its new lease.
    async fn release_idle(self: &Arc<Self>, second: u32) -> bool {
        let mut sessions = SESSIONS.lock().await;
        if self.used.load(Ordering::Acquire) || self.route.receiver_count() > 1 {
            return false;
        }
        for (a, b) in [(self.first, second), (second, self.first)] {
            if let Some(Connection::Ready(entry)) = sessions.get_mut(&a) {
                if entry
                    .copy_links
                    .get(&b)
                    .is_some_and(|link| Arc::ptr_eq(link, self))
                {
                    entry.copy_links.remove(&b);
                }
            }
        }
        self.retire();
        true
    }

    pub(crate) async fn wait_closed(&self) {
        let _ = timeout(
            TRANSFER_CLEANUP_TIMEOUT + SSH_CLEANUP_TIMEOUT,
            self.closed.cancelled(),
        )
        .await;
    }

    fn oriented(&self, source: u32, route: SftpCopyRoute) -> SftpCopyRoute {
        match route {
            DirectPush if source != self.first => DirectPull,
            DirectPull if source != self.first => DirectPush,
            _ => route,
        }
    }

    pub(crate) async fn watch(
        source: u32,
        destination: u32,
        refresh: bool,
        cancel: CancellationToken,
        mut send: impl FnMut(SftpCopyRoute) -> bool,
    ) -> Result<()> {
        let Lease {
            link,
            updates: mut rx,
        } = Self::acquire(source, destination, refresh).await?;
        loop {
            let current = *rx.borrow_and_update();
            if let Some(route) = current {
                if !send(link.oriented(source, route)) || !matches!(route, DirectPush | DirectPull)
                {
                    return Ok(());
                }
            }
            tokio::select! {
                _ = cancel.cancelled() => {
                    // A sole observer may have switched away before a slow
                    // authentication finished. There is no client to cache yet.
                    link.cancel_unobserved_login().await;
                    return Ok(());
                }
                _ = link.retired.cancelled() => return Ok(()),
                _ = rx.changed() => {}
            }
        }
    }

    pub(super) async fn ready(
        source: u32,
        destination: u32,
        cancel: &CancellationToken,
    ) -> Result<(Arc<Self>, SftpCopyRoute)> {
        let Lease {
            link,
            updates: mut rx,
        } = Self::acquire(source, destination, false).await?;
        let ready = async {
            let state = rx
                .wait_for(Option::is_some)
                .await
                .context(SSH_CONNECTION_CLOSED)?;
            Ok(link.oriented(source, state.unwrap()))
        };
        let route: Result<_> = tokio::select! {
            biased;
            _ = cancel.cancelled() => {
                // A caller joining an already running preconnection must not
                // terminate somebody else's login.
                if link.cancel_unobserved_login().await {
                    link.wait_closed().await;
                }
                anyhow::bail!("传输已取消");
            }
            _ = link.retired.cancelled() => anyhow::bail!(SSH_CONNECTION_CLOSED),
            route = ready => route,
        };
        Ok((link, route?))
    }

    async fn run(self: Arc<Self>, second: u32, peers: (Peer, Peer), refresh: bool) {
        let _closed = self.closed.clone().drop_guard();
        let budget = if refresh { PROBE } else { AUTO_PROBE };
        let result = self.dial(second, &peers, Instant::now() + budget).await;
        drop(peers);
        let (client, route) = match result {
            Ok(opened) => opened,
            Err(route) => {
                self.route.send_replace(Some(route));
                return;
            }
        };
        *self.client.lock().await = Some(client);
        self.route.send_replace(Some(route));
        let mut updates = self.route.subscribe();
        let mut last_used = Instant::now();
        loop {
            if *updates.borrow_and_update() != Some(route) {
                break;
            }
            tokio::select! {
                _ = self.retired.cancelled() => break,
                _ = updates.changed() => break,
                _ = tokio::time::sleep(IDLE_CHECK) => {}
            }
            // Never enqueue keepalives behind large files or mix the reply of
            // an idle probe into a put/get. The native SSH transport also has
            // ServerAliveInterval enabled while data is flowing.
            let Ok(mut slot) = self.client.try_lock() else {
                last_used = Instant::now();
                continue;
            };
            let Some(client) = slot.as_mut() else { break };
            // The monitor itself owns one receiver. A visible pair keeps its
            // connection alive indefinitely. Hidden pairs stay warm briefly.
            if self.used.swap(false, Ordering::AcqRel) || self.route.receiver_count() > 1 {
                last_used = Instant::now();
            } else if last_used.elapsed() >= UNUSED_TIMEOUT && self.release_idle(second).await {
                break;
            }
            let alive = self
                .retired
                .run_until_cancelled(timeout(PROBE, client.ping()))
                .await;
            if !matches!(alive, Some(Ok(true))) {
                self.lost();
                if let Some(mut client) = slot.take() {
                    client.stop().await;
                }
                break;
            }
        }
        if let Some(mut client) = self.client.lock().await.take() {
            client.stop().await;
        }
    }

    async fn dial(
        &self,
        second: u32,
        peers: &(Peer, Peer),
        deadline: Instant,
    ) -> std::result::Result<(Client, SftpCopyRoute), SftpCopyRoute> {
        let stop = self.retired.child_token();
        let mut directions = [
            (self.first, &peers.1, DirectPush),
            (second, &peers.0, DirectPull),
        ];
        if peers.1.signer.is_none() && peers.0.signer.is_some() {
            directions.swap(0, 1);
        }
        let attempt = |(id, peer, route)| dial_direction(id, peer, route, &stop, deadline);
        let mut first = Box::pin(attempt(directions[0]));
        let mut second = Box::pin(attempt(directions[1]));
        let result = tokio::select! {
            biased;
            result = &mut first => result,
            _ = tokio::time::sleep(REVERSE_DELAY) => {
                tokio::select! {
                    biased;
                    result = &mut first => result,
                    result = &mut second => {
                        std::mem::swap(&mut first, &mut second);
                        result
                    }
                }
            }
        };
        match result {
            Ok(winner) => {
                // Do not drop a running login: revoke its one-shot signing
                // socket and let its remote guard reap the unused sftp client.
                stop.cancel();
                if let Ok((mut other, _)) = second.await {
                    other.stop().await;
                }
                Ok(winner)
            }
            Err(reason) => second.await.map_err(|other| {
                if reason == RelayUnreachable {
                    reason
                } else {
                    other
                }
            }),
        }
    }

    fn lost(&self) {
        self.route.send_replace(Some(RelayInterrupted));
    }

    pub(super) async fn execute(
        &self,
        job: &CopyJob<'_>,
        route: SftpCopyRoute,
        offset: u64,
        paths: &str,
    ) -> Result<Outcome> {
        let mut slot = job
            .cancel
            .run_until_cancelled(self.client.lock())
            .await
            .context("传输已取消")?;
        anyhow::ensure!(!self.retired.is_cancelled(), SSH_CONNECTION_CLOSED);
        let Some(client) = slot.as_mut() else {
            // Another file lost the link while this file was waiting.
            return Ok(Outcome::Interrupted);
        };
        let Some(request) = self
            .retired
            .run_until_cancelled(checked_request(job, route, offset, paths))
            .await
            .context(SSH_CONNECTION_CLOSED)??
        else {
            return Ok(Outcome::Skipped);
        };
        let result = self
            .retired
            .run_until_cancelled(
                job.cancel
                    .run_until_cancelled(client.copy(job, route, offset, &request)),
            )
            .await
            .context(SSH_CONNECTION_CLOSED)
            .and_then(|r| r.context("传输已取消"))
            .and_then(|r| r);
        match &result {
            Ok(Outcome::Done | Outcome::Skipped) => return result,
            Ok(Outcome::Interrupted) => {}
            Err(_) => {
                let stopped = client.stop().await;
                if stopped && !job.cancel.is_cancelled() && !self.retired.is_cancelled() {
                    slot.take();
                    self.lost();
                    return Ok(Outcome::Interrupted);
                }
            }
        }
        slot.take();
        self.lost();
        result
    }
}

async fn dial_direction(
    initiator: u32,
    remote: &Peer,
    route: SftpCopyRoute,
    cancel: &CancellationToken,
    deadline: Instant,
) -> std::result::Result<(Client, SftpCopyRoute), SftpCopyRoute> {
    let mut fallback = RelayUnsupported;
    for login in [Login::Sign, Login::Native] {
        if cancel.is_cancelled() {
            break;
        }
        if Instant::now() >= deadline {
            return Err(RelayUnreachable);
        }
        if login == Login::Sign && remote.signer.is_none() {
            continue;
        }
        match connect(initiator, remote, login, cancel, deadline).await {
            Ok(client) => return Ok((client, route)),
            Err(Unavailable::Network) => fallback = RelayUnreachable,
            Err(Unavailable::Signing) => {}
            Err(Unavailable::Unsupported | Unavailable::Namespace) => break,
        }
    }
    Err(fallback)
}
