use super::*;
use crate::daemon::{ssh_connect::HostKeyReviewPrompt, state::SyncedHost};

async fn attached() -> (Arc<LocalUiSession>, mpsc::Receiver<IpcMessage>) {
    let (shutdown, _) = oneshot::channel();
    let hub = DaemonHub::new(shutdown);
    let (ui, rx, _) = hub.open_local_ui_session().await;
    ui.request("ui.attach", json!({})).await.unwrap();
    (ui, rx)
}

#[tokio::test(start_paused = true)]
async fn host_key_review_preserves_hop_ids_command_presence_and_strict_approval() {
    let (ui, mut rx) = attached().await;
    let hub = &ui.hub;
    let project = SyncedCodeProject {
        id: "p".into(),
        host_id: "target".into(),
        ..Default::default()
    };
    let prompt = HostKeyReviewPrompt {
        host_id: "hop".into(),
        hostname: "host".into(),
        port: 2222,
        key_type: "ssh-ed25519".into(),
        fingerprint: "SHA256:example".into(),
    };
    for (target, method, mut params, approval) in [
        (
            SshTarget::Ports("target", Some(9)),
            "ui.forward_host_key_review",
            json!({"hostId":"target","commandId":9,"endpointHostId":"hop"}),
            json!(true),
        ),
        (
            SshTarget::Ports("target", None),
            "ui.forward_host_key_review",
            json!({"hostId":"target","commandId":null,"endpointHostId":"hop"}),
            json!("true"),
        ),
        (
            SshTarget::X11("target"),
            "ui.x11_host_key_review",
            json!({"hostId":"target","endpointHostId":"hop"}),
            json!(false),
        ),
        (
            SshTarget::Project(&project),
            "ssh.host_key_review",
            json!({"projectId":"p","hostId":"hop"}),
            json!(true),
        ),
    ] {
        let (strict, timeout) = hub.ssh_policy(false, target);
        assert!(matches!(strict, HostKeyPolicy::StrictTrustedOnly));
        assert_eq!(timeout, Duration::from_secs(35));
        let (HostKeyPolicy::Interactive(confirm), timeout) = hub.ssh_policy(true, target) else {
            panic!("missing prompt")
        };
        assert_eq!(timeout, Duration::from_secs(120));
        let mut pending = confirm(prompt.clone());
        assert!(futures_util::poll!(&mut pending).is_pending());
        let IpcMessage::Callback {
            id,
            method: actual,
            params: payload,
        } = rx.try_recv().unwrap()
        else {
            panic!("missing callback")
        };
        assert_eq!(actual, method);
        params["hostname"] = json!("host");
        params["port"] = json!(2222);
        params["keyType"] = json!("ssh-ed25519");
        params["fingerprint"] = json!("SHA256:example");
        assert_eq!(payload, params);
        ui.reply_callback(id, Some(json!({"approved":approval})), None)
            .await
            .unwrap();
        assert_eq!(pending.await.unwrap(), approval == json!(true));
    }
    let (HostKeyPolicy::Interactive(confirm), _) = hub.ssh_policy(true, SshTarget::X11("target"))
    else {
        unreachable!()
    };
    assert!(!confirm(prompt).await.unwrap());
}

#[tokio::test(start_paused = true)]
async fn secret_retry_respects_cancellation_and_reloads_state_after_callback() {
    let (ui, mut rx) = attached().await;
    let hub = &ui.hub;
    hub.state.write().await.hosts.insert(
        "h".into(),
        SyncedHost {
            id: "h".into(),
            hostname: "example".into(),
            username: "ops".into(),
            port: 22,
            service_type: "ssh".into(),
            gateway_type: "ssh".into(),
            ..Default::default()
        },
    );

    let cancel = CancellationToken::new();
    let mut ports = Box::pin(hub.synced_ssh_chain(SshTarget::Ports("h", None), &cancel));
    assert!(futures_util::poll!(&mut ports).is_pending());
    assert!(matches!(rx.try_recv(), Ok(IpcMessage::Callback { .. })));
    cancel.cancel();
    assert_eq!(ports.await.err().unwrap().code(), "cancelled");
    assert_eq!(
        hub.synced_ssh_chain(SshTarget::X11("h"), &cancel)
            .await
            .err()
            .unwrap()
            .code(),
        "ssh_credentials_unavailable"
    );
    assert!(rx.try_recv().is_err());

    let cancel = CancellationToken::new();
    let mut x11 = Box::pin(hub.synced_ssh_chain(SshTarget::X11("h"), &cancel));
    assert!(futures_util::poll!(&mut x11).is_pending());
    let IpcMessage::Callback { id, method, params } = rx.try_recv().unwrap() else {
        panic!("missing callback")
    };
    assert_eq!(method, "ui.resolve_host_secrets");
    assert_eq!(params, json!({"hostId":"h"}));
    cancel.cancel();
    assert!(futures_util::poll!(&mut x11).is_pending());
    hub.state
        .try_write()
        .unwrap()
        .secrets
        .apply_updates(HashMap::from([(
            "sec-host-h".into(),
            Some("fixture".into()),
        )]));
    ui.reply_callback(id, None, None).await.unwrap();
    assert!(x11.await.is_ok());
    assert!(rx.try_recv().is_err());
}

#[test]
fn optional_fields_only_ignore_missing_and_null_values() {
    for params in [json!({}), json!({"commandId": null})] {
        assert_eq!(
            optional_param::<u64>(&params, "commandId", "编号").unwrap(),
            None
        );
    }
    assert_eq!(
        optional_param::<u64>(&json!({"commandId": 0}), "commandId", "编号").unwrap(),
        Some(0)
    );
    let err = optional_param::<u64>(&json!({"commandId": "1"}), "commandId", "编号").unwrap_err();
    assert_eq!(err.code, "invalid_params");
    assert!(err.message.starts_with("无效编号: "));
    for code in ["ssh_host_key_changed", "ssh_host_key_untrusted"] {
        assert_eq!(forwarding_error(code.into(), "failure").code, code);
    }
    let err = forwarding_error("disconnected".into(), "failure");
    assert_eq!(
        (err.code.as_str(), err.message.as_str()),
        ("failure", "disconnected")
    );
}
