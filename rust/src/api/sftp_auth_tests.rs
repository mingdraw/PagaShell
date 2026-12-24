use super::super::tests::test_key;
use super::*;

const SESSION: &[u8] = &[7; 32];

fn binding(host: &PrivateKey, session: &[u8]) -> Vec<u8> {
    let signature: Signature = host.try_sign(session).unwrap();
    let mut packet = Vec::new();
    "session-bind@openssh.com".encode(&mut packet).unwrap();
    host.public_key()
        .to_bytes()
        .unwrap()
        .encode(&mut packet)
        .unwrap();
    session.encode(&mut packet).unwrap();
    Vec::<u8>::try_from(signature)
        .unwrap()
        .encode(&mut packet)
        .unwrap();
    packet.push(0);
    packet
}

fn login(username: &str, public: &[u8], hostbound: Option<&PublicKey>) -> Vec<u8> {
    let mut packet = Vec::new();
    SESSION.encode(&mut packet).unwrap();
    packet.push(USERAUTH_REQUEST);
    username.encode(&mut packet).unwrap();
    "ssh-connection".encode(&mut packet).unwrap();
    (if hostbound.is_some() {
        HOSTBOUND
    } else {
        "publickey"
    })
    .encode(&mut packet)
    .unwrap();
    packet.push(1);
    "ssh-ed25519".encode(&mut packet).unwrap();
    public.encode(&mut packet).unwrap();
    if let Some(host) = hostbound {
        host.to_bytes().unwrap().encode(&mut packet).unwrap();
    }
    packet
}

fn sign_request(public: &[u8], data: &[u8], flags: u32) -> Vec<u8> {
    let mut packet = Vec::new();
    public.encode(&mut packet).unwrap();
    data.encode(&mut packet).unwrap();
    flags.encode(&mut packet).unwrap();
    packet
}

#[test]
fn binding_requires_pinned_host_proof_and_disallows_forwarding() {
    let host = test_key(31);
    let pin = host.public_key();
    let original = binding(&host, SESSION);
    assert_eq!(session_binding(&original, pin).unwrap(), SESSION);
    assert!(session_binding(&original, test_key(32).public_key()).is_err());
    assert!(session_binding(&binding(&host, b"invalid"), pin).is_err());
    let mut bad = original.clone();
    let end = bad.len();
    bad[end - 2] ^= 1;
    assert!(session_binding(&bad, pin).is_err());
    let mut forwarded = original.clone();
    forwarded[end - 1] = 1;
    assert!(session_binding(&forwarded, pin).is_err());
    let mut padded = original;
    padded.push(0);
    assert!(session_binding(&padded, pin).is_err());
}

#[test]
fn signing_is_bound_to_a_single_identity_account_host_and_exchange() {
    let host = test_key(32);
    let signer = Identity::Private(Arc::new(test_key(33)));
    let key = signer.public_blob().unwrap();
    let other = test_key(34);
    let alternate = other.public_key().to_bytes().unwrap();
    let valid = login("alice", &key, Some(host.public_key()));
    let validate = |request: &[u8]| {
        validate_login(request, &signer, &key, host.public_key(), "alice", SESSION)
    };
    assert_eq!(validate(&sign_request(&key, &valid, 0)).unwrap().0, valid);
    let mut session = valid.clone();
    session[4] ^= 1;
    let mut trailing = valid.clone();
    trailing.push(0);
    for data in [
        login("alice", &key, None),
        login("root", &key, Some(host.public_key())),
        login("alice", &alternate, Some(host.public_key())),
        login("alice", &key, Some(other.public_key())),
        session,
        trailing,
        b"not a login".to_vec(),
    ] {
        assert!(validate(&sign_request(&key, &data, 0)).is_err());
    }
    assert!(validate(&sign_request(&alternate, &valid, 0)).is_err());
    assert!(validate(&sign_request(&key, &valid, 2)).is_err());
    let mut padded = sign_request(&key, &valid, 0);
    padded.push(1);
    assert!(validate(&padded).is_err());
}

#[tokio::test]
async fn one_bound_socket_exposes_one_public_identity_and_only_one_login_signature() {
    let host = test_key(35);
    let user = Arc::new(test_key(36));
    let signer = Identity::Private(user.clone());
    let public = signer.public_blob().unwrap();
    let data = login("alice", &public, Some(host.public_key()));
    let (mut client, mut server) = tokio::io::duplex(4096);
    for (kind, bytes) in [
        (EXTENSION, binding(&host, SESSION)),
        (REQUEST_IDENTITIES, vec![]),
        (SIGN_REQUEST, sign_request(&public, &data, 0)),
        (SIGN_REQUEST, sign_request(&public, &data, 0)),
    ] {
        let mut packet = vec![kind];
        packet.extend(bytes);
        reply(&mut client, &packet).await.unwrap();
    }
    authenticate(&mut server, &signer, host.public_key(), "alice")
        .await
        .unwrap();
    drop(server);
    assert!(request(&mut client, SUCCESS).await.unwrap().is_empty());
    let identities = request(&mut client, IDENTITIES_ANSWER).await.unwrap();
    let mut reader = Decoder::from_bytes(&identities).unwrap();
    assert_eq!(u32::decode(&mut reader).unwrap(), 1);
    assert_eq!(Vec::<u8>::decode(&mut reader).unwrap(), public);
    assert!(String::decode(&mut reader).unwrap().is_empty());
    reader.finish(()).unwrap();
    let answer = request(&mut client, SIGN_RESPONSE).await.unwrap();
    let mut reader = Decoder::from_bytes(&answer).unwrap();
    let signature =
        Signature::try_from(Vec::<u8>::decode(&mut reader).unwrap().as_slice()).unwrap();
    reader.finish(()).unwrap();
    Verifier::verify(user.public_key(), &data, &signature).unwrap();
    assert!(client.read_u8().await.is_err());
}

#[tokio::test]
async fn rejects_unbound_agent_requests_and_excessive_lengths_without_disclosure() {
    let signer = Identity::Private(Arc::new(test_key(38)));
    for header in [
        [0, 0, 0, 1, REQUEST_IDENTITIES],
        [0, 0, 0, 1, SIGN_REQUEST],
        [0xff; 5],
    ] {
        let (mut client, mut server) = tokio::io::duplex(1024);
        client.write_all(&header).await.unwrap();
        client.shutdown().await.unwrap();
        assert!(
            authenticate(&mut server, &signer, test_key(39).public_key(), "alice")
                .await
                .is_err()
        );
        drop(server);
        assert!(client.read_u8().await.is_err());
    }
}
