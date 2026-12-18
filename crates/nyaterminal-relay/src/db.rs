use anyhow::Result;
use base64::Engine;
use chrono::Utc;
use nyaterminal_crypto::{decode_32, pubkey_fingerprint};
use nyaterminal_proto::{Capabilities, EnrollStatusKind, LabelPatch, NodeId, NodeInfo, Platform};
use rand::RngCore;
use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::path::Path;
use std::sync::{Arc, Mutex};
use subtle::ConstantTimeEq;

#[derive(Debug, Clone, Serialize)]
pub struct PasskeyRow {
    pub credential_id: String,
    pub label: String,
    pub alg: i64,
    #[serde(skip_serializing)]
    pub public_key: Vec<u8>,
    #[serde(skip_serializing)]
    pub sign_count: u32,
    pub created_at: i64,
    pub last_used_at: i64,
}

#[derive(Debug, Clone, Serialize)]
pub struct EnrollmentRow {
    pub enrollment_id: String,
    pub node_id: String,
    pub display_name: String,
    #[serde(skip_serializing)]
    pub ed25519_pubkey: [u8; 32],
    #[serde(skip_serializing)]
    pub x25519_pubkey: [u8; 32],
    pub fingerprint: String,
    pub verification_code: String,
    pub platform: Platform,
    pub capabilities: Capabilities,
    pub status: EnrollStatusKind,
    pub expires_at: i64,
}

