use base64::{Engine, engine::general_purpose::STANDARD};
use pgwire::api::auth::sasl::scram::{gen_salted_password, random_nonce};
use pgwire::error::{PgWireError, PgWireResult};
use ring::{
    digest, hmac,
    rand::{SecureRandom, SystemRandom},
};
use subtle::ConstantTimeEq;

use crate::{Emit, error};

const ITERATIONS: usize = 4096;

fn invalid() -> PgWireError {
    error("FATAL", "28P01", "password authentication failed")
}

fn signature(key: &[u8], message: &[u8]) -> hmac::Tag {
    hmac::sign(&hmac::Key::new(hmac::HMAC_SHA256, key), message)
}

pub(crate) struct Exchange {
    first: String,
    challenge: String,
    channel_binding: &'static str,
    nonce: String,
    stored_key: Vec<u8>,
    server_key: Vec<u8>,
}

impl Exchange {
    pub(crate) fn start(first: &[u8], verifier: &str) -> PgWireResult<(String, Self)> {
        let first = std::str::from_utf8(first).map_err(|_| invalid())?;
        let (channel_binding, first) = if let Some(bare) = first.strip_prefix("n,,") {
            ("biws", bare)
        } else if let Some(bare) = first.strip_prefix("y,,") {
            ("eSws", bare)
        } else {
            return Err(invalid());
        };
        let fields: Vec<_> = first.split(',').collect();
        if fields.len() != 2 || !fields[0].starts_with("n=") {
            return Err(invalid());
        }
        let client_nonce = fields[1]
            .strip_prefix("r=")
            .filter(|s| {
                !s.is_empty() && s.len() <= 512 && s.bytes().all(|b| (0x21..=0x7e).contains(&b))
            })
            .ok_or_else(invalid)?;
        let fields: Vec<_> = verifier.split(':').collect();
        if fields.len() != 3 {
            return Err(invalid());
        }
        let stored_key = STANDARD.decode(fields[1]).map_err(|_| invalid())?;
        let server_key = STANDARD.decode(fields[2]).map_err(|_| invalid())?;
        if stored_key.len() != 32 || server_key.len() != 32 {
            return Err(invalid());
        }
        let nonce = format!("{client_nonce}{}", random_nonce());
        let challenge = format!("r={nonce},s={},i={ITERATIONS}", fields[0]);
        Ok((
            challenge.clone(),
            Self {
                first: first.to_owned(),
                challenge,
                nonce,
                channel_binding,
                stored_key,
                server_key,
            },
        ))
    }

    pub(crate) fn finish(self, final_message: &[u8]) -> PgWireResult<String> {
        let final_message = std::str::from_utf8(final_message).map_err(|_| invalid())?;
        let (bare, proof) = final_message.rsplit_once(",p=").ok_or_else(invalid)?;
        if bare != format!("c={},r={}", self.channel_binding, self.nonce) {
            return Err(invalid());
        }
        let proof = STANDARD.decode(proof).map_err(|_| invalid())?;
        if proof.len() != 32 {
            return Err(invalid());
        }
        let message = format!("{},{},{bare}", self.first, self.challenge);
        let signature_tag = signature(&self.stored_key, message.as_bytes());
        let client_key: Vec<_> = proof
            .iter()
            .zip(signature_tag.as_ref())
            .map(|(a, b)| a ^ b)
            .collect();
        let calculated_key = digest::digest(&digest::SHA256, &client_key);
        if calculated_key.as_ref().ct_eq(&self.stored_key).unwrap_u8() != 1 {
            return Err(invalid());
        }
        Ok(format!(
            "v={}",
            STANDARD.encode(signature(&self.server_key, message.as_bytes()))
        ))
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn polly_pgwire_password_verifier(
    bytes: *const u8,
    len: u64,
    out: *mut std::ffi::c_void,
    emit: Emit,
) -> i32 {
    let input = unsafe { std::slice::from_raw_parts(bytes, len as usize) };
    let Ok(password) = std::str::from_utf8(input) else {
        return 1;
    };
    let mut salt = [0u8; 16];
    if SystemRandom::new().fill(&mut salt).is_err() {
        return 1;
    }
    let salted = gen_salted_password(password, &salt, ITERATIONS);
    let client = signature(&salted, b"Client Key");
    let stored = digest::digest(&digest::SHA256, client.as_ref());
    let server = signature(&salted, b"Server Key");
    let verifier = format!(
        "{}:{}:{}",
        STANDARD.encode(salt),
        STANDARD.encode(stored),
        STANDARD.encode(server)
    );
    emit(out, verifier.as_ptr(), verifier.len() as u64);
    0
}
