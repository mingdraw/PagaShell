//! Optional, encrypted EGFX bitmap snapshots. The credential store only holds
//! the cache key; raw desktop pixels never go to disk.
use std::collections::{HashMap, HashSet};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use anyhow::{anyhow, ensure, Result};
use ironrdp_egfx::cache::{
    CachedBitmap, PersistentCacheEntry, PersistentCacheError, PersistentCacheStore,
    MAX_CACHE_IMPORT_ENTRIES, MAX_CACHE_IMPORT_ENTRY_BYTES,
};
use ironrdp_egfx::pdu::CacheEntryMetadata;
use ring::aead::{Aad, LessSafeKey, Nonce, UnboundKey, AES_256_GCM, NONCE_LEN};
use ring::rand::{SecureRandom, SystemRandom};
use sha2::{Digest, Sha256};
use tokio::sync::Semaphore;

const HEADER: &[u8] = b"PSRDPBC\x01";
const HOST_BYTES: usize = 32 * 1024 * 1024;
const TOTAL_BYTES: usize = 128 * 1024 * 1024;
const MAX_PLAIN_BYTES: usize = HOST_BYTES - 64;
const IO_SLOTS: usize = 2;
static IO: Semaphore = Semaphore::const_new(IO_SLOTS);

struct Target {
    root: PathBuf,
    file: String,
    key: LessSafeKey,
}

impl Target {
    fn new(
        config: &crate::api::desktop::DesktopBitmapCache,
        host: &str,
        port: u16,
        fingerprint: &str,
        domain: &str,
        user: &str,
    ) -> Option<Self> {
        let root = PathBuf::from(&config.directory);
        if !root.is_absolute() {
            return None;
        }
        let endpoint = digest(&[&host.to_ascii_lowercase(), &port.to_string()]);
        let scope = digest(&[&endpoint, fingerprint, domain, user]);
        let key = UnboundKey::new(&AES_256_GCM, &config.key).ok()?;
        Some(Self {
            root,
            file: format!("{endpoint}-{scope}.bin"),
            key: LessSafeKey::new(key),
        })
    }

    fn read(&self) -> Result<Snapshot> {
        let path = self.root.join(&self.file);
        let file = match File::open(path) {
            Ok(file) => file,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Snapshot::default()),
            Err(error) => return Err(error.into()),
        };
        let mut bytes = Vec::new();
        (&file)
            .take(HOST_BYTES as u64 + 1)
            .read_to_end(&mut bytes)?;
        ensure!(bytes.len() <= HOST_BYTES, "oversize bitmap cache");
        ensure!(bytes.starts_with(HEADER), "invalid bitmap cache");
        let body = &mut bytes[HEADER.len()..];
        let (nonce, ciphertext) = body
            .split_at_mut_checked(NONCE_LEN)
            .ok_or_else(|| anyhow!("short bitmap cache"))?;
        let plaintext = self
            .key
            .open_in_place(
                Nonce::try_assume_unique_for_key(nonce)
                    .map_err(|_| anyhow!("invalid bitmap cache nonce"))?,
                Aad::from(self.file.as_bytes()),
                ciphertext,
            )
            .map_err(|_| anyhow!("unreadable bitmap cache"))?;
        let snapshot = decode(plaintext)?;
        let _ = file.set_modified(SystemTime::now());
        Ok(snapshot)
    }

    fn write(&self, mut plain: Vec<u8>) -> Result<()> {
        let mut nonce = [0u8; NONCE_LEN];
        SystemRandom::new()
            .fill(&mut nonce)
            .map_err(|_| anyhow!("bitmap cache randomness unavailable"))?;
        self.key
            .seal_in_place_append_tag(
                Nonce::assume_unique_for_key(nonce),
                Aad::from(self.file.as_bytes()),
                &mut plain,
            )
            .map_err(|_| anyhow!("bitmap cache encryption failed"))?;
        let new_size = (HEADER.len() + nonce.len() + plain.len()) as u64;
        fs::create_dir_all(&self.root)?;
        // Windows uses one process per session. Serialize eviction and replace
        // across workers so their snapshots share the same disk budget.
        let lock = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .open(self.root.join(".lock"))?;
        lock.lock()?;
        self.make_room(new_size, &self.file[..64])?;
        let mut file = tempfile::NamedTempFile::new_in(&self.root)?;
        file.write_all(HEADER)?;
        file.write_all(&nonce)?;
        file.write_all(&plain)?;
        file.persist(self.root.join(&self.file))?;
        Ok(())
    }

    fn make_room(&self, new_size: u64, endpoint: &str) -> Result<()> {
        let mut files = Vec::new();
        let mut total = new_size;
        let mut host_total = new_size;
        for entry in fs::read_dir(&self.root)? {
            let entry = entry?;
            let name = entry.file_name();
            let Some(name) = name.to_str() else { continue };
            let Some(stem) = name.strip_suffix(".bin") else {
                continue;
            };
            if stem.len() != 129
                || stem.as_bytes().get(64) != Some(&b'-')
                || !stem
                    .bytes()
                    .enumerate()
                    .all(|(i, c)| i == 64 || c.is_ascii_hexdigit())
                || name == self.file
                || !entry.file_type()?.is_file()
            {
                continue;
            }
            let meta = entry.metadata()?;
            let same_host = name.starts_with(endpoint);
            total = total.saturating_add(meta.len());
            if same_host {
                host_total = host_total.saturating_add(meta.len());
            }
            files.push((
                meta.modified().unwrap_or(SystemTime::UNIX_EPOCH),
                entry.path(),
                meta.len(),
                same_host,
            ));
        }
        files.sort_unstable_by_key(|entry| entry.0);
        for (_, path, bytes, same_host) in files {
            if total > TOTAL_BYTES as u64 || (same_host && host_total > HOST_BYTES as u64) {
                fs::remove_file(path)?;
                total = total.saturating_sub(bytes);
                if same_host {
                    host_total = host_total.saturating_sub(bytes);
                }
            }
        }
        Ok(())
    }
}