#[derive(Debug, Clone, Serialize)]
pub struct JoinTokenRow {
    pub token_id: String,
    pub label: String,
    pub display_name: Option<String>,
    pub labels: BTreeMap<String, String>,
    pub public_endpoints: Vec<String>,
    pub max_uses: u32,
    pub used_count: u32,
    pub expires_at: i64,
    pub created_at: i64,
    pub revoked: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum JoinTokenError {
    Invalid,
    Revoked,
    Expired,
    Exhausted,
}

#[derive(Clone)]
pub struct RelayDb {
    conn: Arc<Mutex<Connection>>,
}

impl RelayDb {
    pub fn open(path: &Path) -> Result<Self> {
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let conn = Connection::open(path)?;
        conn.pragma_update(None, "journal_mode", "WAL")?;
        conn.execute_batch(
            r#"
            CREATE TABLE IF NOT EXISTS meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS passkeys (
                credential_id TEXT PRIMARY KEY,
                label TEXT NOT NULL,
                alg INTEGER NOT NULL,
                public_key BLOB NOT NULL,
                sign_count INTEGER NOT NULL DEFAULT 0,
                created_at INTEGER NOT NULL,
                last_used_at INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS admin_sessions (
                token_hash TEXT PRIMARY KEY,
                expires_at INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS approved_nodes (
                node_id TEXT PRIMARY KEY,
                display_name TEXT NOT NULL,
                ed25519_pubkey TEXT NOT NULL,
                x25519_pubkey TEXT NOT NULL,
                platform TEXT NOT NULL,
                cap_host INTEGER NOT NULL DEFAULT 0,
                cap_client INTEGER NOT NULL DEFAULT 0,
                last_seen_unix INTEGER NOT NULL DEFAULT 0,
                public_endpoints_json TEXT NOT NULL DEFAULT '[]',
                labels_json TEXT NOT NULL DEFAULT '{}',
                last_version TEXT NOT NULL DEFAULT ''
            );
            CREATE TABLE IF NOT EXISTS enrollments (
                enrollment_id TEXT PRIMARY KEY,
                node_id TEXT NOT NULL,
                display_name TEXT NOT NULL,
                ed25519_pubkey TEXT NOT NULL,
                x25519_pubkey TEXT NOT NULL,
                verification_code TEXT NOT NULL,
                platform TEXT NOT NULL,
                cap_host INTEGER NOT NULL DEFAULT 0,
                cap_client INTEGER NOT NULL DEFAULT 0,
                status TEXT NOT NULL,
                expires_at INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS join_tokens (
                token_id TEXT PRIMARY KEY,
                token_hash TEXT NOT NULL UNIQUE,
                label TEXT NOT NULL DEFAULT '',
                display_name TEXT,
                labels_json TEXT NOT NULL DEFAULT '{}',
                public_endpoints_json TEXT NOT NULL DEFAULT '[]',
                max_uses INTEGER NOT NULL DEFAULT 1,
                used_count INTEGER NOT NULL DEFAULT 0,
                expires_at INTEGER NOT NULL,
                created_at INTEGER NOT NULL,
                revoked INTEGER NOT NULL DEFAULT 0
            );
            "#,
        )?;
        ensure_column(
            &conn,
            "approved_nodes",
            "last_version",
            "TEXT NOT NULL DEFAULT ''",
        )?;
        Ok(Self {
            conn: Arc::new(Mutex::new(conn)),
        })
    }

    pub fn ensure_bootstrap_token(&self) -> Result<Option<String>> {
        let conn = self.conn.lock().unwrap();
        let count: i64 = conn.query_row("SELECT COUNT(*) FROM passkeys", [], |r| r.get(0))?;
        if count > 0 {
            return Ok(None);
        }
        let existing: Option<String> = conn
            .query_row(
                "SELECT value FROM meta WHERE key = 'bootstrap_token_plain'",
                [],
                |r| r.get(0),
            )
            .optional()?;
        if let Some(tok) = existing {
            return Ok(Some(tok));
        }
        let mut raw = [0u8; 18];
        rand::thread_rng().fill_bytes(&mut raw);
        let tok = hex::encode(raw);
        conn.execute(
            "INSERT OR REPLACE INTO meta (key, value) VALUES ('bootstrap_token_plain', ?1)",
            params![tok],
        )?;
        Ok(Some(tok))
    }

    pub fn reset_passkeys(&self) -> Result<String> {
        let conn = self.conn.lock().unwrap();
        conn.execute("DELETE FROM passkeys", [])?;
        conn.execute("DELETE FROM admin_sessions", [])?;
        conn.execute(
            "DELETE FROM meta WHERE key = 'bootstrap_token_plain'",
            [],
        )?;
        drop(conn);
        Ok(self.ensure_bootstrap_token()?.unwrap_or_default())
    }

    pub fn verify_bootstrap_token(&self, provided: &str) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let expected: Option<String> = conn
            .query_row(
                "SELECT value FROM meta WHERE key = 'bootstrap_token_plain'",
                [],
                |r| r.get(0),
            )
            .optional()?;
        let Some(exp) = expected else {
            return Ok(false);
        };
        let a = exp.as_bytes();
        let b = provided.trim().as_bytes();
        if a.len() != b.len() {
            return Ok(false);
        }
        let mut diff = 0u8;
        for (&x, &y) in a.iter().zip(b.iter()) {
            diff |= x ^ y;
        }
        Ok(diff == 0)
    }

    pub fn clear_bootstrap_token(&self) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "DELETE FROM meta WHERE key = 'bootstrap_token_plain'",
            [],
        )?;
        Ok(())
    }

    pub fn get_or_create_user_handle(&self) -> Result<String> {
        let conn = self.conn.lock().unwrap();
        if let Some(existing) = conn
            .query_row(
                "SELECT value FROM meta WHERE key = 'user_handle'",
                [],
                |r| r.get(0),
            )
            .optional()?
        {
            return Ok(existing);
        }
        let mut raw = [0u8; 16];
        rand::thread_rng().fill_bytes(&mut raw);
        let handle = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(raw);
        conn.execute(
            "INSERT INTO meta (key, value) VALUES ('user_handle', ?1)",
            params![handle],
        )?;
        Ok(handle)
    }

    pub fn is_initialized(&self) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let count: i64 = conn.query_row("SELECT COUNT(*) FROM passkeys", [], |r| r.get(0))?;
        Ok(count > 0)
    }

