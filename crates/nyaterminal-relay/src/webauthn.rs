use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use ciborium::Value as CborValue;
use ed25519_dalek::{Signature as EdSig, VerifyingKey as EdPub};
use p256::ecdsa::signature::Verifier as _;
use p256::ecdsa::{Signature as P256Sig, VerifyingKey as P256Pub};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use url::Url;

const MAX_CREDENTIAL_ID_BYTES: usize = 1023;

#[derive(Debug, Clone)]
pub struct VerifiedRegistration {
    pub credential_id: String,
    pub alg: i64,
    pub public_key_bytes: Vec<u8>,
    pub sign_count: u32,
}

#[derive(Deserialize)]
struct ClientData {
    #[serde(rename = "type")]
    kind: String,
    challenge: String,
    origin: String,
    #[serde(rename = "crossOrigin", default)]
    cross_origin: Option<bool>,
}

/// Normalizes an HTTP(S) origin string (`scheme://host[:non-default-port]`), rejecting
/// credentials, paths/queries/fragments, and non-HTTPS remote origins.
pub fn normalize_webauthn_origin(raw: &str) -> Result<(String, String), String> {
    let trimmed = raw.trim();
    let parsed = Url::parse(trimmed).map_err(|e| format!("invalid origin '{raw}': {e}"))?;
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err(format!("origin must not contain userinfo: {raw}"));
    }
    if parsed.path() != "/" && !parsed.path().is_empty() {
        return Err(format!("origin must not contain a path: {raw}"));
    }
    if parsed.query().is_some() || parsed.fragment().is_some() {
        return Err(format!("origin must not contain query or fragment: {raw}"));
    }
    let scheme = parsed.scheme();
    if scheme != "https" && scheme != "http" {
        return Err(format!("unsupported origin scheme: {scheme}"));
    }
    let host_raw = parsed
        .host_str()
        .ok_or_else(|| format!("origin missing host: {raw}"))?;
    let host = host_raw
        .trim_start_matches('[')
        .trim_end_matches(']')
        .to_ascii_lowercase();
    if scheme == "http" && !matches!(host.as_str(), "localhost" | "127.0.0.1" | "::1") {
        return Err(format!("non-HTTPS origin rejected for '{host}'"));
    }
    Ok((parsed.origin().ascii_serialization(), host))
}

fn check_client_data(
    client_data_b64: &str,
    expected_type: &str,
    expected_challenge: &str,
    expected_rp_id: &str,
    expected_origin: &str,
) -> Result<Vec<u8>, String> {
    let raw = URL_SAFE_NO_PAD
        .decode(client_data_b64)
        .map_err(|e| format!("invalid clientDataJSON b64: {e}"))?;
    let cd: ClientData =
        serde_json::from_slice(&raw).map_err(|e| format!("invalid clientDataJSON: {e}"))?;
    if cd.kind != expected_type {
        return Err(format!("unexpected clientData type: {}", cd.kind));
    }
    if cd.challenge != expected_challenge {
        return Err("challenge mismatch".into());
    }
    if cd.cross_origin == Some(true) {
        return Err("crossOrigin WebAuthn requests are not permitted".into());
    }

    let (actual_origin, actual_host) = normalize_webauthn_origin(&cd.origin)?;
    let (exp_origin, _) = normalize_webauthn_origin(expected_origin)?;
    if actual_origin != exp_origin {
        return Err(format!(
            "origin mismatch: got '{actual_origin}', expected '{exp_origin}'"
        ));
    }
    let rp_lc = expected_rp_id.to_ascii_lowercase();
    if actual_host != rp_lc && !actual_host.ends_with(&format!(".{rp_lc}")) {
        return Err(format!(
            "origin host '{actual_host}' does not match rp_id '{rp_lc}'"
        ));
    }
    Ok(raw)
}

