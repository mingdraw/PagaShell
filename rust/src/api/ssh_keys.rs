use std::fmt;
use std::time::Duration;

use anyhow::{anyhow, Result};
use russh::keys::ssh_key::private::{EcdsaKeypair, Ed25519Keypair, KeypairData, RsaKeypair};
use russh::keys::ssh_key::public::KeyData;
use russh::keys::ssh_key::rand_core::{TryCryptoRng, TryRng, UnwrapErr};
use russh::keys::ssh_key::{EcdsaCurve, LineEnding};
use russh::keys::{HashAlg, PrivateKey, PublicKey};

use super::ssh::{key_ops_exec, load_private_key, KeyOpsExecOutput};

const MAX_COMMENT_CHARS: usize = 256;
const MAX_PUBLIC_KEY_BYTES: usize = 32 * 1024;
const MAX_DEPLOY_OUTPUT_BYTES: usize = 64 * 1024;
const MAX_LIST_OUTPUT_BYTES: usize = 1024 * 1024;
const MAX_REMOTE_KEYGEN_OUTPUT_BYTES: usize = 64 * 1024;
const DEPLOY_TIMEOUT: Duration = Duration::from_secs(15);
const LIST_TIMEOUT: Duration = Duration::from_secs(15);
const REMOTE_KEYGEN_TIMEOUT: Duration = Duration::from_secs(30);

/// 本地生成的 SSH 密钥对（跨 FFI 数据结构；私钥绝不进入日志或错误信息）。
pub struct RustGeneratedSshKeyPair {
    pub private_key_pem: String,
    pub public_key_openssh: String,
    pub fingerprint_sha256: String,
    pub algorithm: String,
    pub comment: String,
}

impl fmt::Debug for RustGeneratedSshKeyPair {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("RustGeneratedSshKeyPair")
            .field("private_key_pem", &"<redacted>")
            .field("public_key_openssh", &self.public_key_openssh)
            .field("fingerprint_sha256", &self.fingerprint_sha256)
            .field("algorithm", &self.algorithm)
            .field("comment", &self.comment)
            .finish()
    }
}

/// SSH 公钥摘要信息（跨 FFI 数据结构）。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RustSshPublicKeyInfo {
    pub public_key_openssh: String,
    pub fingerprint_sha256: String,
    pub algorithm: String,
    pub comment: String,
}

/// 远端主机 `~/.ssh/*.pub` 中的公钥条目（跨 FFI 数据结构，绝不包含私钥）。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RustRemotePublicKeyEntry {
    pub file_name: String,
    pub remote_path: String,
    pub public_key_openssh: String,
    pub fingerprint_sha256: String,
    pub algorithm: String,
    pub comment: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum KeyGenAlgorithm {
    Ed25519,
    EcdsaP256,
    EcdsaP384,
    Rsa3072,
    Rsa4096,
}

impl KeyGenAlgorithm {
    fn parse(wire_id: &str) -> Result<Self> {
        match wire_id {
            "ed25519" => Ok(Self::Ed25519),
            "ecdsa_p256" => Ok(Self::EcdsaP256),
            "ecdsa_p384" => Ok(Self::EcdsaP384),
            "rsa_3072" => Ok(Self::Rsa3072),
            "rsa_4096" => Ok(Self::Rsa4096),
            _ => Err(anyhow!("不支持的 SSH 密钥算法")),
        }
    }

    fn default_file_name(self) -> &'static str {
        match self {
            Self::Ed25519 => "id_ed25519",
            Self::EcdsaP256 => "id_ecdsa",
            Self::EcdsaP384 => "id_ecdsa_p384",
            Self::Rsa3072 => "id_rsa",
            Self::Rsa4096 => "id_rsa_4096",
        }
    }

    fn ssh_keygen_args(self) -> (&'static str, &'static str) {
        match self {
            Self::Ed25519 => ("ed25519", ""),
            Self::EcdsaP256 => ("ecdsa", "256"),
            Self::EcdsaP384 => ("ecdsa", "384"),
            Self::Rsa3072 => ("rsa", "3072"),
            Self::Rsa4096 => ("rsa", "4096"),
        }
    }
}

struct OsCryptoRng(ring::rand::SystemRandom);

impl OsCryptoRng {
    fn new() -> Self {
        Self(ring::rand::SystemRandom::new())
    }
}

#[derive(Debug)]
struct OsRngError;

impl fmt::Display for OsRngError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("OS CSPRNG unavailable")
    }
}

impl std::error::Error for OsRngError {}

impl TryRng for OsCryptoRng {
    type Error = OsRngError;

    fn try_next_u32(&mut self) -> std::result::Result<u32, Self::Error> {
        let mut buf = [0u8; 4];
        self.try_fill_bytes(&mut buf)?;
        Ok(u32::from_le_bytes(buf))
    }

    fn try_next_u64(&mut self) -> std::result::Result<u64, Self::Error> {
        let mut buf = [0u8; 8];
        self.try_fill_bytes(&mut buf)?;
        Ok(u64::from_le_bytes(buf))
    }

    fn try_fill_bytes(&mut self, dst: &mut [u8]) -> std::result::Result<(), Self::Error> {
        use ring::rand::SecureRandom;
        self.0.fill(dst).map_err(|_| OsRngError)
    }
}

impl TryCryptoRng for OsCryptoRng {}

fn validate_comment(comment: &str) -> Result<String> {
    if comment.chars().any(char::is_control) {
        return Err(anyhow!("密钥备注不能包含换行或控制字符"));
    }
    if comment.chars().count() > MAX_COMMENT_CHARS {
        return Err(anyhow!("密钥备注不能超过 256 个字符"));
    }
    Ok(comment.trim().to_string())
}

fn format_public_key_algorithm(public_key: &PublicKey) -> String {
    match public_key.key_data() {
        KeyData::Ed25519(_) => "Ed25519".to_string(),
        KeyData::Ecdsa(key) => match key.curve() {
            EcdsaCurve::NistP256 => "ECDSA P-256".to_string(),
            EcdsaCurve::NistP384 => "ECDSA P-384".to_string(),
            EcdsaCurve::NistP521 => "ECDSA P-521".to_string(),
        },
        KeyData::Rsa(key) => format!("RSA {}", key.key_size()),
        KeyData::SkEd25519(_) => "Ed25519-SK".to_string(),
        KeyData::SkEcdsaSha2NistP256(_) => "ECDSA P-256-SK".to_string(),
        KeyData::Dsa(_) => "DSA".to_string(),
        _ => public_key.algorithm().as_str().to_string(),
    }
}