    pub fn list_passkeys(&self) -> Result<Vec<PasskeyRow>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT credential_id, label, alg, public_key, sign_count, created_at, last_used_at FROM passkeys ORDER BY created_at ASC",
        )?;
        let rows = stmt
            .query_map([], |r| {
                Ok(PasskeyRow {
                    credential_id: r.get(0)?,
                    label: r.get(1)?,
                    alg: r.get(2)?,
                    public_key: r.get(3)?,
                    sign_count: r.get::<_, i64>(4)? as u32,
                    created_at: r.get(5)?,
                    last_used_at: r.get(6)?,
                })
            })?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    pub fn get_passkey(&self, cred_id: &str) -> Result<Option<PasskeyRow>> {
        let conn = self.conn.lock().unwrap();
        let row = conn
            .query_row(
                "SELECT credential_id, label, alg, public_key, sign_count, created_at, last_used_at FROM passkeys WHERE credential_id = ?1",
                params![cred_id],
                |r| {
                    Ok(PasskeyRow {
                        credential_id: r.get(0)?,
                        label: r.get(1)?,
                        alg: r.get(2)?,
                        public_key: r.get(3)?,
                        sign_count: r.get::<_, i64>(4)? as u32,
                        created_at: r.get(5)?,
                        last_used_at: r.get(6)?,
                    })
                },
            )
            .optional()?;
        Ok(row)
    }

    pub fn insert_passkey(&self, row: &PasskeyRow) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO passkeys (credential_id, label, alg, public_key, sign_count, created_at, last_used_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                row.credential_id,
                row.label,
                row.alg,
                row.public_key,
                row.sign_count as i64,
                row.created_at,
                row.last_used_at
            ],
        )?;
        Ok(())
    }

    pub fn touch_passkey(&self, cred_id: &str, sign_count: u32) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        let now = Utc::now().timestamp();
        conn.execute(
            "UPDATE passkeys SET sign_count = ?1, last_used_at = ?2 WHERE credential_id = ?3",
            params![sign_count as i64, now, cred_id],
        )?;
        Ok(())
    }

    pub fn delete_passkey(&self, cred_id: &str) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let count: i64 = conn.query_row("SELECT COUNT(*) FROM passkeys", [], |r| r.get(0))?;
        if count <= 1 {
            return Ok(false);
        }
        let changed = conn.execute(
            "DELETE FROM passkeys WHERE credential_id = ?1",
            params![cred_id],
        )?;
        Ok(changed > 0)
    }

    pub fn create_admin_session(&self) -> Result<String> {
        let mut raw = [0u8; 32];
        rand::thread_rng().fill_bytes(&mut raw);
        let token = hex::encode(raw);
        let hash = hex::encode(Sha256::digest(token.as_bytes()));
        let now = Utc::now().timestamp();
        let expires = now + 7 * 86400;
        let conn = self.conn.lock().unwrap();
        let _ = conn.execute(
            "DELETE FROM admin_sessions WHERE expires_at <= ?1",
            params![now],
        );
        conn.execute(
            "INSERT INTO admin_sessions (token_hash, expires_at) VALUES (?1, ?2)",
            params![hash, expires],
        )?;
        Ok(token)
    }

    pub fn verify_admin_session(&self, token: &str) -> Result<bool> {
        let hash = hex::encode(Sha256::digest(token.as_bytes()));
        let now = Utc::now().timestamp();
        let conn = self.conn.lock().unwrap();
        let exp: Option<i64> = conn
            .query_row(
                "SELECT expires_at FROM admin_sessions WHERE token_hash = ?1",
                params![hash],
                |r| r.get(0),
            )
            .optional()?;
        Ok(matches!(exp, Some(e) if e > now))
    }

    pub fn delete_admin_session(&self, token: &str) -> Result<()> {
        let hash = hex::encode(Sha256::digest(token.as_bytes()));
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "DELETE FROM admin_sessions WHERE token_hash = ?1",
            params![hash],
        )?;
        Ok(())
    }

    pub fn create_enrollment(
        &self,
        node_id: &NodeId,
        display_name: &str,
        ed25519: [u8; 32],
        x25519: [u8; 32],
        platform: Platform,
        capabilities: Capabilities,
    ) -> Result<EnrollmentRow> {
        let mut id_raw = [0u8; 16];
        rand::thread_rng().fill_bytes(&mut id_raw);
        let enrollment_id = hex::encode(id_raw);
        let code = generate_verification_code();
        let now = Utc::now().timestamp();
        let expires_at = now + 600;
        let conn = self.conn.lock().unwrap();
        // Purge expired enrollments and bound pending rows against unauthenticated DoS.
        let _ = conn.execute(
            "DELETE FROM enrollments WHERE status = 'pending' AND expires_at <= ?1",
            params![now],
        );
        let pending_count: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM enrollments WHERE status = 'pending'",
                [],
                |r| r.get(0),
            )
            .unwrap_or(0);
        if pending_count >= 100 {
            anyhow::bail!("too many pending enrollment requests; approve or wait for expiry");
        }
        conn.execute(
            "INSERT INTO enrollments (enrollment_id, node_id, display_name, ed25519_pubkey, x25519_pubkey, verification_code, platform, cap_host, cap_client, status, expires_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, 'pending', ?10)",
            params![
                enrollment_id,
                node_id.as_str(),
                display_name,
                hex::encode(ed25519),
                hex::encode(x25519),
                code,
                platform_to_str(platform),
                capabilities.host as i64,
                capabilities.client as i64,
                expires_at
            ],
        )?;
        Ok(EnrollmentRow {
            enrollment_id,
            node_id: node_id.0.clone(),
            display_name: display_name.into(),
            ed25519_pubkey: ed25519,
            x25519_pubkey: x25519,
            fingerprint: pubkey_fingerprint(&ed25519),
            verification_code: code,
            platform,
            capabilities,
            status: EnrollStatusKind::Pending,
            expires_at,
        })
    }

    pub fn get_enrollment(&self, enrollment_id: &str) -> Result<Option<EnrollmentRow>> {
        let conn = self.conn.lock().unwrap();
        let row = conn
            .query_row(
                "SELECT enrollment_id, node_id, display_name, ed25519_pubkey, x25519_pubkey, verification_code, platform, cap_host, cap_client, status, expires_at FROM enrollments WHERE enrollment_id = ?1",
                params![enrollment_id],
                row_to_enrollment,
            )
            .optional()?;
        Ok(row.map(apply_expiry))
    }

    pub fn list_pending_enrollments(&self) -> Result<Vec<EnrollmentRow>> {
        let now = Utc::now().timestamp();
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT enrollment_id, node_id, display_name, ed25519_pubkey, x25519_pubkey, verification_code, platform, cap_host, cap_client, status, expires_at
             FROM enrollments WHERE status = 'pending' AND expires_at > ?1 ORDER BY expires_at DESC",
        )?;
        let rows = stmt
            .query_map(params![now], row_to_enrollment)?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    pub fn decide_enrollment(
        &self,
        enrollment_id: &str,
        approve: bool,
        custom_name: Option<String>,
        labels: Option<BTreeMap<String, String>>,
        public_endpoints: Option<Vec<String>>,
    ) -> Result<Option<NodeInfo>> {
        let now = Utc::now().timestamp();
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction()?;
        let row = tx
            .query_row(
                "SELECT enrollment_id, node_id, display_name, ed25519_pubkey, x25519_pubkey, verification_code, platform, cap_host, cap_client, status, expires_at FROM enrollments WHERE enrollment_id = ?1",
                params![enrollment_id],
                row_to_enrollment,
            )
            .optional()?;
        let Some(enr) = row.map(apply_expiry) else {
            return Ok(None);
        };
        if !matches!(enr.status, EnrollStatusKind::Pending) {
            return Ok(None);
        }
        if !approve {
            tx.execute(
                "UPDATE enrollments SET status = 'rejected' WHERE enrollment_id = ?1 AND status = 'pending'",
                params![enrollment_id],
            )?;
            tx.commit()?;
            return Ok(None);
        }
        let changed = tx.execute(
            "UPDATE enrollments SET status = 'approved' WHERE enrollment_id = ?1 AND status = 'pending' AND expires_at > ?2",
            params![enrollment_id, now],
        )?;
        if changed == 0 {
            return Ok(None);
        }
        let name = custom_name.unwrap_or(enr.display_name);
        let labels_map = labels.unwrap_or_default();
        let pub_eps = public_endpoints.unwrap_or_default();
        tx.execute(
            "INSERT OR REPLACE INTO approved_nodes (node_id, display_name, ed25519_pubkey, x25519_pubkey, platform, cap_host, cap_client, last_seen_unix, public_endpoints_json, labels_json)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
            params![
                enr.node_id,
                name,
                hex::encode(enr.ed25519_pubkey),
                hex::encode(enr.x25519_pubkey),
                platform_to_str(enr.platform),
                enr.capabilities.host as i64,
                enr.capabilities.client as i64,
                now,
                serde_json::to_string(&pub_eps)?,
                serde_json::to_string(&labels_map)?
            ],
        )?;
        tx.commit()?;
        Ok(Some(NodeInfo {
            node_id: NodeId(enr.node_id),
            display_name: name,
            ed25519_pubkey: enr.ed25519_pubkey,
            x25519_pubkey: enr.x25519_pubkey,
            platform: enr.platform,
            capabilities: enr.capabilities,
            online: false,
            last_seen_unix: now,
            lan_endpoints: Vec::new(),
            public_endpoints: pub_eps,
            labels: labels_map,
            relay_carrier: None,
            version: None,
        }))
    }

    pub fn create_join_token(
        &self,
        label: String,
        display_name: Option<String>,
        labels: BTreeMap<String, String>,
        public_endpoints: Vec<String>,
        max_uses: u32,
        ttl_secs: i64,
    ) -> Result<(String, JoinTokenRow)> {
        let mut id_raw = [0u8; 6];
        let mut secret_raw = [0u8; 24];
        rand::thread_rng().fill_bytes(&mut id_raw);
        rand::thread_rng().fill_bytes(&mut secret_raw);
        let token_id = format!("jtk_{}", hex::encode(id_raw));
        let plain_token = format!(
            "ntk_{}",
            base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(secret_raw)
        );
        let token_hash = hex::encode(Sha256::digest(plain_token.as_bytes()));
        let now = Utc::now().timestamp();
        let max_uses = max_uses.clamp(1, 1000);
        let ttl_secs = ttl_secs.clamp(60, 30 * 86400);
        let expires_at = now + ttl_secs;
        let clean_name = display_name
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let clean_label = label.trim().to_string();

        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO join_tokens (token_id, token_hash, label, display_name, labels_json, public_endpoints_json, max_uses, used_count, expires_at, created_at, revoked)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 0, ?8, ?9, 0)",
            params![
                token_id,
                token_hash,
                clean_label,
                clean_name,
                serde_json::to_string(&labels)?,
                serde_json::to_string(&public_endpoints)?,
                max_uses as i64,
                expires_at,
                now
            ],
        )?;
        Ok((
            plain_token,
            JoinTokenRow {
                token_id,
                label: clean_label,
                display_name: clean_name,
                labels,
                public_endpoints,
                max_uses,
                used_count: 0,
                expires_at,
                created_at: now,
                revoked: false,
            },
        ))
    }

    pub fn list_join_tokens(&self) -> Result<Vec<JoinTokenRow>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT token_id, label, display_name, labels_json, public_endpoints_json, max_uses, used_count, expires_at, created_at, revoked
             FROM join_tokens ORDER BY created_at DESC LIMIT 100",
        )?;
        let rows = stmt
            .query_map([], row_to_join_token)?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    pub fn revoke_join_token(&self, token_id: &str) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let changed = conn.execute(
            "UPDATE join_tokens SET revoked = 1 WHERE token_id = ?1 AND revoked = 0",
            params![token_id],
        )?;
        Ok(changed > 0)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn consume_join_token_and_approve(
        &self,
        plain_token: &str,
        node_id: &NodeId,
        req_display_name: &str,
        ed25519: [u8; 32],
        x25519: [u8; 32],
        platform: Platform,
        capabilities: Capabilities,
        version: Option<&str>,
    ) -> Result<std::result::Result<NodeInfo, JoinTokenError>> {
        let trimmed = plain_token.trim();
        if trimmed.is_empty() {
            return Ok(Err(JoinTokenError::Invalid));
        }
        let provided_hash = hex::encode(Sha256::digest(trimmed.as_bytes()));
        let now = Utc::now().timestamp();
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;

        let found: Option<(String, String, Option<String>, String, String, i64, i64, i64, i64)> = tx
            .query_row(
                "SELECT token_id, token_hash, display_name, labels_json, public_endpoints_json, max_uses, used_count, expires_at, revoked
                 FROM join_tokens WHERE token_hash = ?1",
                params![provided_hash],
                |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                        r.get(6)?,
                        r.get(7)?,
                        r.get(8)?,
                    ))
                },
            )
            .optional()?;

        let Some((
            token_id,
            stored_hash,
            preset_name,
            labels_json,
            pub_json,
            max_uses,
            used_count,
            expires_at,
            revoked,
        )) = found
        else {
            return Ok(Err(JoinTokenError::Invalid));
        };

        if !bool::from(stored_hash.as_bytes().ct_eq(provided_hash.as_bytes())) {
            return Ok(Err(JoinTokenError::Invalid));
        }
        if revoked != 0 {
            return Ok(Err(JoinTokenError::Revoked));
        }
        if expires_at <= now {
            return Ok(Err(JoinTokenError::Expired));
        }
        if used_count >= max_uses {
            return Ok(Err(JoinTokenError::Exhausted));
        }

        let updated = tx.execute(
            "UPDATE join_tokens SET used_count = used_count + 1
             WHERE token_id = ?1 AND revoked = 0 AND expires_at > ?2 AND used_count < max_uses",
            params![token_id, now],
        )?;
        if updated == 0 {
            return Ok(Err(JoinTokenError::Exhausted));
        }

        let req_name = req_display_name.trim();
        let final_name = match preset_name.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            Some(preset) if max_uses == 1 => preset.to_string(),
            Some(preset) if req_name.is_empty() => preset.to_string(),
            _ if !req_name.is_empty() => req_name.to_string(),
            _ => "nyaterminal-host".to_string(),
        };

        let labels_map: BTreeMap<String, String> =
            serde_json::from_str(&labels_json).unwrap_or_default();
        let pub_eps: Vec<String> = serde_json::from_str(&pub_json).unwrap_or_default();
        let version_str = version.map(str::trim).unwrap_or("");
        let version_opt = (!version_str.is_empty()).then(|| version_str.to_string());

        tx.execute(
            "INSERT OR REPLACE INTO approved_nodes (node_id, display_name, ed25519_pubkey, x25519_pubkey, platform, cap_host, cap_client, last_seen_unix, public_endpoints_json, labels_json, last_version)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
            params![
                node_id.as_str(),
                final_name,
                hex::encode(ed25519),
                hex::encode(x25519),
                platform_to_str(platform),
                capabilities.host as i64,
                capabilities.client as i64,
                now,
                serde_json::to_string(&pub_eps)?,
                serde_json::to_string(&labels_map)?,
                version_str
            ],
        )?;
        tx.commit()?;

        Ok(Ok(NodeInfo {
            node_id: node_id.clone(),
            display_name: final_name,
            ed25519_pubkey: ed25519,
            x25519_pubkey: x25519,
            platform,
            capabilities,
            online: false,
            last_seen_unix: now,
            lan_endpoints: Vec::new(),
            public_endpoints: pub_eps,
            labels: labels_map,
            relay_carrier: None,
            version: version_opt,
        }))
    }

    /// Direct insertion helper for CLI admin or integration tests.
    pub fn approve_node_direct(&self, node: &NodeInfo) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT OR REPLACE INTO approved_nodes (node_id, display_name, ed25519_pubkey, x25519_pubkey, platform, cap_host, cap_client, last_seen_unix, public_endpoints_json, labels_json, last_version)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
            params![
                node.node_id.as_str(),
                node.display_name,
                hex::encode(node.ed25519_pubkey),
                hex::encode(node.x25519_pubkey),
                platform_to_str(node.platform),
                node.capabilities.host as i64,
                node.capabilities.client as i64,
                node.last_seen_unix,
                serde_json::to_string(&node.public_endpoints)?,
                serde_json::to_string(&node.labels)?,
                node.version.as_deref().unwrap_or("")
            ],
        )?;
        Ok(())
    }

    pub fn list_approved_nodes(&self) -> Result<Vec<NodeInfo>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT node_id, display_name, ed25519_pubkey, x25519_pubkey, platform, cap_host, cap_client, last_seen_unix, public_endpoints_json, labels_json, last_version
             FROM approved_nodes ORDER BY display_name ASC",
        )?;
        let rows = stmt
            .query_map([], row_to_node)?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    pub fn get_approved_node(&self, node_id: &NodeId) -> Result<Option<NodeInfo>> {
        let conn = self.conn.lock().unwrap();
        let row = conn
            .query_row(
                "SELECT node_id, display_name, ed25519_pubkey, x25519_pubkey, platform, cap_host, cap_client, last_seen_unix, public_endpoints_json, labels_json, last_version
                 FROM approved_nodes WHERE node_id = ?1",
                params![node_id.as_str()],
                row_to_node,
            )
            .optional()?;
        Ok(row)
    }

    pub fn touch_node_seen(
        &self,
        node_id: &NodeId,
        platform: Platform,
        capabilities: Capabilities,
        version: Option<&str>,
    ) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        let now = Utc::now().timestamp();
        if let Some(ver) = version {
            conn.execute(
                "UPDATE approved_nodes SET last_seen_unix = ?1, platform = ?2, cap_host = ?3, cap_client = ?4, last_version = ?5 WHERE node_id = ?6",
                params![
                    now,
                    platform_to_str(platform),
                    capabilities.host as i64,
                    capabilities.client as i64,
                    ver,
                    node_id.as_str()
                ],
            )?;
        } else {
            conn.execute(
                "UPDATE approved_nodes SET last_seen_unix = ?1, platform = ?2, cap_host = ?3, cap_client = ?4 WHERE node_id = ?5",
                params![
                    now,
                    platform_to_str(platform),
                    capabilities.host as i64,
                    capabilities.client as i64,
                    node_id.as_str()
                ],
            )?;
        }
        Ok(())
    }

    pub fn update_node_config(
        &self,
        node_id: &NodeId,
        display_name: Option<String>,
        public_endpoints: Option<Vec<String>>,
        labels: Option<BTreeMap<String, String>>,
    ) -> Result<Option<NodeInfo>> {
        let Some(mut node) = self.get_approved_node(node_id)? else {
            return Ok(None);
        };
        if let Some(name) = display_name {
            node.display_name = name;
        }
        if let Some(eps) = public_endpoints {
            node.public_endpoints = eps;
        }
        if let Some(lbl) = labels {
            node.labels = lbl;
        }
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE approved_nodes SET display_name = ?1, public_endpoints_json = ?2, labels_json = ?3 WHERE node_id = ?4",
            params![
                node.display_name,
                serde_json::to_string(&node.public_endpoints)?,
                serde_json::to_string(&node.labels)?,
                node_id.as_str()
            ],
        )?;
        Ok(Some(node))
    }

    pub fn patch_node_labels(&self, node_id: &NodeId, patch: &LabelPatch) -> Result<Option<NodeInfo>> {
        let Some(mut node) = self.get_approved_node(node_id)? else {
            return Ok(None);
        };
        patch.apply(&mut node.labels);
        self.update_node_config(node_id, None, None, Some(node.labels.clone()))
    }

    pub fn revoke_node(&self, node_id: &NodeId) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let deleted = conn.execute(
            "DELETE FROM approved_nodes WHERE node_id = ?1",
            params![node_id.as_str()],
        )?;
        Ok(deleted > 0)
    }
}