fn check_rp_id_hash(
    auth_data: &[u8],
    expected_rp_id: &str,
    require_uv: bool,
) -> Result<(u8, u32), String> {
    if auth_data.len() < 37 {
        return Err("authenticatorData too short".into());
    }
    let rp_lc = expected_rp_id.to_ascii_lowercase();
    let expected_hash = Sha256::digest(rp_lc.as_bytes());
    if auth_data[..32] != expected_hash[..] {
        return Err("rpIdHash mismatch".into());
    }
    let flags = auth_data[32];
    if (flags & 0x01) == 0 {
        return Err("user present (UP) flag not set".into());
    }
    if require_uv && (flags & 0x04) == 0 {
        return Err("user verification (UV) flag not set".into());
    }
    let sign_count = u32::from_be_bytes(
        auth_data[33..37]
            .try_into()
            .map_err(|_| "signCount slice".to_string())?,
    );
    Ok((flags, sign_count))
}

/// Verifies a WebAuthn Passkey registration response (supports ES256 / P-256 and EdDSA / Ed25519).
#[allow(clippy::too_many_arguments)]
pub fn verify_registration(
    credential_id: &str,
    client_data_b64: &str,
    attestation_obj_b64: &str,
    expected_challenge: &str,
    expected_rp_id: &str,
    expected_origin: &str,
    require_uv: bool,
) -> Result<VerifiedRegistration, String> {
    let _client_data_raw = check_client_data(
        client_data_b64,
        "webauthn.create",
        expected_challenge,
        expected_rp_id,
        expected_origin,
    )?;

    let att_bytes = URL_SAFE_NO_PAD
        .decode(attestation_obj_b64)
        .map_err(|e| format!("invalid attestationObject b64: {e}"))?;
    let att_val: CborValue = ciborium::from_reader(att_bytes.as_slice())
        .map_err(|e| format!("invalid attestationObject CBOR: {e}"))?;

    let auth_data = cbor_map_get_bytes_unique(&att_val, "authData")?;

    let (flags, sign_count) = check_rp_id_hash(&auth_data, expected_rp_id, require_uv)?;
    if (flags & 0x40) == 0 {
        return Err("attested credential data (AT) flag not set".into());
    }
    if auth_data.len() < 55 {
        return Err("attested credential data truncated".into());
    }
    let cred_id_len = u16::from_be_bytes([auth_data[53], auth_data[54]]) as usize;
    if !(1..=MAX_CREDENTIAL_ID_BYTES).contains(&cred_id_len) {
        return Err(format!("invalid credential ID length: {cred_id_len}"));
    }
    let cose_offset = 55usize
        .checked_add(cred_id_len)
        .ok_or_else(|| "credential ID length overflow".to_string())?;
    if auth_data.len() <= cose_offset {
        return Err("missing COSE public key in authData".into());
    }

    let raw_cred_id = URL_SAFE_NO_PAD.encode(&auth_data[55..cose_offset]);
    if raw_cred_id != credential_id {
        return Err("credential ID mismatch".into());
    }

    let mut cose_slice = &auth_data[cose_offset..];
    let cose_val: CborValue = ciborium::from_reader(&mut cose_slice)
        .map_err(|e| format!("invalid COSE public key CBOR: {e}"))?;
    if (flags & 0x80) == 0 && !cose_slice.is_empty() {
        return Err("unexpected trailing bytes after COSE public key".into());
    }

    let (alg, pub_bytes) = parse_cose_key(&cose_val)?;
    Ok(VerifiedRegistration {
        credential_id: raw_cred_id,
        alg,
        public_key_bytes: pub_bytes,
        sign_count,
    })
}