fn public_key_to_info(public_key: &PublicKey) -> Result<RustSshPublicKeyInfo> {
    let mut normalized = public_key.clone();
    let clean_comment: String = normalized
        .comment()
        .as_str_lossy()
        .trim()
        .chars()
        .filter(|ch| !ch.is_control())
        .collect();
    normalized.set_comment(clean_comment.as_str());
    let public_key_openssh = normalized
        .to_openssh()
        .map_err(|_| anyhow!("编码 SSH 公钥失败"))?;
    let fingerprint_sha256 = normalized.fingerprint(HashAlg::Sha256).to_string();
    let algorithm = format_public_key_algorithm(&normalized);
    Ok(RustSshPublicKeyInfo {
        public_key_openssh,
        fingerprint_sha256,
        algorithm,
        comment: clean_comment,
    })
}

struct ValidatedPublicKey {
    key_type: String,
    key_body: String,
    canonical_line: String,
}

fn validate_single_line_public_key(public_key: &str) -> Result<ValidatedPublicKey> {
    if public_key.len() > MAX_PUBLIC_KEY_BYTES {
        return Err(anyhow!("公钥长度不能超过 32 KiB"));
    }
    if public_key
        .bytes()
        .any(|b| b == b'\r' || b == b'\n' || b == 0 || (b < 0x20 && b != b'\t') || b == 0x7f)
    {
        return Err(anyhow!(
            "公钥必须为单行 OpenSSH 格式，不能包含换行或控制字符"
        ));
    }
    let trimmed = public_key.trim();
    if trimmed.is_empty() {
        return Err(anyhow!("公钥不能为空"));
    }
    let parsed = PublicKey::from_openssh(trimmed)
        .map_err(|_| anyhow!("公钥格式无效，请提供有效的单行 OpenSSH 公钥"))?;
    if parsed
        .comment()
        .as_str_lossy()
        .chars()
        .any(char::is_control)
    {
        return Err(anyhow!("公钥备注不能包含控制字符"));
    }
    let canonical_line = parsed
        .to_openssh()
        .map_err(|_| anyhow!("公钥格式无效，请提供有效的单行 OpenSSH 公钥"))?;
    if canonical_line.len() > MAX_PUBLIC_KEY_BYTES
        || canonical_line
            .bytes()
            .any(|b| b == b'\r' || b == b'\n' || b == 0)
    {
        return Err(anyhow!("公钥格式无效，请提供有效的单行 OpenSSH 公钥"));
    }
    let mut parts = canonical_line.split_ascii_whitespace();
    let key_type = parts
        .next()
        .ok_or_else(|| anyhow!("公钥格式无效，请提供有效的单行 OpenSSH 公钥"))?
        .to_string();
    let key_body = parts
        .next()
        .ok_or_else(|| anyhow!("公钥格式无效，请提供有效的单行 OpenSSH 公钥"))?
        .to_string();
    Ok(ValidatedPublicKey {
        key_type,
        key_body,
        canonical_line,
    })
}

fn validate_remote_file_name(
    algorithm: KeyGenAlgorithm,
    file_name: Option<String>,
) -> Result<String> {
    let Some(raw) = file_name else {
        return Ok(algorithm.default_file_name().to_string());
    };
    if raw.chars().any(char::is_control) {
        return Err(anyhow!("密钥文件名不能包含控制字符"));
    }
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(algorithm.default_file_name().to_string());
    }
    if trimmed.contains('/') || trimmed.contains('\\') || trimmed.contains("..") {
        return Err(anyhow!("密钥文件名不能包含路径分隔符或上级目录引用"));
    }
    let base = trimmed.strip_suffix(".pub").unwrap_or(trimmed);
    if base.is_empty() || base.len() > 64 {
        return Err(anyhow!("密钥文件名长度须在 1 到 64 个字符之间"));
    }
    let bytes = base.as_bytes();
    if !bytes[0].is_ascii_alphanumeric()
        || !bytes
            .iter()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
    {
        return Err(anyhow!(
            "密钥文件名仅支持字母、数字、点、下划线和连字符，且须以字母或数字开头"
        ));
    }
    if matches!(
        base,
        "authorized_keys" | "authorized_keys2" | "known_hosts" | "known_hosts.old" | "config"
    ) {
        return Err(anyhow!("密钥文件名不能使用 SSH 系统保留名称"));
    }
    Ok(base.to_string())
}

fn posix_single_quote(value: &str) -> String {
    debug_assert!(!value.contains('\0'));
    let mut quoted = String::with_capacity(value.len() + 2);
    quoted.push('\'');
    for ch in value.chars() {
        if ch == '\'' {
            quoted.push_str("'\\''");
        } else {
            quoted.push(ch);
        }
    }
    quoted.push('\'');
    quoted
}

fn wrap_posix_sh(script: &str, args: &[&str]) -> String {
    debug_assert!(!script.contains('\''));
    let mut command = format!("/bin/sh -c {} _", posix_single_quote(script));
    for arg in args {
        command.push(' ');
        command.push_str(&posix_single_quote(arg));
    }
    command
}

const DEPLOY_PUBLIC_KEY_SCRIPT: &str = r##"set -fu
if [ -z "${HOME:-}" ] || [ ! -d "$HOME" ]; then
  printf "PAGASHELL_ERR:HOME_UNAVAILABLE\n" >&2
  exit 2