fn generate_verification_code() -> String {
    const ALPHABET: &[u8] = b"ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
    let mut raw = [0u8; 8];
    rand::thread_rng().fill_bytes(&mut raw);
    let chars: Vec<char> = raw
        .iter()
        .map(|b| ALPHABET[(*b as usize) % ALPHABET.len()] as char)
        .collect();
    format!(
        "{}-{}",
        chars[..4].iter().collect::<String>(),
        chars[4..].iter().collect::<String>()
    )
}

fn platform_to_str(p: Platform) -> &'static str {
    match p {
        Platform::Linux => "linux",
        Platform::MacOS => "macos",
        Platform::IOS => "ios",
        Platform::Unknown => "unknown",
    }
}

fn str_to_platform(s: &str) -> Platform {
    match s {
        "linux" => Platform::Linux,
        "macos" => Platform::MacOS,
        "ios" => Platform::IOS,
        _ => Platform::Unknown,
    }
}

fn ensure_column(conn: &Connection, table: &str, col: &str, def: &str) -> Result<()> {
    let mut stmt = conn.prepare(&format!("PRAGMA table_info({table})"))?;
    let cols: Vec<String> = stmt
        .query_map([], |r| r.get::<_, String>(1))?
        .collect::<std::result::Result<Vec<_>, _>>()?;
    if !cols.iter().any(|c| c == col) {
        conn.execute(&format!("ALTER TABLE {table} ADD COLUMN {col} {def}"), [])?;
    }
    Ok(())
}