/// Verifies a WebAuthn Passkey login assertion against stored COSE public key bytes.
#[allow(clippy::too_many_arguments)]
pub fn verify_assertion(
    client_data_b64: &str,
    auth_data_b64: &str,
    signature_b64: &str,
    expected_challenge: &str,
    expected_rp_id: &str,
    expected_origin: &str,
    require_uv: bool,
    stored_alg: i64,
    stored_pubkey: &[u8],
    stored_sign_count: u32,
) -> Result<u32, String> {
    let client_data_raw = check_client_data(
        client_data_b64,
        "webauthn.get",
        expected_challenge,
        expected_rp_id,
        expected_origin,
    )?;
    let auth_data = URL_SAFE_NO_PAD
        .decode(auth_data_b64)
        .map_err(|e| format!("invalid authenticatorData b64: {e}"))?;
    let sig_bytes = URL_SAFE_NO_PAD
        .decode(signature_b64)
        .map_err(|e| format!("invalid signature b64: {e}"))?;

    let (_flags, sign_count) = check_rp_id_hash(&auth_data, expected_rp_id, require_uv)?;
    if (stored_sign_count > 0 || sign_count > 0) && sign_count <= stored_sign_count {
        return Err("passkey signCount rollback detected".into());
    }

    let client_data_hash = Sha256::digest(&client_data_raw);
    let mut signed_msg = Vec::with_capacity(auth_data.len() + 32);
    signed_msg.extend_from_slice(&auth_data);
    signed_msg.extend_from_slice(&client_data_hash);

    match stored_alg {
        -7 => {
            // ES256 (NIST P-256, DER-encoded ECDSA signature)
            let vk = P256Pub::from_sec1_bytes(stored_pubkey)
                .map_err(|e| format!("invalid stored P-256 key: {e}"))?;
            let sig = P256Sig::from_der(&sig_bytes)
                .map_err(|e| format!("invalid DER ECDSA signature: {e}"))?;
            vk.verify(&signed_msg, &sig)
                .map_err(|_| "ES256 signature verification failed".to_string())?;
        }
        -8 => {
            // EdDSA (Ed25519) with strict verification against small-order/malleable signatures
            let arr: [u8; 32] = stored_pubkey
                .try_into()
                .map_err(|_| "invalid stored Ed25519 key length".to_string())?;
            let vk =
                EdPub::from_bytes(&arr).map_err(|e| format!("invalid stored Ed25519 key: {e}"))?;
            let sig_arr: [u8; 64] = sig_bytes
                .try_into()
                .map_err(|_| "invalid Ed25519 signature length".to_string())?;
            let sig = EdSig::from_bytes(&sig_arr);
            vk.verify_strict(&signed_msg, &sig)
                .map_err(|_| "Ed25519 signature verification failed".to_string())?;
        }
        other => return Err(format!("unsupported COSE algorithm: {other}")),
    }

    Ok(sign_count)
}

fn cbor_map_get_bytes_unique(val: &CborValue, key: &str) -> Result<Vec<u8>, String> {
    let CborValue::Map(entries) = val else {
        return Err("attestationObject is not a CBOR map".into());
    };
    let mut seen_text = HashSet::new();
    let mut found: Option<Vec<u8>> = None;
    for (k, v) in entries {
        if let CborValue::Text(s) = k {
            if !seen_text.insert(s.as_str()) {
                return Err(format!("duplicate CBOR map key '{s}'"));
            }
            if s == key {
                if let CborValue::Bytes(b) = v {
                    found = Some(b.clone());
                } else {
                    return Err(format!("CBOR key '{key}' is not a byte string"));
                }
            }
        }
    }
    found.ok_or_else(|| format!("missing {key} in attestationObject"))
}

fn ensure_unique_int_keys(entries: &[(CborValue, CborValue)]) -> Result<(), String> {
    let mut seen = HashSet::new();
    for (k, _) in entries {
        if let CborValue::Integer(ki) = k {
            let v = i128::from(*ki);
            if !seen.insert(v) {
                return Err(format!("duplicate COSE CBOR integer key {v}"));
            }
        }
    }
    Ok(())
}

fn cbor_map_get_int(entries: &[(CborValue, CborValue)], key: i128) -> Option<i128> {
    for (k, v) in entries {
        if let CborValue::Integer(ki) = k
            && i128::from(*ki) == key
            && let CborValue::Integer(vi) = v
        {
            return Some(i128::from(*vi));
        }
    }
    None
}

fn cbor_map_get_int_bytes(entries: &[(CborValue, CborValue)], key: i128) -> Option<Vec<u8>> {
    for (k, v) in entries {
        if let CborValue::Integer(ki) = k
            && i128::from(*ki) == key
            && let CborValue::Bytes(b) = v
        {
            return Some(b.clone());
        }
    }
    None
}