fn digest(parts: &[&str]) -> String {
    let mut hasher = Sha256::new();
    for part in parts {
        hasher.update((part.len() as u64).to_le_bytes());
        hasher.update(part);
    }
    format!("{:x}", hasher.finalize())
}

#[derive(Default)]
struct Snapshot {
    order: Vec<CacheEntryMetadata>,
    entries: HashMap<u64, PersistentCacheEntry>,
}

fn tile_bytes(width: u16, height: u16) -> Option<usize> {
    let len = usize::from(width)
        .checked_mul(usize::from(height))?
        .checked_mul(4)?;
    (len != 0 && len <= MAX_CACHE_IMPORT_ENTRY_BYTES).then_some(len)
}

fn pack(entries: &[CachedBitmap<'_>]) -> Vec<u8> {
    let mut bytes = Vec::new();
    let mut keys = HashSet::new();
    for entry in entries {
        if tile_bytes(entry.width, entry.height) != Some(entry.data.len())
            || !keys.insert(entry.cache_key)
        {
            continue;
        }
        if keys.len() > MAX_CACHE_IMPORT_ENTRIES
            || bytes.len() + 12 + entry.data.len() > MAX_PLAIN_BYTES
        {
            break;
        }
        bytes.extend(entry.cache_key.to_le_bytes());
        bytes.extend(entry.width.to_le_bytes());
        bytes.extend(entry.height.to_le_bytes());
        bytes.extend_from_slice(entry.data);
    }
    bytes
}

fn decode(mut data: &[u8]) -> Result<Snapshot> {
    let mut snapshot = Snapshot::default();
    while !data.is_empty() {
        ensure!(
            snapshot.order.len() < MAX_CACHE_IMPORT_ENTRIES,
            "too many cached tiles"
        );
        let (header, rest) = data
            .split_at_checked(12)
            .ok_or_else(|| anyhow!("short cache entry"))?;
        let key = u64::from_le_bytes(header[..8].try_into()?);
        let width = u16::from_le_bytes(header[8..10].try_into()?);
        let height = u16::from_le_bytes(header[10..12].try_into()?);
        let len =
            tile_bytes(width, height).ok_or_else(|| anyhow!("invalid cache tile dimensions"))?;
        let (pixels, rest) = rest
            .split_at_checked(len)
            .ok_or_else(|| anyhow!("short cache tile"))?;
        ensure!(!snapshot.entries.contains_key(&key), "duplicate cache tile");
        snapshot.order.push(CacheEntryMetadata {
            cache_key: key,
            bitmap_len: len as u32,
        });
        snapshot.entries.insert(
            key,
            PersistentCacheEntry {
                cache_key: key,
                width,
                height,
                data: pixels.to_vec(),
            },
        );
        data = rest;
    }
    Ok(snapshot)
}

pub(crate) struct BitmapCache {
    target: Arc<Target>,
    snapshot: Snapshot,
}

impl BitmapCache {
    pub async fn open(
        config: &crate::api::desktop::DesktopBitmapCache,
        host: &str,
        port: u16,
        fingerprint: &str,
        domain: &str,
        user: &str,
    ) -> Option<Self> {
        let target = Arc::new(Target::new(config, host, port, fingerprint, domain, user)?);
        let snapshot = if let Ok(slot) = IO.try_acquire() {
            let reader = target.clone();
            let task = tokio::task::spawn_blocking(move || {
                let _slot = slot;
                reader.read()
            });
            match tokio::time::timeout(Duration::from_millis(150), task).await {
                Ok(Ok(Ok(snapshot))) => snapshot,
                _ => {
                    tracing::debug!(
                        "RDP bitmap cache could not be read; continuing without cached tiles"
                    );
                    Snapshot::default()
                }
            }
        } else {
            Snapshot::default()
        };
        Some(Self { target, snapshot })
    }
}

impl PersistentCacheStore for BitmapCache {
    fn entries(&mut self) -> Result<Vec<CacheEntryMetadata>, PersistentCacheError> {
        Ok(std::mem::take(&mut self.snapshot.order))
    }

    fn load(&mut self, key: u64) -> Result<Option<PersistentCacheEntry>, PersistentCacheError> {
        Ok(self.snapshot.entries.remove(&key))
    }

    fn import_finished(&mut self) {
        self.snapshot = Snapshot::default();
    }

    fn save(&mut self, entries: &[CachedBitmap<'_>]) -> Result<(), PersistentCacheError> {
        let Ok(slot) = IO.try_acquire() else {
            return Ok(());
        };
        let target = self.target.clone();
        let buffer = pack(entries);
        if !buffer.is_empty() {
            tokio::task::spawn_blocking(move || {
                let _slot = slot;
                if target.write(buffer).is_err() {
                    tracing::debug!("RDP bitmap cache could not be saved");
                }
            });
        }
        Ok(())
    }
}

#[cfg(windows)]
pub(crate) async fn finish_writes() {
    let _ =
        tokio::time::timeout(Duration::from_millis(250), IO.acquire_many(IO_SLOTS as u32)).await;
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::desktop::DesktopBitmapCache;

    #[test]
    fn cache_payload_is_encrypted_and_bound_to_endpoint_certificate_and_user() {
        let root = tempfile::tempdir().unwrap();
        let config = DesktopBitmapCache {
            directory: root.path().to_str().unwrap().into(),
            key: vec![65; 32],
        };
        let address = |port, certificate, user| {
            Target::new(&config, "windows.test", port, certificate, "corp", user).unwrap()
        };
        let target = address(3389, "cert", "alice");
        let image = [0xba; 64];
        let plaintext = pack(&[CachedBitmap {
            cache_key: 9,
            width: 4,
            height: 4,
            data: &image,
        }]);
        target.write(plaintext).unwrap();
        let ciphertext = fs::read(root.path().join(&target.file)).unwrap();
        assert!(!ciphertext.windows(image.len()).any(|bytes| bytes == image));
        assert_eq!(target.read().unwrap().entries[&9].data, image);
        for other in [
            address(3390, "cert", "alice"),
            address(3389, "new", "alice"),
            address(3389, "cert", "bob"),
        ] {
            assert!(other.read().unwrap().entries.is_empty());
            fs::write(root.path().join(&other.file), &ciphertext).unwrap();
            assert!(other.read().is_err());
        }
    }

    #[test]
    fn only_bounded_mru_tiles_are_loaded() {
        let pixels = [127; MAX_CACHE_IMPORT_ENTRY_BYTES];
        let entries: Vec<_> = (0..600)
            .map(|cache_key| CachedBitmap {
                cache_key,
                width: 128,
                height: 128,
                data: &pixels,
            })
            .collect();
        let data = pack(&entries);
        assert!(data.len() <= MAX_PLAIN_BYTES);
        let snapshot = decode(&data).unwrap();
        assert_eq!(snapshot.order[0].cache_key, 0);
        assert!(snapshot.order.len() < entries.len());
        assert!(decode(&data[..data.len() - 1]).is_err());
    }
}