fn row_to_join_token(r: &rusqlite::Row<'_>) -> rusqlite::Result<JoinTokenRow> {
    let labels_json: String = r.get(3)?;
    let pub_json: String = r.get(4)?;
    Ok(JoinTokenRow {
        token_id: r.get(0)?,
        label: r.get(1)?,
        display_name: r.get(2)?,
        labels: serde_json::from_str(&labels_json).unwrap_or_default(),
        public_endpoints: serde_json::from_str(&pub_json).unwrap_or_default(),
        max_uses: r.get::<_, i64>(5)? as u32,
        used_count: r.get::<_, i64>(6)? as u32,
        expires_at: r.get(7)?,
        created_at: r.get(8)?,
        revoked: r.get::<_, i64>(9)? != 0,
    })
}

fn row_to_node(r: &rusqlite::Row<'_>) -> rusqlite::Result<NodeInfo> {
    let ed_hex: String = r.get(2)?;
    let x_hex: String = r.get(3)?;
    let plat_str: String = r.get(4)?;
    let pub_json: String = r.get(8)?;
    let lbl_json: String = r.get(9)?;
    let ver: String = r.get(10)?;
    Ok(NodeInfo {
        node_id: NodeId(r.get(0)?),
        display_name: r.get(1)?,
        ed25519_pubkey: decode_32(&ed_hex).unwrap_or([0u8; 32]),
        x25519_pubkey: decode_32(&x_hex).unwrap_or([0u8; 32]),
        platform: str_to_platform(&plat_str),
        capabilities: Capabilities {
            host: r.get::<_, i64>(5)? != 0,
            client: r.get::<_, i64>(6)? != 0,
        },
        online: false,
        last_seen_unix: r.get(7)?,
        lan_endpoints: Vec::new(),
        public_endpoints: serde_json::from_str(&pub_json).unwrap_or_default(),
        labels: serde_json::from_str(&lbl_json).unwrap_or_default(),
        relay_carrier: None,
        version: (!ver.trim().is_empty()).then_some(ver),
    })
}

