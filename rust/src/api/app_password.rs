//! The verifier lives only in the OS secure store. Never report the input or PHC string.
use anyhow::{anyhow, ensure, Result};
use argon2::{Algorithm, Argon2, Params, PasswordHash, PasswordHasher, PasswordVerifier, Version};
use ring::rand::{SecureRandom, SystemRandom};
use zeroize::Zeroizing;

const INVALID: &str = "主密码校验数据不可用";

fn hasher() -> Argon2<'static> {
    // RFC 9106, second recommended profile.
    let params = Params::new(65536, 3, 4, Some(32)).expect("fixed Argon2 parameters");
    Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
}

pub fn create_app_password(password: String) -> Result<String> {
    let password = Zeroizing::new(password);
    let mut salt = [0u8; 16];
    SystemRandom::new()
        .fill(&mut salt)
        .map_err(|_| anyhow!(INVALID))?;
    hasher()
        .hash_password_with_salt(password.as_bytes(), &salt)
        .map(|hash| hash.to_string())
        .map_err(|_| anyhow!(INVALID))
}

pub fn verify_app_password(password: String, verifier: String) -> Result<bool> {
    let password = Zeroizing::new(password);
    ensure!(verifier.len() <= 128, INVALID);
    let hash = PasswordHash::new(&verifier).map_err(|_| anyhow!(INVALID))?;
    // Do not let an edited record select the work factor or algorithm.
    ensure!(
        hash.algorithm.as_str() == "argon2id"
            && hash.version == Some(19)
            && hash.params.as_str() == "m=65536,t=3,p=4"
            && hash.hash.is_some_and(|h| h.len() == 32)
            && hash.salt.is_some(),
        INVALID
    );
    match hasher().verify_password(password.as_bytes(), &hash) {
        Ok(()) => Ok(true),
        Err(argon2::password_hash::Error::PasswordInvalid) => Ok(false),
        Err(_) => Err(anyhow!(INVALID)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_verifier_created_by_argon2_0_5() {
        // Synthetic fixture from the previous implementation, with a fixed test salt.
        let verifier = concat!(
            "$argon2id$v=19$m=65536,t=3,p=4$Zml4ZWQtdGVzdC1zYWx0IQ",
            "$o/WCZGFzual66Fwa/5mAbNxLxvN3/DQ9c5XLMquMpuc"
        );
        assert!(verify_app_password("legacy-test-input".into(), verifier.into()).unwrap());
    }

    #[test]
    fn salted_password_and_fixed_parameters() {
        let password = " 中文 password ".to_string();
        let hash = create_app_password(password.clone()).unwrap();
        assert_ne!(hash, create_app_password(password.clone()).unwrap());
        assert!(verify_app_password(password.clone(), hash.clone()).unwrap());
        assert!(!verify_app_password(password.trim().into(), hash.clone()).unwrap());
        assert!(verify_app_password(password, hash.replace("65536", "99999999")).is_err());
    }
}