fi
key_type=$1
key_body=$2
canonical_line=$3
cr=$(printf "\r")
tab=$(printf "\t")
matches_key_at_start() {
  cand=$1
  case "$cand" in
    "$key_type "*|"$key_type$tab"*)
      rest=${cand#"$key_type"}
      while :; do
        case "$rest" in
          " "*|"$tab"*) rest=${rest#?} ;;
          *) break ;;
        esac
      done
      case "$rest" in
        "$key_body"|"$key_body "*|"$key_body$tab"*) return 0 ;;
      esac
      ;;
  esac
  return 1
}
line_matches_key() {
  raw_line=${1%"$cr"}
  trimmed=$raw_line
  while :; do
    case "$trimmed" in
      " "*|"$tab"*) trimmed=${trimmed#?} ;;
      *) break ;;
    esac
  done
  case "$trimmed" in
    ""|"#"*) return 1 ;;
  esac
  case "$trimmed" in
    *"$key_body"*) ;;
    *) return 1 ;;
  esac
  if matches_key_at_start "$trimmed"; then
    return 0
  fi
  scan=$trimmed
  in_q=0
  esc=0
  while [ -n "$scan" ]; do
    rest_after=${scan#?}
    ch=${scan%"$rest_after"}
    scan=$rest_after
    if [ "$esc" -eq 1 ]; then
      esc=0
    elif [ "$in_q" -eq 1 ]; then
      if [ "$ch" = "\\" ]; then
        esc=1
      elif [ "$ch" = "\"" ]; then
        in_q=0
      fi
    else
      if [ "$ch" = "\"" ]; then
        in_q=1
      elif [ "$ch" = " " ] || [ "$ch" = "$tab" ]; then
        while :; do
          case "$scan" in
            " "*|"$tab"*) scan=${scan#?} ;;
            *) break ;;
          esac
        done
        if matches_key_at_start "$scan"; then
          return 0
        fi
        return 1
      fi
    fi
  done
  return 1
}
umask 077
ssh_dir="$HOME/.ssh"
auth_keys="$ssh_dir/authorized_keys"
mkdir -p "$ssh_dir" || { printf "PAGASHELL_ERR:MKDIR_FAILED\n" >&2; exit 3; }
chmod 700 "$ssh_dir" || { printf "PAGASHELL_ERR:CHMOD_DIR_FAILED\n" >&2; exit 4; }
found=0
needs_newline=0
if [ -e "$auth_keys" ] || [ -L "$auth_keys" ]; then
  if [ -d "$auth_keys" ]; then
    printf "PAGASHELL_ERR:AUTH_KEYS_IS_DIR\n" >&2
    exit 5
  fi
  if [ ! -r "$auth_keys" ]; then
    printf "PAGASHELL_ERR:AUTH_KEYS_UNREADABLE\n" >&2
    exit 6
  fi
  line=""
  while IFS= read -r line; do
    needs_newline=0
    if line_matches_key "$line"; then
      found=1
      break
    fi
  done < "$auth_keys"
  if [ "$found" -eq 0 ] && [ -n "$line" ]; then
    needs_newline=1
    if line_matches_key "$line"; then
      found=1
    fi
  fi
fi
if [ "$found" -eq 1 ]; then
  chmod 600 "$auth_keys" >/dev/null 2>&1 || true
  printf "PAGASHELL_RESULT:already_present\n"
  exit 0
fi
if [ "$needs_newline" -eq 1 ]; then
  printf "\n%s\n" "$canonical_line" >> "$auth_keys" || { printf "PAGASHELL_ERR:WRITE_FAILED\n" >&2; exit 7; }
else
  printf "%s\n" "$canonical_line" >> "$auth_keys" || { printf "PAGASHELL_ERR:WRITE_FAILED\n" >&2; exit 7; }
fi
chmod 600 "$auth_keys" || { printf "PAGASHELL_ERR:CHMOD_FILE_FAILED\n" >&2; exit 8; }
if command -v restorecon >/dev/null 2>&1; then
  restorecon -R "$ssh_dir" >/dev/null 2>&1 || true
fi
printf "PAGASHELL_RESULT:deployed\n"
"##;

const LIST_REMOTE_PUBLIC_KEYS_SCRIPT: &str = r##"set -u
if [ -z "${HOME:-}" ] || [ ! -d "$HOME" ]; then
  printf "PAGASHELL_ERR:HOME_UNAVAILABLE\n" >&2
  exit 2
fi
ssh_dir="$HOME/.ssh"
if [ ! -d "$ssh_dir" ]; then
  exit 0
fi
if [ ! -r "$ssh_dir" ] || [ ! -x "$ssh_dir" ]; then
  printf "PAGASHELL_ERR:SSH_DIR_UNREADABLE\n" >&2
  exit 3
fi
cr=$(printf "\r")
nl=$(printf "\n_")
nl=${nl%_}
tab=$(printf "\t")
for f in "$ssh_dir"/*.pub; do
  [ -f "$f" ] || continue
  [ ! -L "$f" ] || continue
  [ -r "$f" ] || continue
  name=${f##*/}
  case "$name" in
    *"$nl"*|*"$cr"*) continue ;;
  esac
  size=$(wc -c < "$f" 2>/dev/null || printf "999999")
  while :; do
    case "$size" in
      " "*|"$tab"*) size=${size#?} ;;
      *" "|*"$tab") size=${size%?} ;;
      *) break ;;
    esac
  done
  case "$size" in
    ""|*[!0-9]*) continue ;;
  esac
  if [ "$size" -eq 0 ] || [ "$size" -gt 32768 ]; then
    continue
  fi
  key_line=""
  skip_file=0
  line=""
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%"$cr"}
    trimmed=$line
    while :; do
      case "$trimmed" in
        " "*|"$tab"*) trimmed=${trimmed#?} ;;
        *) break ;;
      esac
    done
    case "$trimmed" in
      ""|"#"*) continue ;;
      "-----"*|"PuTTY-User-Key-File"*)
        skip_file=1
        break
        ;;
      *)
        key_line=$trimmed
        break
        ;;
    esac
  done < "$f"
  if [ "$skip_file" -eq 0 ] && [ -n "$key_line" ]; then
    printf "PAGASHELL_PUB_BEGIN\n"
    printf "PATH:%s\n" "$f"
    printf "NAME:%s\n" "$name"
    printf "KEY:%s\n" "$key_line"
    printf "PAGASHELL_PUB_END\n"
  fi
done
"##;

const GENERATE_REMOTE_KEY_PAIR_SCRIPT: &str = r##"set -eu
if [ -z "${HOME:-}" ] || [ ! -d "$HOME" ]; then
  printf "PAGASHELL_ERR:HOME_UNAVAILABLE\n" >&2
  exit 2
fi
if ! command -v ssh-keygen >/dev/null 2>&1; then
  printf "PAGASHELL_ERR:SSH_KEYGEN_MISSING\n" >&2
  exit 3
fi
key_name=$1
key_type=$2
key_bits=$3
comment=$4
ssh_dir="$HOME/.ssh"
priv_path="$ssh_dir/$key_name"
pub_path="$ssh_dir/$key_name.pub"
umask 077
mkdir -p "$ssh_dir" || { printf "PAGASHELL_ERR:MKDIR_FAILED\n" >&2; exit 4; }
chmod 700 "$ssh_dir" || { printf "PAGASHELL_ERR:CHMOD_DIR_FAILED\n" >&2; exit 5; }
if [ -e "$priv_path" ] || [ -L "$priv_path" ] || [ -e "$pub_path" ] || [ -L "$pub_path" ]; then
  printf "PAGASHELL_ERR:FILE_EXISTS\n" >&2
  exit 6
fi
if [ -n "$key_bits" ]; then
  ssh-keygen -q -t "$key_type" -b "$key_bits" -N "" -C "$comment" -f "$priv_path" </dev/null >/dev/null || {
    printf "PAGASHELL_ERR:KEYGEN_FAILED\n" >&2
    exit 7
  }
else
  ssh-keygen -q -t "$key_type" -N "" -C "$comment" -f "$priv_path" </dev/null >/dev/null || {
    printf "PAGASHELL_ERR:KEYGEN_FAILED\n" >&2
    exit 7
  }