fn row_to_enrollment(r: &rusqlite::Row<'_>) -> rusqlite::Result<EnrollmentRow> {
    let ed_hex: String = r.get(3)?;
    let x_hex: String = r.get(4)?;
    let ed = decode_32(&ed_hex).unwrap_or([0u8; 32]);
    let x = decode_32(&x_hex).unwrap_or([0u8; 32]);
    let plat_str: String = r.get(6)?;
    let status_str: String = r.get(9)?;
    let status = match status_str.as_str() {
        "approved" => EnrollStatusKind::Approved,
        "rejected" => EnrollStatusKind::Rejected,
        "expired" => EnrollStatusKind::Expired,
        _ => EnrollStatusKind::Pending,
    };
    Ok(EnrollmentRow {
        enrollment_id: r.get(0)?,
        node_id: r.get(1)?,
        display_name: r.get(2)?,
        ed25519_pubkey: ed,
        x25519_pubkey: x,
        fingerprint: pubkey_fingerprint(&ed),
        verification_code: r.get(5)?,
        platform: str_to_platform(&plat_str),
        capabilities: Capabilities {
            host: r.get::<_, i64>(7)? != 0,
            client: r.get::<_, i64>(8)? != 0,
        },
        status,
        expires_at: r.get(10)?,
    })
}

fn apply_expiry(mut row: EnrollmentRow) -> EnrollmentRow {
    if matches!(row.status, EnrollStatusKind::Pending) && row.expires_at <= Utc::now().timestamp() {
        row.status = EnrollStatusKind::Expired;
    }
    row
}
