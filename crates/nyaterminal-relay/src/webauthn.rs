use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use ciborium::Value as CborValue;
use ed25519_dalek::{Signature as EdSig, Verifier as _, VerifyingKey as EdPub};
use p256::ecdsa::{Signature as P256Sig, VerifyingKey as P256Pub};
use p256::EncodedPoint;
use serde::Deserialize;
use sha2::{Digest, Sha256};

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
}

fn check_client_data(
    client_data_b64: &str,
    expected_type: &str,
    expected_challenge: &str,
    expected_rp_id: &str,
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
    // Verify origin matches expected RP ID (host equal or subdomain of rp_id).
    let host = extract_origin_host(&cd.origin)?;
    if host != expected_rp_id && !host.ends_with(&format!(".{expected_rp_id}")) {
        return Err(format!(
            "origin host '{host}' does not match rp_id '{expected_rp_id}'"
        ));
    }
    Ok(raw)
}

fn extract_origin_host(origin: &str) -> Result<String, String> {
    let (is_https, rest) = if let Some(r) = origin.strip_prefix("https://") {
        (true, r)
    } else if let Some(r) = origin.strip_prefix("http://") {
        (false, r)
    } else {
        return Err(format!("unsupported origin scheme: {origin}"));
    };
    let authority = rest.split('/').next().unwrap_or(rest);
    if authority.is_empty() || authority.contains('@') {
        return Err(format!("invalid origin authority: {origin}"));
    }
    let host = if authority.starts_with('[') {
        let Some(bracket_end) = authority.rfind(']') else {
            return Err(format!("malformed IPv6 origin: {origin}"));
        };
        if bracket_end <= 1 {
            return Err(format!("empty IPv6 origin: {origin}"));
        }
        authority[1..bracket_end].to_lowercase()
    } else {
        authority
            .split(':')
            .next()
            .unwrap_or(authority)
            .to_lowercase()
    };
    if !is_https && !matches!(host.as_str(), "localhost" | "127.0.0.1" | "::1") {
        return Err(format!("non-HTTPS origin rejected for '{host}'"));
    }
    Ok(host)
}

fn check_rp_id_hash(auth_data: &[u8], expected_rp_id: &str) -> Result<(u8, u32), String> {
    if auth_data.len() < 37 {
        return Err("authenticatorData too short".into());
    }
    let expected_hash = Sha256::digest(expected_rp_id.as_bytes());
    if auth_data[..32] != expected_hash[..] {
        return Err("rpIdHash mismatch".into());
    }
    let flags = auth_data[32];
    if (flags & 0x01) == 0 {
        return Err("user present (UP) flag not set".into());
    }
    let sign_count = u32::from_be_bytes(auth_data[33..37].try_into().unwrap());
    Ok((flags, sign_count))
}

/// Verifies a WebAuthn Passkey registration response (supports ES256 / P-256 and EdDSA / Ed25519).
pub fn verify_registration(
    credential_id: &str,
    client_data_b64: &str,
    attestation_obj_b64: &str,
    expected_challenge: &str,
    expected_rp_id: &str,
) -> Result<VerifiedRegistration, String> {
    let _client_data_raw = check_client_data(
        client_data_b64,
        "webauthn.create",
        expected_challenge,
        expected_rp_id,
    )?;

    let att_bytes = URL_SAFE_NO_PAD
        .decode(attestation_obj_b64)
        .map_err(|e| format!("invalid attestationObject b64: {e}"))?;
    let att_val: CborValue = ciborium::from_reader(att_bytes.as_slice())
        .map_err(|e| format!("invalid attestationObject CBOR: {e}"))?;

    let auth_data = cbor_map_get_bytes(&att_val, "authData")
        .ok_or_else(|| "missing authData in attestationObject".to_string())?;

    let (flags, sign_count) = check_rp_id_hash(&auth_data, expected_rp_id)?;
    if (flags & 0x40) == 0 {
        return Err("attested credential data (AT) flag not set".into());
    }
    if auth_data.len() < 55 {
        return Err("attested credential data truncated".into());
    }
    let cred_id_len = u16::from_be_bytes([auth_data[53], auth_data[54]]) as usize;
    let cose_offset = 55 + cred_id_len;
    if auth_data.len() <= cose_offset {
        return Err("missing COSE public key in authData".into());
    }

    let raw_cred_id = URL_SAFE_NO_PAD.encode(&auth_data[55..cose_offset]);
    if raw_cred_id != credential_id {
        return Err("credential ID mismatch".into());
    }

    let cose_val: CborValue = ciborium::from_reader(&auth_data[cose_offset..])
        .map_err(|e| format!("invalid COSE public key CBOR: {e}"))?;

    let (alg, pub_bytes) = parse_cose_key(&cose_val)?;
    Ok(VerifiedRegistration {
        credential_id: raw_cred_id,
        alg,
        public_key_bytes: pub_bytes,
        sign_count,
    })
}

