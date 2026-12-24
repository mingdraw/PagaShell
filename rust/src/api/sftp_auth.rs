//! Local signing for an individual OpenSSH SFTP login. No general-purpose
//! agent forwarding: a socket can serve exactly one bound authentication.
use super::*;
use russh::keys::{
    signature::{Signer, Verifier},
    ssh_encoding::{Decode, Decoder, Encode},
    ssh_key::{private::KeypairData, Algorithm, Signature},
};
use tokio::sync::oneshot;

pub(super) enum Identity {
    Private(Arc<PrivateKey>),
    Agent {
        endpoint: Option<String>,
        identity: Box<AgentIdentity>,
    },
}

impl Identity {
    fn public_blob(&self) -> Result<Vec<u8>> {
        Ok(match self {
            Self::Private(key) => key.public_key().to_bytes()?,
            Self::Agent { identity, .. } => match identity.as_ref() {
                AgentIdentity::PublicKey { key, .. } => key.to_bytes()?,
                AgentIdentity::Certificate { certificate, .. } => certificate.to_bytes()?,
            },
        })
    }

    // The flags in SSH_AGENTC_SIGN_REQUEST and the algorithm in USERAUTH
    // must agree. Never authorize ssh-rsa/SHA-1 or unknown agent flags.
    fn algorithm(&self, flags: u32) -> Result<(String, Option<HashAlg>)> {
        let (algorithm, certificate) = match self {
            Self::Private(key) => (key.algorithm(), false),
            Self::Agent { identity, .. } => (
                identity.public_key().algorithm(),
                matches!(identity.as_ref(), AgentIdentity::Certificate { .. }),
            ),
        };
        let hash = match (matches!(algorithm, Algorithm::Rsa { .. }), flags) {
            (true, 2) => Some(HashAlg::Sha256),
            (true, 4) => Some(HashAlg::Sha512),
            (false, 0) => None,
            _ => anyhow::bail!("不支持的签名算法"),
        };
        let algorithm = if hash.is_some() {
            Algorithm::Rsa { hash }
        } else {
            algorithm
        };
        let name = if certificate {
            algorithm.to_certificate_type()
        } else {
            algorithm.to_string()
        };
        Ok((name, hash))
    }

    // Return an SSH string containing the signature, including the algorithm.
    async fn sign(&self, data: Vec<u8>, hash: Option<HashAlg>) -> Result<Vec<u8>> {
        match self {
            Self::Private(key) => {
                let signature: Signature = match key.key_data() {
                    KeypairData::Rsa(pair) => (pair, hash).try_sign(&data)?,
                    pair => pair.try_sign(&data)?,
                };
                let mut signed = Vec::new();
                Vec::<u8>::try_from(signature)?.encode(&mut signed)?;
                Ok(signed)
            }
            Self::Agent { endpoint, identity } => {
                let (mut agent, _) = crate::ssh_agent::load(endpoint.as_deref()).await?;
                // russh appends the SSH signature string to the original data.
                let len = data.len();
                let mut signed = agent.sign_request(identity, hash, data).await?;
                Ok(signed.split_off(len))
            }
        }
    }
}

type Incoming = (russh::Channel<client::Msg>, client::ChannelOpenHandle);

/// One gate per SSH transport. Forwarded stream-local channels carry the socket
/// path, unlike a generic auth-agent channel shared by all concurrent logins.
#[derive(Clone)]
pub(super) struct Gate(Arc<std::sync::Mutex<HashMap<String, oneshot::Sender<Incoming>>>>);

impl Gate {
    pub(super) fn new() -> Self {
        Self(Arc::default())
    }

    pub(super) fn incoming(
        &self,
        path: &str,
        channel: russh::Channel<client::Msg>,
        reply: client::ChannelOpenHandle,
    ) {
        // Dropping an unmatched reply rejects the channel at the SSH layer.
        if let Some(tx) = self.0.lock().unwrap().remove(path) {
            let _ = tx.send((channel, reply));
        }
    }
}

pub(super) struct Socket {
    gate: Gate,
    handle: Arc<RwLock<Handle<PinningHandler>>>,
    path: String,
    incoming: oneshot::Receiver<Incoming>,
    cancel: bool,
}

impl Socket {
    pub(super) async fn open(id: u32, workspace: &str) -> Option<Self> {
        let (handle, gate) = {
            let sessions = SESSIONS.lock().await;
            let session = sessions.get(&id)?;
            (session.handle.clone(), session.copy_sockets.clone())
        };
        let mut nonce = [0; 16];
        getrandom::fill(&mut nonce).ok()?;
        let path = format!("{workspace}/agent-{}", hex::encode(nonce));
        let (tx, incoming) = oneshot::channel();
        gate.0.lock().unwrap().insert(path.clone(), tx);
        // Register before the global request and arrange cleanup even when
        // the task is cancelled while waiting for the server's acknowledgement.
        let mut socket = Self {
            gate,
            handle,
            path,
            incoming,
            cancel: true,
        };
        let result = socket
            .handle
            .read()
            .await
            .streamlocal_forward(&socket.path)
            .await;
        if result.is_err() {
            socket.cancel = false;
            return None;
        }
        Some(socket)
    }

    pub(super) fn path(&self) -> &str {
        &self.path
    }

    pub(super) async fn serve(&mut self, signer: &Identity, host: &PublicKey, username: &str) {
        let Ok((channel, reply)) = (&mut self.incoming).await else {
            return;
        };
        reply.accept().await;
        let mut stream = channel.into_stream();
        // No authentication error or bytes from a remote client cross the FFI.
        if authenticate(&mut stream, signer, host, username)
            .await
            .is_err()
        {
            let _ = stream.write_all(&[0, 0, 0, 1, 5]).await; // SSH_AGENT_FAILURE
        }
        let _ = stream.shutdown().await;
    }
}