fi
chmod 600 "$priv_path" >/dev/null 2>&1 || true
chmod 644 "$pub_path" >/dev/null 2>&1 || true
if [ ! -f "$pub_path" ] || [ -L "$pub_path" ]; then
  printf "PAGASHELL_ERR:PUB_MISSING\n" >&2
  exit 8
fi
pub_line=""
IFS= read -r pub_line < "$pub_path" || [ -n "$pub_line" ]
cr=$(printf "\r")
pub_line=${pub_line%"$cr"}
printf "PAGASHELL_GEN_PATH:%s\n" "$pub_path"
printf "PAGASHELL_GEN_KEY:%s\n" "$pub_line"
"##;

fn build_deploy_command(validated: &ValidatedPublicKey) -> String {
    wrap_posix_sh(
        DEPLOY_PUBLIC_KEY_SCRIPT,
        &[
            &validated.key_type,
            &validated.key_body,
            &validated.canonical_line,
        ],
    )
}

fn build_list_command() -> String {
    wrap_posix_sh(LIST_REMOTE_PUBLIC_KEYS_SCRIPT, &[])
}

fn build_remote_keygen_command(
    algorithm: KeyGenAlgorithm,
    key_name: &str,
    comment: &str,
) -> String {
    let (key_type, key_bits) = algorithm.ssh_keygen_args();
    wrap_posix_sh(
        GENERATE_REMOTE_KEY_PAIR_SCRIPT,
        &[key_name, key_type, key_bits, comment],
    )
}

fn extract_error_code(stderr: &[u8]) -> Option<&str> {
    let text = std::str::from_utf8(stderr).ok()?;
    text.lines()
        .find_map(|line| line.trim().strip_prefix("PAGASHELL_ERR:"))
}