fn parse_cose_key(val: &CborValue) -> Result<(i64, Vec<u8>), String> {
    let CborValue::Map(entries) = val else {
        return Err("COSE key is not a CBOR map".into());
    };
    ensure_unique_int_keys(entries)?;

    let kty = cbor_map_get_int(entries, 1).ok_or("COSE key missing kty")?;
    let alg_raw = cbor_map_get_int(entries, 3).ok_or("COSE key missing alg")?;
    let alg =
        i64::try_from(alg_raw).map_err(|_| "COSE alg integer out of i64 range".to_string())?;

    match (kty, alg) {
        (2, -7) => {
            // EC2 / P-256 (crv = 1)
            let crv = cbor_map_get_int(entries, -1).ok_or("COSE EC2 missing crv")?;
            if crv != 1 {
                return Err(format!("unsupported EC curve: {crv}"));
            }
            let x = cbor_map_get_int_bytes(entries, -2).ok_or("COSE EC2 missing x")?;
            let y = cbor_map_get_int_bytes(entries, -3).ok_or("COSE EC2 missing y")?;
            if x.len() != 32 || y.len() != 32 {
                return Err("invalid P-256 coordinate length".into());
            }
            let mut sec1 = [0u8; 65];
            sec1[0] = 0x04;
            sec1[1..33].copy_from_slice(&x);
            sec1[33..65].copy_from_slice(&y);
            P256Pub::from_sec1_bytes(&sec1)
                .map_err(|e| format!("invalid P-256 curve point: {e}"))?;
            Ok((-7, sec1.to_vec()))
        }
        (1, -8) => {
            // OKP / Ed25519 (crv = 6)
            let crv = cbor_map_get_int(entries, -1).ok_or("COSE OKP missing crv")?;
            if crv != 6 {
                return Err(format!("unsupported OKP curve: {crv}"));
            }
            let x = cbor_map_get_int_bytes(entries, -2).ok_or("COSE OKP missing x")?;
            let arr: [u8; 32] = x
                .clone()
                .try_into()
                .map_err(|_| "invalid Ed25519 key length".to_string())?;
            EdPub::from_bytes(&arr).map_err(|e| format!("invalid Ed25519 public key: {e}"))?;
            Ok((-8, x))
        }
        _ => Err(format!(
            "unsupported Passkey key type (kty={kty}, alg={alg}); use ES256 or EdDSA"
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ed25519_dalek::{Signer as _, SigningKey as EdSigningKey};
    use p256::ecdsa::SigningKey;
    use rand::RngCore;
    use rand::rngs::OsRng;

    fn build_attestation(
        rp_id: &str,
        flags: u8,
        sign_count: u32,
        cred_raw: &[u8],
        cose: &CborValue,
    ) -> Vec<u8> {
        let mut cose_bytes = Vec::new();
        ciborium::into_writer(cose, &mut cose_bytes).unwrap();

        let mut auth_data = Vec::new();
        auth_data.extend_from_slice(&Sha256::digest(rp_id.to_ascii_lowercase().as_bytes()));
        auth_data.push(flags);
        auth_data.extend_from_slice(&sign_count.to_be_bytes());
        auth_data.extend_from_slice(&[0u8; 16]); // AAGUID
        auth_data.extend_from_slice(&(cred_raw.len() as u16).to_be_bytes());
        auth_data.extend_from_slice(cred_raw);
        auth_data.extend_from_slice(&cose_bytes);

        let att_obj = CborValue::Map(vec![
            (
                CborValue::Text("fmt".into()),
                CborValue::Text("none".into()),
            ),
            (
                CborValue::Text("authData".into()),
                CborValue::Bytes(auth_data),
            ),
        ]);
        let mut att_bytes = Vec::new();
        ciborium::into_writer(&att_obj, &mut att_bytes).unwrap();
        att_bytes
    }

    #[test]
    fn webauthn_es256_register_login_and_negative_checks() {
        let sk = loop {
            let mut sk_bytes = [0u8; 32];
            OsRng.fill_bytes(&mut sk_bytes);
            if let Ok(sk) = SigningKey::from_slice(&sk_bytes) {
                break sk;
            }
        };
        let vk = sk.verifying_key();
        let point = vk.to_sec1_point(false);
        let cose = CborValue::Map(vec![
            (CborValue::Integer(1.into()), CborValue::Integer(2.into())),
            (
                CborValue::Integer(3.into()),
                CborValue::Integer((-7).into()),
            ),
            (
                CborValue::Integer((-1).into()),
                CborValue::Integer(1.into()),
            ),
            (
                CborValue::Integer((-2).into()),
                CborValue::Bytes(point.x().unwrap().to_vec()),
            ),
            (
                CborValue::Integer((-3).into()),
                CborValue::Bytes(point.y().unwrap().to_vec()),
            ),
        ]);

        let cred_raw = b"test-credential-id-123";
        let cred_b64 = URL_SAFE_NO_PAD.encode(cred_raw);
        let rp_id = "localhost";
        let origin = "https://localhost:8443";
        let challenge = "challenge-abc-123";

        // Missing UV flag (0x41 = UP|AT without UV 0x04) must fail when require_uv=true.
        let att_no_uv = build_attestation(rp_id, 0x41, 1, cred_raw, &cose);
        let reg_cd = serde_json::json!({
            "type": "webauthn.create",
            "challenge": challenge,
            "origin": origin
        })
        .to_string();
        assert!(
            verify_registration(
                &cred_b64,
                &URL_SAFE_NO_PAD.encode(reg_cd.as_bytes()),
                &URL_SAFE_NO_PAD.encode(&att_no_uv),
                challenge,
                rp_id,
                origin,
                true,
            )
            .is_err()
        );

        // With UP|UV|AT (0x45), registration succeeds.
        let att_uv = build_attestation(rp_id, 0x45, 1, cred_raw, &cose);
        let reg = verify_registration(
            &cred_b64,
            &URL_SAFE_NO_PAD.encode(reg_cd.as_bytes()),
            &URL_SAFE_NO_PAD.encode(&att_uv),
            challenge,
            rp_id,
            origin,
            true,
        )
        .unwrap();
        assert_eq!(reg.alg, -7);

        // Wrong port / origin mismatch must fail!
        let bad_origin_cd = serde_json::json!({
            "type": "webauthn.create",
            "challenge": challenge,
            "origin": "https://localhost:9999"
        })
        .to_string();
        assert!(
            verify_registration(
                &cred_b64,
                &URL_SAFE_NO_PAD.encode(bad_origin_cd.as_bytes()),
                &URL_SAFE_NO_PAD.encode(&att_uv),
                challenge,
                rp_id,
                origin,
                true,
            )
            .is_err()
        );

        // crossOrigin: true must be rejected!
        let cross_origin_cd = serde_json::json!({
            "type": "webauthn.create",
            "challenge": challenge,
            "origin": origin,
            "crossOrigin": true
        })
        .to_string();
        assert!(
            verify_registration(
                &cred_b64,
                &URL_SAFE_NO_PAD.encode(cross_origin_cd.as_bytes()),
                &URL_SAFE_NO_PAD.encode(&att_uv),
                challenge,
                rp_id,
                origin,
                true,
            )
            .is_err()
        );

        // Valid login assertion
        let login_challenge = "login-challenge-456";
        let login_cd = serde_json::json!({
            "type": "webauthn.get",
            "challenge": login_challenge,
            "origin": origin
        })
        .to_string();
        let mut login_auth = Vec::new();
        login_auth.extend_from_slice(&Sha256::digest(rp_id.as_bytes()));
        login_auth.push(0x05); // UP + UV
        login_auth.extend_from_slice(&2u32.to_be_bytes());

        let mut msg = Vec::new();
        msg.extend_from_slice(&login_auth);
        msg.extend_from_slice(&Sha256::digest(login_cd.as_bytes()));
        let sig: P256Sig = sk.sign(&msg);
        let der = sig.to_der();

        let new_count = verify_assertion(
            &URL_SAFE_NO_PAD.encode(login_cd.as_bytes()),
            &URL_SAFE_NO_PAD.encode(&login_auth),
            &URL_SAFE_NO_PAD.encode(der.as_bytes()),
            login_challenge,
            rp_id,
            origin,
            true,
            reg.alg,
            &reg.public_key_bytes,
            reg.sign_count,
        )
        .unwrap();
        assert_eq!(new_count, 2);

        // signCount rollback (stored=2, got=2) must fail!
        assert!(
            verify_assertion(
                &URL_SAFE_NO_PAD.encode(login_cd.as_bytes()),
                &URL_SAFE_NO_PAD.encode(&login_auth),
                &URL_SAFE_NO_PAD.encode(der.as_bytes()),
                login_challenge,
                rp_id,
                origin,
                true,
                reg.alg,
                &reg.public_key_bytes,
                2,
            )
            .is_err()
        );
    }

    #[test]
    fn webauthn_eddsa_synced_passkey_and_duplicate_cbor_rejection() {
        let mut seed = [0u8; 32];
        OsRng.fill_bytes(&mut seed);
        let sk = EdSigningKey::from_bytes(&seed);
        let vk = sk.verifying_key();
        let cose = CborValue::Map(vec![
            (CborValue::Integer(1.into()), CborValue::Integer(1.into())),
            (
                CborValue::Integer(3.into()),
                CborValue::Integer((-8).into()),
            ),
            (
                CborValue::Integer((-1).into()),
                CborValue::Integer(6.into()),
            ),
            (
                CborValue::Integer((-2).into()),
                CborValue::Bytes(vk.to_bytes().to_vec()),
            ),
        ]);

        let cred_raw = b"eddsa-cred-001";
        let cred_b64 = URL_SAFE_NO_PAD.encode(cred_raw);
        let rp_id = "Relay.Example.com";
        let origin = "https://relay.example.com";
        let challenge = "ed-challenge";

        let att = build_attestation(rp_id, 0x45, 0, cred_raw, &cose);
        let reg_cd = serde_json::json!({
            "type": "webauthn.create",
            "challenge": challenge,
            "origin": origin
        })
        .to_string();
        let reg = verify_registration(
            &cred_b64,
            &URL_SAFE_NO_PAD.encode(reg_cd.as_bytes()),
            &URL_SAFE_NO_PAD.encode(&att),
            challenge,
            rp_id,
            origin,
            true,
        )
        .unwrap();
        assert_eq!(reg.alg, -8);

        // Synced passkey: stored_sign_count=0 and assertion sign_count=0 MUST succeed.
        let login_cd = serde_json::json!({
            "type": "webauthn.get",
            "challenge": "ed-login",
            "origin": origin
        })
        .to_string();
        let mut login_auth = Vec::new();
        login_auth.extend_from_slice(&Sha256::digest(rp_id.to_ascii_lowercase().as_bytes()));
        login_auth.push(0x05);
        login_auth.extend_from_slice(&0u32.to_be_bytes());
        let mut msg = Vec::new();
        msg.extend_from_slice(&login_auth);
        msg.extend_from_slice(&Sha256::digest(login_cd.as_bytes()));
        let sig = sk.sign(&msg);
        let sc = verify_assertion(
            &URL_SAFE_NO_PAD.encode(login_cd.as_bytes()),
            &URL_SAFE_NO_PAD.encode(&login_auth),
            &URL_SAFE_NO_PAD.encode(sig.to_bytes()),
            "ed-login",
            rp_id,
            origin,
            true,
            reg.alg,
            &reg.public_key_bytes,
            0,
        )
        .unwrap();
        assert_eq!(sc, 0);

        // Duplicate CBOR key in COSE key MUST fail!
        let dup_cose = CborValue::Map(vec![
            (CborValue::Integer(1.into()), CborValue::Integer(1.into())),
            (
                CborValue::Integer(3.into()),
                CborValue::Integer((-8).into()),
            ),
            (
                CborValue::Integer(3.into()),
                CborValue::Integer((-7).into()),
            ),
            (
                CborValue::Integer((-1).into()),
                CborValue::Integer(6.into()),
            ),
            (
                CborValue::Integer((-2).into()),
                CborValue::Bytes(vk.to_bytes().to_vec()),
            ),
        ]);
        assert!(parse_cose_key(&dup_cose).is_err());

        // Empty credential ID MUST fail!
        let empty_att = build_attestation(rp_id, 0x45, 0, b"", &cose);
        assert!(
            verify_registration(
                "",
                &URL_SAFE_NO_PAD.encode(reg_cd.as_bytes()),
                &URL_SAFE_NO_PAD.encode(&empty_att),
                challenge,
                rp_id,
                origin,
                true,
            )
            .is_err()
        );
    }
}