impl Drop for Socket {
    fn drop(&mut self) {
        // Local revocation is synchronous. An expired/cancelled task cannot
        // sign while the SSH server is still removing its listener.
        self.gate.0.lock().unwrap().remove(&self.path);
        if self.cancel {
            let path = self.path.clone();
            let handle = self.handle.clone();
            tokio::spawn(async move {
                let _ = tokio::time::timeout(SSH_CLEANUP_TIMEOUT, async {
                    handle.read().await.cancel_streamlocal_forward(path).await
                })
                .await;
            });
        }
    }
}

const EXTENSION: u8 = 27;
const SUCCESS: u8 = 6;
const REQUEST_IDENTITIES: u8 = 11;
const IDENTITIES_ANSWER: u8 = 12;
const SIGN_REQUEST: u8 = 13;
const SIGN_RESPONSE: u8 = 14;
const USERAUTH_REQUEST: u8 = 50;
const HOSTBOUND: &str = "publickey-hostbound-v00@openssh.com";

async fn request(io: &mut (impl tokio::io::AsyncRead + Unpin), kind: u8) -> Result<Vec<u8>> {
    let size = io.read_u32().await? as usize;
    anyhow::ensure!((1..=64 * 1024).contains(&size) && io.read_u8().await? == kind);
    let mut bytes = vec![0; size - 1];
    io.read_exact(&mut bytes).await?;
    Ok(bytes)
}

async fn reply(io: &mut (impl tokio::io::AsyncWrite + Unpin), bytes: &[u8]) -> Result<()> {
    io.write_u32(bytes.len().try_into()?).await?;
    io.write_all(bytes).await?;
    io.flush().await?;
    Ok(())
}

// OpenSSH PROTOCOL.agent: verify the initial key exchange signature with the
// pin from the existing session, before disclosing even the user's public key.
fn session_binding(packet: &[u8], host: &PublicKey) -> Result<Vec<u8>> {
    let mut fields = Decoder::from_bytes(packet)?;
    anyhow::ensure!(String::decode(&mut fields)? == "session-bind@openssh.com");
    anyhow::ensure!(Vec::<u8>::decode(&mut fields)? == host.to_bytes()?);
    let session_id = Vec::<u8>::decode(&mut fields)?;
    anyhow::ensure!(matches!(session_id.len(), 32 | 48 | 64));
    let signature = Signature::try_from(Vec::<u8>::decode(&mut fields)?.as_slice())?;
    anyhow::ensure!(u8::decode(&mut fields)? == 0); // final login, no forwarding chain
    fields.finish(())?;
    Verifier::verify(host, &session_id, &signature)?;
    Ok(session_id)
}

fn validate_login(
    packet: &[u8],
    signer: &Identity,
    public: &[u8],
    host: &PublicKey,
    username: &str,
    session_id: &[u8],
) -> Result<(Vec<u8>, Option<HashAlg>)> {
    let mut sign = Decoder::from_bytes(packet)?;
    anyhow::ensure!(Vec::<u8>::decode(&mut sign)? == public);
    let data = Vec::<u8>::decode(&mut sign)?;
    let (algorithm, hash) = signer.algorithm(u32::decode(&mut sign)?)?;
    sign.finish(())?;

    // OpenSSH PROTOCOL: a forwarded login must also bind the host key
    // inside USERAUTH. A binding alone cannot prevent a malicious host from
    // signing the session ID of a different server with its own host key.
    let mut auth = Decoder::from_bytes(&data)?;
    anyhow::ensure!(Vec::<u8>::decode(&mut auth)? == session_id);
    anyhow::ensure!(u8::decode(&mut auth)? == USERAUTH_REQUEST);
    anyhow::ensure!(String::decode(&mut auth)? == username);
    anyhow::ensure!(String::decode(&mut auth)? == "ssh-connection");
    anyhow::ensure!(String::decode(&mut auth)? == HOSTBOUND);
    anyhow::ensure!(u8::decode(&mut auth)? == 1);
    anyhow::ensure!(String::decode(&mut auth)? == algorithm);
    anyhow::ensure!(Vec::<u8>::decode(&mut auth)? == public);
    anyhow::ensure!(Vec::<u8>::decode(&mut auth)? == host.to_bytes()?);
    auth.finish(())?;
    Ok((data, hash))
}

async fn authenticate(
    io: &mut (impl tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin),
    signer: &Identity,
    host: &PublicKey,
    username: &str,
) -> Result<()> {
    let session_id = session_binding(&request(io, EXTENSION).await?, host)?;
    reply(io, &[SUCCESS]).await?;
    anyhow::ensure!(request(io, REQUEST_IDENTITIES).await?.is_empty());
    let public = signer.public_blob()?;
    let mut identities = vec![IDENTITIES_ANSWER];
    1u32.encode(&mut identities)?;
    public.encode(&mut identities)?;
    "".encode(&mut identities)?;
    reply(io, &identities).await?;

    let (data, hash) = validate_login(
        &request(io, SIGN_REQUEST).await?,
        signer,
        &public,
        host,
        username,
        &session_id,
    )?;
    let mut answer = vec![SIGN_RESPONSE];
    answer.extend(signer.sign(data, hash).await?);
    reply(io, &answer).await
}

#[cfg(test)]
#[path = "sftp_auth_tests.rs"]
mod binding_tests;