/// Verifies a WebAuthn Passkey login assertion against stored COSE public key bytes.
pub fn verify_assertion(
    client_data_b64: &str,
    auth_data_b64: &str,
    signature_b64: &str,
    expected_challenge: &str,
    expected_rp_id: &str,
    stored_alg: i64,
    stored_pubkey: &[u8],
    stored_sign_count: u32,
) -> Result<u32, String> {
    let client_data_raw = check_client_data(
        client_data_b64,
        "webauthn.get",
        expected_challenge,
        expected_rp_id,
    )?;
    let auth_data = URL_SAFE_NO_PAD
        .decode(auth_data_b64)
        .map_err(|e| format!("invalid authenticatorData b64: {e}"))?;
    let sig_bytes = URL_SAFE_NO_PAD
        .decode(signature_b64)
        .map_err(|e| format!("invalid signature b64: {e}"))?;

    let (_flags, sign_count) = check_rp_id_hash(&auth_data, expected_rp_id)?;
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
            // EdDSA (Ed25519)
            let arr: [u8; 32] = stored_pubkey
                .try_into()
                .map_err(|_| "invalid stored Ed25519 key length".to_string())?;
            let vk = EdPub::from_bytes(&arr)
                .map_err(|e| format!("invalid stored Ed25519 key: {e}"))?;
            let sig_arr: [u8; 64] = sig_bytes
                .try_into()
                .map_err(|_| "invalid Ed25519 signature length".to_string())?;
            let sig = EdSig::from_bytes(&sig_arr);
            vk.verify(&signed_msg, &sig)
                .map_err(|_| "Ed25519 signature verification failed".to_string())?;
        }
        other => return Err(format!("unsupported COSE algorithm: {other}")),
    }

    Ok(sign_count)
}

fn cbor_map_get_bytes(val: &CborValue, key: &str) -> Option<Vec<u8>> {
    let CborValue::Map(entries) = val else {
        return None;
    };
    for (k, v) in entries {
        if let CborValue::Text(s) = k {
            if s == key {
                if let CborValue::Bytes(b) = v {
                    return Some(b.clone());
                }
            }
        }
    }
    None
}

fn cbor_map_get_int(entries: &[(CborValue, CborValue)], key: i128) -> Option<i128> {
    for (k, v) in entries {
        if let CborValue::Integer(ki) = k {
            if i128::from(*ki) == key {
                if let CborValue::Integer(vi) = v {
                    return Some(i128::from(*vi));
                }
            }
        }
    }
    None
}

fn cbor_map_get_int_bytes(entries: &[(CborValue, CborValue)], key: i128) -> Option<Vec<u8>> {
    for (k, v) in entries {
        if let CborValue::Integer(ki) = k {
            if i128::from(*ki) == key {
                if let CborValue::Bytes(b) = v {
                    return Some(b.clone());
                }
            }
        }
    }
    None
}

fn parse_cose_key(val: &CborValue) -> Result<(i64, Vec<u8>), String> {
    let CborValue::Map(entries) = val else {
        return Err("COSE key is not a CBOR map".into());
    };
    let kty = cbor_map_get_int(entries, 1).ok_or("COSE key missing kty")?;
    let alg = cbor_map_get_int(entries, 3).ok_or("COSE key missing alg")? as i64;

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
            let pt = EncodedPoint::from_affine_coordinates(
                x.as_slice().into(),
                y.as_slice().into(),
                false,
            );
            P256Pub::from_encoded_point(&pt)
                .map_err(|e| format!("invalid P-256 curve point: {e}"))?;
            Ok((-7, pt.as_bytes().to_vec()))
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
    use p256::ecdsa::signature::Signer;
    use p256::ecdsa::SigningKey;
    use rand::rngs::OsRng;

    #[test]
    fn webauthn_es256_register_and_login_roundtrip() {
        let sk = SigningKey::random(&mut OsRng);
        let vk = sk.verifying_key();
        let point = vk.to_encoded_point(false);
        let x = point.x().unwrap().to_vec();
        let y = point.y().unwrap().to_vec();

        let cose = CborValue::Map(vec![
            (CborValue::Integer(1.into()), CborValue::Integer(2.into())),
            (CborValue::Integer(3.into()), CborValue::Integer((-7).into())),
            (CborValue::Integer((-1).into()), CborValue::Integer(1.into())),
            (CborValue::Integer((-2).into()), CborValue::Bytes(x)),
            (CborValue::Integer((-3).into()), CborValue::Bytes(y)),
        ]);
        let mut cose_bytes = Vec::new();
        ciborium::into_writer(&cose, &mut cose_bytes).unwrap();

        let cred_raw = b"test-credential-id-123";
        let cred_b64 = URL_SAFE_NO_PAD.encode(cred_raw);
        let rp_id = "localhost";
        let challenge = "challenge-abc-123";

        let mut auth_data = Vec::new();
        auth_data.extend_from_slice(&Sha256::digest(rp_id.as_bytes()));
        auth_data.push(0x41); // UP + AT
        auth_data.extend_from_slice(&1u32.to_be_bytes());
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

        let reg_cd = serde_json::json!({
            "type": "webauthn.create",
            "challenge": challenge,
            "origin": "https://localhost:8443"
        })
        .to_string();

        let reg = verify_registration(
            &cred_b64,
            &URL_SAFE_NO_PAD.encode(reg_cd.as_bytes()),
            &URL_SAFE_NO_PAD.encode(&att_bytes),
            challenge,
            rp_id,
        )
        .unwrap();
        assert_eq!(reg.alg, -7);

        // Now verify assertion
        let login_challenge = "login-challenge-456";
        let login_cd = serde_json::json!({
            "type": "webauthn.get",
            "challenge": login_challenge,
            "origin": "https://localhost:8443"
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
            reg.alg,
            &reg.public_key_bytes,
            reg.sign_count,
        )
        .unwrap();
        assert_eq!(new_count, 2);
    }
}