fn parse_deploy_output(output: &KeyOpsExecOutput) -> Result<String> {
    if output.exit_code != 0 {
        let message = match extract_error_code(&output.stderr) {
            Some("HOME_UNAVAILABLE") => "无法确定远端用户主目录",
            Some("MKDIR_FAILED") => "无法创建远端 ~/.ssh 目录，请检查目录权限",
            Some("CHMOD_DIR_FAILED") => "无法设置远端 ~/.ssh 目录权限（700）",
            Some("AUTH_KEYS_IS_DIR") => "远端 ~/.ssh/authorized_keys 是目录而非文件",
            Some("AUTH_KEYS_UNREADABLE") => "无权限读取远端 ~/.ssh/authorized_keys",
            Some("WRITE_FAILED") => "写入远端 ~/.ssh/authorized_keys 失败，请检查权限或磁盘空间",
            Some("CHMOD_FILE_FAILED") => "无法设置远端 ~/.ssh/authorized_keys 文件权限（600）",
            _ => "远端部署公钥失败，请检查目录权限与磁盘空间",
        };
        return Err(anyhow!(message));
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    for line in stdout.lines() {
        if let Some(status) = line.trim().strip_prefix("PAGASHELL_RESULT:") {
            match status {
                "deployed" => return Ok("deployed".to_string()),
                "already_present" => return Ok("already_present".to_string()),
                _ => {}
            }
        }
    }
    Err(anyhow!("远端公钥部署返回了无法识别的结果"))
}

fn parse_list_output(output: &KeyOpsExecOutput) -> Result<Vec<RustRemotePublicKeyEntry>> {
    if output.exit_code != 0 {
        let message = match extract_error_code(&output.stderr) {
            Some("HOME_UNAVAILABLE") => "无法确定远端用户主目录",
            Some("SSH_DIR_UNREADABLE") => "无权限读取远端 ~/.ssh 目录",
            _ => "读取远端公钥列表失败，请检查 ~/.ssh 目录权限",
        };
        return Err(anyhow!(message));
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    let mut entries = Vec::new();
    let mut in_block = false;
    let mut path = String::new();
    let mut name = String::new();
    let mut key_line = String::new();

    for raw_line in stdout.lines() {
        let line = raw_line.trim_end_matches('\r');
        match line {
            "PAGASHELL_PUB_BEGIN" => {
                in_block = true;
                path.clear();
                name.clear();
                key_line.clear();
            }
            "PAGASHELL_PUB_END" if in_block => {
                in_block = false;
                if name.is_empty() || path.is_empty() || key_line.is_empty() {
                    continue;
                }
                if key_line.len() > MAX_PUBLIC_KEY_BYTES {
                    continue;
                }
                if let Ok(parsed) = PublicKey::from_openssh(key_line.trim()) {
                    if let Ok(info) = public_key_to_info(&parsed) {
                        entries.push(RustRemotePublicKeyEntry {
                            file_name: name.clone(),
                            remote_path: path.clone(),
                            public_key_openssh: info.public_key_openssh,
                            fingerprint_sha256: info.fingerprint_sha256,
                            algorithm: info.algorithm,
                            comment: info.comment,
                        });
                    }
                }
            }
            _ if in_block => {
                if let Some(value) = line.strip_prefix("PATH:") {
                    path = value.to_string();
                } else if let Some(value) = line.strip_prefix("NAME:") {
                    name = value.to_string();
                } else if let Some(value) = line.strip_prefix("KEY:") {
                    key_line = value.to_string();
                }
            }
            _ => {}
        }
    }
    entries.sort_by(|a, b| a.file_name.cmp(&b.file_name));
    Ok(entries)
}

fn parse_remote_keygen_output(
    key_name: &str,
    output: &KeyOpsExecOutput,
) -> Result<RustRemotePublicKeyEntry> {
    if output.exit_code != 0 {
        return match extract_error_code(&output.stderr) {
            Some("HOME_UNAVAILABLE") => Err(anyhow!("无法确定远端用户主目录")),
            Some("SSH_KEYGEN_MISSING") => {
                Err(anyhow!("远端服务器未安装 ssh-keygen，无法在远端生成密钥对"))
            }
            Some("MKDIR_FAILED") => Err(anyhow!("无法创建远端 ~/.ssh 目录，请检查目录权限")),
            Some("CHMOD_DIR_FAILED") => Err(anyhow!("无法设置远端 ~/.ssh 目录权限（700）")),
            Some("FILE_EXISTS") => Err(anyhow!(
                "远端已存在同名密钥文件 ~/.ssh/{key_name}，已拒绝覆盖"
            )),
            Some("KEYGEN_FAILED") => Err(anyhow!(
                "远端 ssh-keygen 生成密钥失败，请检查算法支持与目录权限"
            )),
            Some("PUB_MISSING") => Err(anyhow!("未能读取远端生成的公钥文件")),
            _ => Err(anyhow!("远端生成密钥对失败，请检查 ssh-keygen 与目录权限")),
        };
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    let mut remote_path = None;
    let mut pub_line = None;
    for raw_line in stdout.lines() {
        let line = raw_line.trim_end_matches('\r');
        if let Some(path) = line.strip_prefix("PAGASHELL_GEN_PATH:") {
            remote_path = Some(path.to_string());
        } else if let Some(key) = line.strip_prefix("PAGASHELL_GEN_KEY:") {
            pub_line = Some(key.to_string());
        }
    }
    let remote_path = remote_path.ok_or_else(|| anyhow!("未能获取远端生成的公钥路径"))?;
    let pub_line = pub_line.ok_or_else(|| anyhow!("未能读取远端生成的公钥内容"))?;
    if pub_line.len() > MAX_PUBLIC_KEY_BYTES {
        return Err(anyhow!("远端生成的公钥文件异常过大"));
    }
    let parsed =
        PublicKey::from_openssh(pub_line.trim()).map_err(|_| anyhow!("远端生成的公钥格式无效"))?;
    let info = public_key_to_info(&parsed)?;
    Ok(RustRemotePublicKeyEntry {
        file_name: format!("{key_name}.pub"),
        remote_path,
        public_key_openssh: info.public_key_openssh,
        fingerprint_sha256: info.fingerprint_sha256,
        algorithm: info.algorithm,
        comment: info.comment,
    })
}

/// 在本机生成 SSH 密钥对（可选口令加密），私钥仅在内存返回。
pub async fn ssh_generate_key_pair(
    algorithm: String,
    comment: String,
    passphrase: Option<String>,
) -> Result<RustGeneratedSshKeyPair> {
    let alg = KeyGenAlgorithm::parse(algorithm.trim())?;
    let clean_comment = validate_comment(&comment)?;
    let clean_passphrase = passphrase.filter(|p| !p.is_empty());

    tokio::task::spawn_blocking(move || {
        let mut rng = UnwrapErr(OsCryptoRng::new());
        let key_data = match alg {
            KeyGenAlgorithm::Ed25519 => KeypairData::from(Ed25519Keypair::random(&mut rng)),
            KeyGenAlgorithm::EcdsaP256 => KeypairData::from(
                EcdsaKeypair::random(&mut rng, EcdsaCurve::NistP256)
                    .map_err(|_| anyhow!("生成 ECDSA P-256 密钥失败"))?,
            ),
            KeyGenAlgorithm::EcdsaP384 => KeypairData::from(
                EcdsaKeypair::random(&mut rng, EcdsaCurve::NistP384)
                    .map_err(|_| anyhow!("生成 ECDSA P-384 密钥失败"))?,
            ),
            KeyGenAlgorithm::Rsa3072 => KeypairData::from(
                RsaKeypair::random(&mut rng, 3072)
                    .map_err(|_| anyhow!("生成 RSA 3072 密钥失败"))?,
            ),
            KeyGenAlgorithm::Rsa4096 => KeypairData::from(
                RsaKeypair::random(&mut rng, 4096)
                    .map_err(|_| anyhow!("生成 RSA 4096 密钥失败"))?,
            ),
        };
        let private_key = PrivateKey::new(key_data, clean_comment.as_str())
            .map_err(|_| anyhow!("构建 SSH 私钥失败"))?;
        let public_info = public_key_to_info(private_key.public_key())?;
        let encoded_private = if let Some(phrase) = clean_passphrase {
            let mut encrypt_rng = OsCryptoRng::new();
            let encrypted = private_key
                .encrypt(&mut encrypt_rng, phrase.as_bytes())
                .map_err(|_| anyhow!("加密 SSH 私钥失败"))?;
            encrypted
                .to_openssh(LineEnding::LF)
                .map_err(|_| anyhow!("编码 SSH 私钥失败"))?
        } else {
            private_key
                .to_openssh(LineEnding::LF)
                .map_err(|_| anyhow!("编码 SSH 私钥失败"))?
        };
        Ok(RustGeneratedSshKeyPair {
            private_key_pem: encoded_private.to_string(),
            public_key_openssh: public_info.public_key_openssh,
            fingerprint_sha256: public_info.fingerprint_sha256,
            algorithm: public_info.algorithm,
            comment: public_info.comment,
        })
    })
    .await
    .map_err(|_| anyhow!("生成 SSH 密钥对失败"))?
}

/// 从已有私钥（OpenSSH/PEM/PPK）派生标准单行 OpenSSH 公钥与 SHA-256 指纹。
pub async fn ssh_derive_public_key(
    private_key: String,
    passphrase: Option<String>,
) -> Result<RustSshPublicKeyInfo> {
    let key = load_private_key(private_key, passphrase).await?;
    public_key_to_info(key.public_key())
}

/// 将单行 OpenSSH 公钥幂等部署到远端 `~/.ssh/authorized_keys`。
///
/// 返回 `"deployed"` 或 `"already_present"`。
pub async fn ssh_deploy_public_key(session_id: u32, public_key: String) -> Result<String> {
    let validated = validate_single_line_public_key(&public_key)?;
    let command = build_deploy_command(&validated);
    let output = key_ops_exec(session_id, command, DEPLOY_TIMEOUT, MAX_DEPLOY_OUTPUT_BYTES).await?;
    parse_deploy_output(&output)
}

/// 读取远端主机 `~/.ssh/*.pub` 中的有效公钥条目（绝不读取私钥文件）。
pub async fn ssh_list_remote_public_keys(session_id: u32) -> Result<Vec<RustRemotePublicKeyEntry>> {
    let command = build_list_command();
    let output = key_ops_exec(session_id, command, LIST_TIMEOUT, MAX_LIST_OUTPUT_BYTES).await?;
    parse_list_output(&output)
}

/// 在远端主机 `~/.ssh/` 下调用 `ssh-keygen` 生成新密钥对，并仅回传生成的 `.pub` 公钥信息。
pub async fn ssh_generate_remote_key_pair(
    session_id: u32,
    algorithm: String,
    file_name: Option<String>,
    comment: String,
) -> Result<RustRemotePublicKeyEntry> {
    let alg = KeyGenAlgorithm::parse(algorithm.trim())?;
    let clean_comment = validate_comment(&comment)?;
    let key_name = validate_remote_file_name(alg, file_name)?;
    let command = build_remote_keygen_command(alg, &key_name, &clean_comment);
    let output = key_ops_exec(
        session_id,
        command,
        REMOTE_KEYGEN_TIMEOUT,
        MAX_REMOTE_KEYGEN_OUTPUT_BYTES,
    )
    .await?;
    parse_remote_keygen_output(&key_name, &output)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn generate_and_derive_all_five_algorithms() {
        let cases = [
            ("ed25519", "Ed25519", "ssh-ed25519 "),
            ("ecdsa_p256", "ECDSA P-256", "ecdsa-sha2-nistp256 "),
            ("ecdsa_p384", "ECDSA P-384", "ecdsa-sha2-nistp384 "),
            ("rsa_3072", "RSA 3072", "ssh-rsa "),
            ("rsa_4096", "RSA 4096", "ssh-rsa "),
        ];

        for (wire_id, expected_label, expected_prefix) in cases {
            let pair =
                ssh_generate_key_pair(wire_id.to_string(), format!("tester@{wire_id}"), None)
                    .await
                    .expect("keygen should succeed");

            assert!(pair.private_key_pem.contains("BEGIN OPENSSH PRIVATE KEY"));
            assert!(pair.public_key_openssh.starts_with(expected_prefix));
            assert!(pair.fingerprint_sha256.starts_with("SHA256:"));
            assert_eq!(pair.algorithm, expected_label);
            assert_eq!(pair.comment, format!("tester@{wire_id}"));
            assert!(!format!("{pair:?}").contains(&pair.private_key_pem));

            let derived = ssh_derive_public_key(pair.private_key_pem.clone(), None)
                .await
                .expect("derive should round-trip");
            assert_eq!(derived.public_key_openssh, pair.public_key_openssh);
            assert_eq!(derived.fingerprint_sha256, pair.fingerprint_sha256);
            assert_eq!(derived.algorithm, expected_label);
            assert_eq!(derived.comment, format!("tester@{wire_id}"));
        }
    }

    #[tokio::test]
    async fn generate_with_passphrase_round_trips_and_sanitizes_errors() {
        let secret_phrase = "super-secret-passphrase-123!";
        let pair = ssh_generate_key_pair(
            "ed25519".to_string(),
            "alice@pagashell".to_string(),
            Some(secret_phrase.to_string()),
        )
        .await
        .expect("encrypted keygen should succeed");

        let wrong_err = ssh_derive_public_key(
            pair.private_key_pem.clone(),
            Some("wrong-passphrase-xyz".to_string()),
        )
        .await
        .expect_err("wrong passphrase must fail");
        let err_text = wrong_err.to_string();
        assert!(!err_text.contains(secret_phrase));
        assert!(!err_text.contains("wrong-passphrase-xyz"));
        assert!(!err_text.contains("BEGIN OPENSSH PRIVATE KEY"));

        let missing_err = ssh_derive_public_key(pair.private_key_pem.clone(), None)
            .await
            .expect_err("missing passphrase must fail");
        assert!(!missing_err
            .to_string()
            .contains("BEGIN OPENSSH PRIVATE KEY"));

        let derived = ssh_derive_public_key(pair.private_key_pem, Some(secret_phrase.to_string()))
            .await
            .expect("correct passphrase should decrypt and derive");
        assert_eq!(derived.public_key_openssh, pair.public_key_openssh);
        assert_eq!(derived.fingerprint_sha256, pair.fingerprint_sha256);
        assert_eq!(derived.comment, "alice@pagashell");
    }

    #[tokio::test]
    async fn derive_public_key_supports_ppk_and_enforces_size_limit() {
        const PPK: &str = "PuTTY-User-Key-File-3: ssh-ed25519\n\
Encryption: none\n\
Comment: user@example.com\n\
Public-Lines: 2\n\
AAAAC3NzaC1lZDI1NTE5AAAAILM+rvN+ot98qgEN796jTiQfZfG1KaT0PtFDJ/XF\n\
Sqti\n\
Private-Lines: 1\n\
AAAAILYGwiLRDBba4WxwpNRRc0cuxhfgXGVpINJuVsCPtZHt\n\
Private-MAC: 94140d0344fad6aa1bf7b71e9c93db11ccac8a232f8a51e11c024869d608c82d\n";

        let info = ssh_derive_public_key(PPK.to_string(), None)
            .await
            .expect("PPK key should derive public key");
        assert_eq!(info.algorithm, "Ed25519");
        assert_eq!(info.comment, "user@example.com");
        assert!(info.public_key_openssh.starts_with(
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILM+rvN+ot98qgEN796jTiQfZfG1KaT0PtFDJ/XFSqti"
        ));
        assert!(info.fingerprint_sha256.starts_with("SHA256:"));

        let oversized = ssh_derive_public_key("x".repeat(1024 * 1024 + 1), None)
            .await
            .expect_err("oversized private key must fail");
        assert!(oversized.to_string().contains("1 MiB"));
    }

    #[tokio::test]
    async fn generate_rejects_unknown_algorithm_and_bad_comments() {
        assert!(ssh_generate_key_pair("dsa".into(), "".into(), None)
            .await
            .is_err());
        assert!(
            ssh_generate_key_pair("ed25519".into(), "bad\nline".into(), None)
                .await
                .is_err()
        );
        assert!(
            ssh_generate_key_pair("ed25519".into(), "bad\rline".into(), None)
                .await
                .is_err()
        );
        assert!(
            ssh_generate_key_pair("ed25519".into(), "bad\0null".into(), None)
                .await
                .is_err()
        );
        assert!(
            ssh_generate_key_pair("ed25519".into(), "a".repeat(257), None)
                .await
                .is_err()
        );
    }

    #[test]
    fn validate_public_key_rejects_invalid_multiline_and_oversized() {
        let valid_pub = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILM+rvN+ot98qgEN796jTiQfZfG1KaT0PtFDJ/XFSqti user@example.com";
        let validated = validate_single_line_public_key(valid_pub).expect("valid pubkey");
        assert_eq!(validated.key_type, "ssh-ed25519");
        assert_eq!(
            validated.key_body,
            "AAAAC3NzaC1lZDI1NTE5AAAAILM+rvN+ot98qgEN796jTiQfZfG1KaT0PtFDJ/XFSqti"
        );

        assert!(validate_single_line_public_key("").is_err());
        assert!(validate_single_line_public_key("not-a-key").is_err());
        assert!(validate_single_line_public_key(&format!("{valid_pub}\n")).is_err());
        assert!(validate_single_line_public_key(&format!("{valid_pub}\r\n")).is_err());
        assert!(validate_single_line_public_key(&format!("{valid_pub}\n{valid_pub}")).is_err());
        assert!(validate_single_line_public_key(&format!("{valid_pub}\0")).is_err());
        assert!(validate_single_line_public_key(&"A".repeat(MAX_PUBLIC_KEY_BYTES + 1)).is_err());
    }

    #[test]
    fn validate_remote_file_name_enforces_strict_allowlist() {
        assert_eq!(
            validate_remote_file_name(KeyGenAlgorithm::Ed25519, None).unwrap(),
            "id_ed25519"
        );
        assert_eq!(
            validate_remote_file_name(KeyGenAlgorithm::Ed25519, Some("".into())).unwrap(),
            "id_ed25519"
        );
        assert_eq!(
            validate_remote_file_name(KeyGenAlgorithm::Ed25519, Some("deploy_key.pub".into()))
                .unwrap(),
            "deploy_key"
        );
        assert_eq!(
            validate_remote_file_name(KeyGenAlgorithm::Rsa4096, Some("prod-web.01".into()))
                .unwrap(),
            "prod-web.01"
        );

        for bad in [
            "../evil",
            "a/b",
            "a\\b",
            ".hidden",
            "-flag",
            "has space",
            "bad;id",
            "bad$HOME",
            "foo..bar",
            "bad\nname",
            "authorized_keys",
            "known_hosts",
            "config",
            ".pub",
            &"a".repeat(65),
        ] {
            assert!(
                validate_remote_file_name(KeyGenAlgorithm::Ed25519, Some(bad.into())).is_err(),
                "expected filename {bad:?} to be rejected"
            );
        }
    }

    #[cfg(unix)]
    mod unix_shell_tests {
        use std::fs;
        use std::os::unix::fs::PermissionsExt;
        use std::path::Path;
        use std::process::Command;

        use super::*;

        fn run_local_sh(home: &Path, command: &str) -> KeyOpsExecOutput {
            let output = Command::new("/bin/sh")
                .arg("-c")
                .arg(command)
                .env("HOME", home)
                .output()
                .expect("spawn /bin/sh");
            KeyOpsExecOutput {
                stdout: output.stdout,
                stderr: output.stderr,
                exit_code: output.status.code().unwrap_or(1) as u32,
            }
        }

        #[tokio::test]
        async fn deploy_script_creates_ssh_dir_dedups_and_preserves_trailing_newline() {
            let home = tempfile::tempdir().unwrap();
            let key1 = ssh_generate_key_pair(
                "ed25519".into(),
                "comment with 'quotes' $(echo nope) `id` $HOME".into(),
                None,
            )
            .await
            .unwrap();
            let key2 = ssh_generate_key_pair("ed25519".into(), "second@host".into(), None)
                .await
                .unwrap();

            // 1. Fresh $HOME without ~/.ssh -> deploys and sets 700 / 600 permissions.
            let v1 = validate_single_line_public_key(&key1.public_key_openssh).unwrap();
            let out1 = run_local_sh(home.path(), &build_deploy_command(&v1));
            assert_eq!(parse_deploy_output(&out1).unwrap(), "deployed");

            let ssh_dir = home.path().join(".ssh");
            let auth_keys = ssh_dir.join("authorized_keys");
            assert_eq!(
                fs::metadata(&ssh_dir).unwrap().permissions().mode() & 0o777,
                0o700
            );
            assert_eq!(
                fs::metadata(&auth_keys).unwrap().permissions().mode() & 0o777,
                0o600
            );
            let content1 = fs::read_to_string(&auth_keys).unwrap();
            assert_eq!(content1, format!("{}\n", v1.canonical_line));

            // 2. Deploying same key with different comment -> already_present (no duplicate line),
            // and tightens loose permissions (0644 -> 0600).
            fs::set_permissions(&auth_keys, fs::Permissions::from_mode(0o644)).unwrap();
            let key1_renamed = format!("{} {} different-comment", v1.key_type, v1.key_body);
            let v1_renamed = validate_single_line_public_key(&key1_renamed).unwrap();
            let out2 = run_local_sh(home.path(), &build_deploy_command(&v1_renamed));
            assert_eq!(parse_deploy_output(&out2).unwrap(), "already_present");
            assert_eq!(fs::read_to_string(&auth_keys).unwrap(), content1);
            assert_eq!(
                fs::metadata(&auth_keys).unwrap().permissions().mode() & 0o777,
                0o600
            );

            // 2b. CRLF and TAB-separated existing line deduplicates cleanly.
            fs::write(
                &auth_keys,
                format!("{}\t{}\tlegacy\r\n", v1.key_type, v1.key_body),
            )
            .unwrap();
            let out_crlf = run_local_sh(home.path(), &build_deploy_command(&v1));
            assert_eq!(parse_deploy_output(&out_crlf).unwrap(), "already_present");

            // 3. Existing file WITHOUT trailing newline + leading options with quoted spaces.
            let v2 = validate_single_line_public_key(&key2.public_key_openssh).unwrap();
            let opts_line = format!(
                "from=\"*.example.com\",command=\"/bin/echo \\\"hi there\\\"\",restrict {} {} opt-comment",
                v2.key_type, v2.key_body
            );
            fs::write(&auth_keys, format!("# comment\n{opts_line}")).unwrap();

            // Deploying key2 must detect it despite options token AND missing trailing newline!
            let out3 = run_local_sh(home.path(), &build_deploy_command(&v2));
            assert_eq!(parse_deploy_output(&out3).unwrap(), "already_present");

            // Deploying key1 now must insert a newline before appending so previous line isn't corrupted!
            let out4 = run_local_sh(home.path(), &build_deploy_command(&v1));
            assert_eq!(parse_deploy_output(&out4).unwrap(), "deployed");
            let final_content = fs::read_to_string(&auth_keys).unwrap();
            let lines: Vec<&str> = final_content.lines().collect();
            assert_eq!(lines.len(), 3);
            assert_eq!(lines[0], "# comment");
            assert_eq!(lines[1], opts_line);
            assert_eq!(lines[2], v1.canonical_line);
            assert!(final_content.ends_with('\n'));

            // 4. Key mentioned only inside a command="..." option for a DIFFERENT key is NOT treated as present.
            let key3 = ssh_generate_key_pair("ed25519".into(), "third@host".into(), None)
                .await
                .unwrap();
            let v3 = validate_single_line_public_key(&key3.public_key_openssh).unwrap();
            fs::write(
                &auth_keys,
                format!(
                    "command=\"echo {} {}\" {} {} decoy\n",
                    v3.key_type, v3.key_body, v1.key_type, v1.key_body
                ),
            )
            .unwrap();
            let out5 = run_local_sh(home.path(), &build_deploy_command(&v3));
            assert_eq!(parse_deploy_output(&out5).unwrap(), "deployed");

            // 5. Empty $HOME fails cleanly with Chinese error.
            let empty_home_out = Command::new("/bin/sh")
                .arg("-c")
                .arg(build_deploy_command(&v1))
                .env("HOME", "")
                .output()
                .expect("spawn /bin/sh");
            let empty_home_err = parse_deploy_output(&KeyOpsExecOutput {
                stdout: empty_home_out.stdout,
                stderr: empty_home_out.stderr,
                exit_code: empty_home_out.status.code().unwrap_or(1) as u32,
            })
            .unwrap_err();
            assert!(empty_home_err.to_string().contains("主目录"));
        }

        #[tokio::test]
        async fn list_remote_public_keys_ignores_private_keys_and_malformed_pubs() {
            let home = tempfile::tempdir().unwrap();
            // No ~/.ssh yet -> empty list.
            let empty_out = run_local_sh(home.path(), &build_list_command());
            assert!(parse_list_output(&empty_out).unwrap().is_empty());

            let ssh_dir = home.path().join(".ssh");
            fs::create_dir_all(&ssh_dir).unwrap();

            let key1 = ssh_generate_key_pair("ed25519".into(), "server-a@prod".into(), None)
                .await
                .unwrap();
            let key2 = ssh_generate_key_pair("ecdsa_p256".into(), "backup@prod".into(), None)
                .await
                .unwrap();

            // Write private key (must NEVER be read/returned) + valid .pub files + malformed + misnamed private key.
            fs::write(ssh_dir.join("id_ed25519"), &key1.private_key_pem).unwrap();
            fs::write(
                ssh_dir.join("id_ed25519.pub"),
                format!("{}\n", key1.public_key_openssh),
            )
            .unwrap();
            fs::write(
                ssh_dir.join("id_ecdsa.pub"),
                format!("{}\n", key2.public_key_openssh),
            )
            .unwrap();
            fs::write(ssh_dir.join("broken.pub"), "not a valid openssh key\n").unwrap();
            fs::write(ssh_dir.join("empty.pub"), "").unwrap();
            fs::write(
                ssh_dir.join("accidental_private.pub"),
                &key1.private_key_pem,
            )
            .unwrap();
            fs::write(
                ssh_dir.join("oversized.pub"),
                format!("ssh-ed25519 {} {}\n", "A".repeat(40000), "too-big"),
            )
            .unwrap();
            std::os::unix::fs::symlink(
                ssh_dir.join("id_ed25519"),
                ssh_dir.join("symlink_to_private.pub"),
            )
            .unwrap();

            let out = run_local_sh(home.path(), &build_list_command());
            let raw_stdout = String::from_utf8_lossy(&out.stdout);
            assert!(!raw_stdout.contains("BEGIN OPENSSH PRIVATE KEY"));

            let entries = parse_list_output(&out).unwrap();
            assert_eq!(entries.len(), 2);
            assert_eq!(entries[0].file_name, "id_ecdsa.pub");
            assert_eq!(entries[0].algorithm, "ECDSA P-256");
            assert_eq!(entries[0].fingerprint_sha256, key2.fingerprint_sha256);
            assert_eq!(entries[1].file_name, "id_ed25519.pub");
            assert_eq!(entries[1].algorithm, "Ed25519");
            assert_eq!(entries[1].fingerprint_sha256, key1.fingerprint_sha256);
            assert_eq!(entries[1].comment, "server-a@prod");
        }

        #[test]
        fn remote_keygen_script_generates_key_refuses_overwrite_and_never_emits_private_key() {
            if Command::new("ssh-keygen").arg("-V").output().is_err()
                && Command::new("which")
                    .arg("ssh-keygen")
                    .output()
                    .map(|o| !o.status.success())
                    .unwrap_or(true)
            {
                return;
            }
            let home = tempfile::tempdir().unwrap();
            let comment = "srv-a 'safe' $(nope) `id`";
            let cmd = build_remote_keygen_command(KeyGenAlgorithm::Ed25519, "id_ed25519", comment);
            let out = run_local_sh(home.path(), &cmd);
            let raw_stdout = String::from_utf8_lossy(&out.stdout);
            assert!(!raw_stdout.contains("PRIVATE KEY"));

            let entry = parse_remote_keygen_output("id_ed25519", &out).unwrap();
            assert_eq!(entry.file_name, "id_ed25519.pub");
            assert_eq!(entry.algorithm, "Ed25519");
            assert!(entry.fingerprint_sha256.starts_with("SHA256:"));
            assert_eq!(entry.comment, comment);
            assert!(entry.public_key_openssh.starts_with("ssh-ed25519 "));

            let priv_path = home.path().join(".ssh/id_ed25519");
            let pub_path = home.path().join(".ssh/id_ed25519.pub");
            assert!(priv_path.is_file());
            assert!(pub_path.is_file());
            assert_eq!(
                fs::metadata(&priv_path).unwrap().permissions().mode() & 0o777,
                0o600
            );

            // Second attempt with same filename MUST refuse to overwrite!
            let original_priv = fs::read_to_string(&priv_path).unwrap();
            let out2 = run_local_sh(home.path(), &cmd);
            let err = parse_remote_keygen_output("id_ed25519", &out2).unwrap_err();
            assert!(err.to_string().contains("已存在同名密钥文件"));
            assert_eq!(fs::read_to_string(&priv_path).unwrap(), original_priv);

            // Also test algorithm with explicit bit size (-b 256) and refusal when only .pub exists.
            let ecdsa_cmd =
                build_remote_keygen_command(KeyGenAlgorithm::EcdsaP256, "id_ecdsa", "ecdsa-test");
            let ecdsa_out = run_local_sh(home.path(), &ecdsa_cmd);
            let ecdsa_entry = parse_remote_keygen_output("id_ecdsa", &ecdsa_out).unwrap();
            assert_eq!(ecdsa_entry.file_name, "id_ecdsa.pub");
            assert_eq!(ecdsa_entry.algorithm, "ECDSA P-256");

            fs::write(home.path().join(".ssh/pub_only.pub"), "existing\n").unwrap();
            let pub_only_cmd =
                build_remote_keygen_command(KeyGenAlgorithm::Ed25519, "pub_only", "c");
            let pub_only_out = run_local_sh(home.path(), &pub_only_cmd);
            let pub_only_err = parse_remote_keygen_output("pub_only", &pub_only_out).unwrap_err();
            assert!(pub_only_err.to_string().contains("已存在同名密钥文件"));

            // Missing ssh-keygen on PATH reports clear error.
            let missing_out = Command::new("/bin/sh")
                .arg("-c")
                .arg(&cmd)
                .env("HOME", home.path())
                .env("PATH", "/nonexistent-bin")
                .output()
                .expect("spawn /bin/sh");
            let missing_err = parse_remote_keygen_output(
                "id_ed25519",
                &KeyOpsExecOutput {
                    stdout: missing_out.stdout,
                    stderr: missing_out.stderr,
                    exit_code: missing_out.status.code().unwrap_or(1) as u32,
                },
            )
            .unwrap_err();
            assert!(missing_err.to_string().contains("ssh-keygen"));
        }
    }
}
