use anyhow::Result;
use base64::Engine;
use chrono::Utc;
use nyaterminal_crypto::{decode_32, dual_pubkey_fingerprint, pubkey_fingerprint};
use nyaterminal_proto::{
    Capabilities, EnrollStatusKind, LabelPatch, MAX_LABEL_KEY_BYTES, MAX_LABEL_VALUE_BYTES,
    MAX_LAN_ENDPOINT_BYTES, MAX_LAN_ENDPOINTS, MAX_NODE_LABELS, NodeId, NodeInfo, Platform,
};
use parking_lot::Mutex;
use rand::RngCore;
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashSet};
use std::path::Path;
use std::sync::Arc;
use subtle::ConstantTimeEq;

const CURRENT_SCHEMA_VERSION: i64 = 1;
const MAX_PENDING_ENROLLMENTS: i64 = 100;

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
    pub dual_fingerprint: String,
    pub verification_code: String,
    pub platform: Platform,
    pub capabilities: Capabilities,
    pub status: EnrollStatusKind,
    pub expires_at: i64,
}

#[derive(Debug, Clone)]
pub struct ApprovedNodeRecord {
    pub info: NodeInfo,
    pub protocol_version: u16,
    pub identity_binding_sig: Vec<u8>,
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
    KeyConflict,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EnrollCreateError {
    TooManyPending,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DecideEnrollmentError {
    KeyConflict,
}

#[derive(Clone)]
pub struct RelayDb {
    conn: Arc<Mutex<Connection>>,
}

impl RelayDb {
    pub fn open(path: &Path) -> Result<Self> {
        if let Some(parent) = path.parent()
            && !parent.as_os_str().is_empty()
        {
            std::fs::create_dir_all(parent)?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700));
            }
        }
        let conn = Connection::open(path)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600));
        }

        conn.pragma_update(None, "journal_mode", "WAL")?;
        conn.pragma_update(None, "busy_timeout", 5000)?;
        conn.pragma_update(None, "synchronous", "NORMAL")?;
        conn.pragma_update(None, "foreign_keys", "ON")?;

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
                expires_at INTEGER NOT NULL,
                credential_id TEXT NOT NULL DEFAULT ''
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
                last_version TEXT NOT NULL DEFAULT '',
                protocol_version INTEGER NOT NULL DEFAULT 3,
                identity_binding_sig TEXT NOT NULL DEFAULT ''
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

        run_migrations(&conn)?;

        Ok(Self {
            conn: Arc::new(Mutex::new(conn)),
        })
    }

    /// Runs a synchronous DB closure on Tokio's blocking thread pool so async handlers and
    /// hot-path relay tasks never block Tokio worker threads on SQLite I/O.
    pub async fn blocking<F, T>(&self, f: F) -> Result<T>
    where
        F: FnOnce(&RelayDb) -> Result<T> + Send + 'static,
        T: Send + 'static,
    {
        let db = self.clone();
        tokio::task::spawn_blocking(move || f(&db))
            .await
            .map_err(|e| anyhow::anyhow!("database blocking task panicked: {e}"))?
    }

    /// Returns SQLite `PRAGMA data_version`, which increments whenever another connection
    /// (such as `nyaterminal-relay revoke` CLI) commits changes to the database.
    pub fn data_version(&self) -> Result<i64> {
        let conn = self.conn.lock();
        let v: i64 = conn.pragma_query_value(None, "data_version", |r| r.get(0))?;
        Ok(v)
    }

    /// Ensures a bootstrap token exists when uninitialized. Only the SHA-256 hash is persisted
    /// in SQLite; each uninitialized restart rotates to a fresh printed token.
    pub fn ensure_bootstrap_token(&self) -> Result<Option<String>> {
        let mut conn = self.conn.lock();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let count: i64 = tx.query_row("SELECT COUNT(*) FROM passkeys", [], |r| r.get(0))?;
        if count > 0 {
            let _ = tx.execute(
                "DELETE FROM meta WHERE key IN ('bootstrap_token_hash', 'bootstrap_token_plain')",
                [],
            );
            tx.commit()?;
            return Ok(None);
        }
        let mut raw = [0u8; 24];
        rand::thread_rng().fill_bytes(&mut raw);
        let tok = hex::encode(raw);
        let hash = sha256_hex(tok.as_bytes());
        tx.execute("DELETE FROM meta WHERE key = 'bootstrap_token_plain'", [])?;
        tx.execute(
            "INSERT OR REPLACE INTO meta (key, value) VALUES ('bootstrap_token_hash', ?1)",
            params![hash],
        )?;
        tx.commit()?;
        Ok(Some(tok))
    }

    pub fn reset_passkeys(&self) -> Result<String> {
        {
            let mut conn = self.conn.lock();
            let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
            tx.execute("DELETE FROM passkeys", [])?;
            tx.execute("DELETE FROM admin_sessions", [])?;
            tx.execute(
                "DELETE FROM meta WHERE key IN ('bootstrap_token_hash', 'bootstrap_token_plain')",
                [],
            )?;
            tx.commit()?;
        }
        Ok(self.ensure_bootstrap_token()?.unwrap_or_default())
    }

    pub fn verify_bootstrap_token(&self, provided: &str) -> Result<bool> {
        let trimmed = provided.trim();
        if trimmed.is_empty() {
            return Ok(false);
        }
        let conn = self.conn.lock();
        let expected_hash: Option<String> = conn
            .query_row(
                "SELECT value FROM meta WHERE key = 'bootstrap_token_hash'",
                [],
                |r| r.get(0),
            )
            .optional()?;
        let Some(exp) = expected_hash else {
            return Ok(false);
        };
        let provided_hash = sha256_hex(trimmed.as_bytes());
        Ok(bool::from(exp.as_bytes().ct_eq(provided_hash.as_bytes())))
    }

    pub fn clear_bootstrap_token(&self) -> Result<()> {
        let conn = self.conn.lock();
        conn.execute(
            "DELETE FROM meta WHERE key IN ('bootstrap_token_hash', 'bootstrap_token_plain')",
            [],
        )?;
        Ok(())
    }

    pub fn get_or_create_user_handle(&self) -> Result<String> {
        let mut conn = self.conn.lock();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        if let Some(existing) = tx
            .query_row(
                "SELECT value FROM meta WHERE key = 'user_handle'",
                [],
                |r| r.get(0),
            )
            .optional()?
        {
            tx.commit()?;
            return Ok(existing);
        }
        let mut raw = [0u8; 16];
        rand::thread_rng().fill_bytes(&mut raw);
        let handle = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(raw);
        tx.execute(
            "INSERT INTO meta (key, value) VALUES ('user_handle', ?1)",
            params![handle],
        )?;
        tx.commit()?;
        Ok(handle)
    }

    pub fn is_initialized(&self) -> Result<bool> {
        let conn = self.conn.lock();
        let count: i64 = conn.query_row("SELECT COUNT(*) FROM passkeys", [], |r| r.get(0))?;
        Ok(count > 0)
    }

    pub fn list_passkeys(&self) -> Result<Vec<PasskeyRow>> {
        let conn = self.conn.lock();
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
        let conn = self.conn.lock();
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

    /// Atomically inserts the very first Passkey and clears the bootstrap token inside a single
    /// `IMMEDIATE` transaction, eliminating bootstrap registration races. Returns `Ok(false)` if
    /// another passkey was already registered.
    pub fn insert_first_passkey_atomic(&self, row: &PasskeyRow) -> Result<bool> {
        let mut conn = self.conn.lock();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let count: i64 = tx.query_row("SELECT COUNT(*) FROM passkeys", [], |r| r.get(0))?;
        if count > 0 {
            return Ok(false);
        }
        tx.execute(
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
        tx.execute(
            "DELETE FROM meta WHERE key IN ('bootstrap_token_hash', 'bootstrap_token_plain')",
            [],
        )?;
        tx.commit()?;
        Ok(true)
    }

    pub fn insert_passkey(&self, row: &PasskeyRow) -> Result<()> {
        let conn = self.conn.lock();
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

    /// Conditional CAS update of WebAuthn `sign_count`. Allows `0 -> 0` for synced passkeys
    /// (iCloud Keychain / 1Password / Google Password Manager) while atomically rejecting
    /// concurrent replay of non-zero counters.
    pub fn touch_passkey(&self, cred_id: &str, sign_count: u32) -> Result<bool> {
        let conn = self.conn.lock();
        let now = Utc::now().timestamp();
        let updated = conn.execute(
            "UPDATE passkeys SET sign_count = ?1, last_used_at = ?2 \
             WHERE credential_id = ?3 AND (sign_count < ?1 OR (sign_count = 0 AND ?1 = 0))",
            params![sign_count as i64, now, cred_id],
        )?;
        Ok(updated > 0)
    }

    /// Deletes a passkey (never the last remaining passkey) and revokes all admin sessions
    /// originally issued using that passkey in a single atomic transaction.
    pub fn delete_passkey(&self, cred_id: &str) -> Result<bool> {
        let mut conn = self.conn.lock();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let count: i64 = tx.query_row("SELECT COUNT(*) FROM passkeys", [], |r| r.get(0))?;
        if count <= 1 {
            return Ok(false);
        }
        let changed = tx.execute(
            "DELETE FROM passkeys WHERE credential_id = ?1",
            params![cred_id],
        )?;
        if changed > 0 {
            tx.execute(
                "DELETE FROM admin_sessions WHERE credential_id = ?1",
                params![cred_id],
            )?;
        }
        tx.commit()?;
        Ok(changed > 0)
    }

    pub fn create_admin_session(&self, credential_id: &str) -> Result<String> {
        let mut raw = [0u8; 32];
        rand::thread_rng().fill_bytes(&mut raw);
        let token = hex::encode(raw);
        let hash = sha256_hex(token.as_bytes());
        let now = Utc::now().timestamp();
        let expires = now + 7 * 86400;
        let conn = self.conn.lock();
        let _ = conn.execute(
            "DELETE FROM admin_sessions WHERE expires_at <= ?1",
            params![now],
        );
        conn.execute(
            "INSERT INTO admin_sessions (token_hash, expires_at, credential_id) VALUES (?1, ?2, ?3)",
            params![hash, expires, credential_id],
        )?;
        Ok(token)
    }

    pub fn verify_admin_session(&self, token: &str) -> Result<bool> {
        let hash = sha256_hex(token.as_bytes());
        let now = Utc::now().timestamp();
        let conn = self.conn.lock();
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
        let hash = sha256_hex(token.as_bytes());
        let conn = self.conn.lock();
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
    ) -> Result<std::result::Result<EnrollmentRow, EnrollCreateError>> {
        let mut id_raw = [0u8; 16];
        rand::thread_rng().fill_bytes(&mut id_raw);
        let enrollment_id = hex::encode(id_raw);
        let code = generate_verification_code();
        let now = Utc::now().timestamp();
        let expires_at = now + 600;
        let clean_name = sanitize_display_name(display_name, "nyaterminal-client");

        let mut conn = self.conn.lock();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let _ = tx.execute(
            "DELETE FROM enrollments WHERE status = 'pending' AND expires_at <= ?1",
            params![now],
        );
        let pending_count: i64 = tx.query_row(
            "SELECT COUNT(*) FROM enrollments WHERE status = 'pending'",
            [],
            |r| r.get(0),
        )?;
        if pending_count >= MAX_PENDING_ENROLLMENTS {
            return Ok(Err(EnrollCreateError::TooManyPending));
        }
        tx.execute(
            "INSERT INTO enrollments (enrollment_id, node_id, display_name, ed25519_pubkey, x25519_pubkey, verification_code, platform, cap_host, cap_client, status, expires_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, 'pending', ?10)",
            params![
                enrollment_id,
                node_id.as_str(),
                clean_name,
                hex::encode(ed25519),
                hex::encode(x25519),
                code,
                platform_to_str(platform),
                capabilities.host as i64,
                capabilities.client as i64,
                expires_at
            ],
        )?;
        tx.commit()?;
        Ok(Ok(EnrollmentRow {
            enrollment_id,
            node_id: node_id.0.clone(),
            display_name: clean_name,
            ed25519_pubkey: ed25519,
            x25519_pubkey: x25519,
            fingerprint: pubkey_fingerprint(&ed25519),
            dual_fingerprint: dual_pubkey_fingerprint(&ed25519, &x25519),
            verification_code: code,
            platform,
            capabilities,
            status: EnrollStatusKind::Pending,
            expires_at,
        }))
    }

    pub fn get_enrollment(&self, enrollment_id: &str) -> Result<Option<EnrollmentRow>> {
        let conn = self.conn.lock();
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
        let conn = self.conn.lock();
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
    ) -> Result<std::result::Result<Option<NodeInfo>, DecideEnrollmentError>> {
        let now = Utc::now().timestamp();
        let mut conn = self.conn.lock();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let row = tx
            .query_row(
                "SELECT enrollment_id, node_id, display_name, ed25519_pubkey, x25519_pubkey, verification_code, platform, cap_host, cap_client, status, expires_at FROM enrollments WHERE enrollment_id = ?1",
                params![enrollment_id],
                row_to_enrollment,
            )
            .optional()?;
        let Some(enr) = row.map(apply_expiry) else {
            return Ok(Ok(None));
        };
        if !matches!(enr.status, EnrollStatusKind::Pending) {
            return Ok(Ok(None));
        }
        if !approve {
            tx.execute(
                "UPDATE enrollments SET status = 'rejected' WHERE enrollment_id = ?1 AND status = 'pending'",
                params![enrollment_id],
            )?;
            tx.commit()?;
            return Ok(Ok(None));
        }

        let ed_hex = hex::encode(enr.ed25519_pubkey);
        let x_hex = hex::encode(enr.x25519_pubkey);

        // Never allow an enrollment approval to overwrite an existing node_id with mismatched keys!
        let existing_keys: Option<(String, String)> = tx
            .query_row(
                "SELECT ed25519_pubkey, x25519_pubkey FROM approved_nodes WHERE node_id = ?1",
                params![enr.node_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        if let Some((cur_ed, cur_x)) = existing_keys
            && (cur_ed != ed_hex || cur_x != x_hex)
        {
            return Ok(Err(DecideEnrollmentError::KeyConflict));
        }

        let changed = tx.execute(
            "UPDATE enrollments SET status = 'approved' WHERE enrollment_id = ?1 AND status = 'pending' AND expires_at > ?2",
            params![enrollment_id, now],
        )?;
        if changed == 0 {
            return Ok(Ok(None));
        }
        let name = sanitize_display_name(
            custom_name.as_deref().unwrap_or(&enr.display_name),
            &enr.display_name,
        );
        let labels_map = sanitize_labels(labels.unwrap_or_default());
        let pub_eps = sanitize_endpoints(public_endpoints.unwrap_or_default());
        tx.execute(
            "INSERT INTO approved_nodes (node_id, display_name, ed25519_pubkey, x25519_pubkey, platform, cap_host, cap_client, last_seen_unix, public_endpoints_json, labels_json)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
             ON CONFLICT(node_id) DO UPDATE SET
               display_name = excluded.display_name,
               platform = excluded.platform,
               cap_host = excluded.cap_host,
               cap_client = excluded.cap_client,
               last_seen_unix = excluded.last_seen_unix,
               public_endpoints_json = excluded.public_endpoints_json,
               labels_json = excluded.labels_json",
            params![
                enr.node_id,
                name,
                ed_hex,
                x_hex,
                platform_to_str(enr.platform),
                enr.capabilities.host as i64,
                enr.capabilities.client as i64,
                now,
                serde_json::to_string(&pub_eps)?,
                serde_json::to_string(&labels_map)?
            ],
        )?;
        tx.commit()?;
        Ok(Ok(Some(NodeInfo {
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
        })))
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
        let token_hash = sha256_hex(plain_token.as_bytes());
        let now = Utc::now().timestamp();
        let max_uses = max_uses.clamp(1, 1000);
        let ttl_secs = ttl_secs.clamp(60, 30 * 86400);
        let expires_at = now + ttl_secs;
        let clean_name = display_name
            .map(|s| s.trim().chars().take(128).collect::<String>())
            .filter(|s| !s.is_empty());
        let clean_label: String = label.trim().chars().take(128).collect();
        let clean_labels = sanitize_labels(labels);
        let clean_eps = sanitize_endpoints(public_endpoints);

        let conn = self.conn.lock();
        conn.execute(
            "INSERT INTO join_tokens (token_id, token_hash, label, display_name, labels_json, public_endpoints_json, max_uses, used_count, expires_at, created_at, revoked)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 0, ?8, ?9, 0)",
            params![
                token_id,
                token_hash,
                clean_label,
                clean_name,
                serde_json::to_string(&clean_labels)?,
                serde_json::to_string(&clean_eps)?,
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
                labels: clean_labels,
                public_endpoints: clean_eps,
                max_uses,
                used_count: 0,
                expires_at,
                created_at: now,
                revoked: false,
            },
        ))
    }

    pub fn list_join_tokens(&self) -> Result<Vec<JoinTokenRow>> {
        let now = Utc::now().timestamp();
        let conn = self.conn.lock();
        let mut stmt = conn.prepare(
            "SELECT token_id, label, display_name, labels_json, public_endpoints_json, max_uses, used_count, expires_at, created_at, revoked
             FROM join_tokens
             ORDER BY (revoked = 0 AND expires_at > ?1 AND used_count < max_uses) DESC, created_at DESC
             LIMIT 100",
        )?;
        let rows = stmt
            .query_map(params![now], row_to_join_token)?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    pub fn revoke_join_token(&self, token_id: &str) -> Result<bool> {
        let conn = self.conn.lock();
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
        let provided_hash = sha256_hex(trimmed.as_bytes());
        let now = Utc::now().timestamp();
        let mut conn = self.conn.lock();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;

        struct JoinTokenLookup {
            token_id: String,
            stored_hash: String,
            preset_name: Option<String>,
            labels_json: String,
            pub_json: String,
            max_uses: i64,
            used_count: i64,
            expires_at: i64,
            revoked: i64,
        }

        let found: Option<JoinTokenLookup> = tx
            .query_row(
                "SELECT token_id, token_hash, display_name, labels_json, public_endpoints_json, max_uses, used_count, expires_at, revoked
                 FROM join_tokens WHERE token_hash = ?1",
                params![provided_hash],
                |r| {
                    Ok(JoinTokenLookup {
                        token_id: r.get(0)?,
                        stored_hash: r.get(1)?,
                        preset_name: r.get(2)?,
                        labels_json: r.get(3)?,
                        pub_json: r.get(4)?,
                        max_uses: r.get(5)?,
                        used_count: r.get(6)?,
                        expires_at: r.get(7)?,
                        revoked: r.get(8)?,
                    })
                },
            )
            .optional()?;

        let Some(JoinTokenLookup {
            token_id,
            stored_hash,
            preset_name,
            labels_json,
            pub_json,
            max_uses,
            used_count,
            expires_at,
            revoked,
        }) = found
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

        let ed_hex = hex::encode(ed25519);
        let x_hex = hex::encode(x25519);
        // Never overwrite an existing approved node with mismatched public keys!
        let existing_keys: Option<(String, String)> = tx
            .query_row(
                "SELECT ed25519_pubkey, x25519_pubkey FROM approved_nodes WHERE node_id = ?1",
                params![node_id.as_str()],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        if let Some((cur_ed, cur_x)) = existing_keys
            && (cur_ed != ed_hex || cur_x != x_hex)
        {
            return Ok(Err(JoinTokenError::KeyConflict));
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
        let raw_final_name = match preset_name
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(preset) if max_uses == 1 => preset,
            Some(preset) if req_name.is_empty() => preset,
            _ if !req_name.is_empty() => req_name,
            _ => "nyaterminal-host",
        };
        let final_name = sanitize_display_name(raw_final_name, "nyaterminal-host");

        let labels_map: BTreeMap<String, String> =
            sanitize_labels(serde_json::from_str(&labels_json).unwrap_or_default());
        let pub_eps: Vec<String> =
            sanitize_endpoints(serde_json::from_str(&pub_json).unwrap_or_default());
        let version_str: String = version
            .map(str::trim)
            .unwrap_or("")
            .chars()
            .take(64)
            .collect();
        let version_opt = (!version_str.is_empty()).then(|| version_str.clone());

        tx.execute(
            "INSERT INTO approved_nodes (node_id, display_name, ed25519_pubkey, x25519_pubkey, platform, cap_host, cap_client, last_seen_unix, public_endpoints_json, labels_json, last_version)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)
             ON CONFLICT(node_id) DO UPDATE SET
               display_name = excluded.display_name,
               platform = excluded.platform,
               cap_host = excluded.cap_host,
               cap_client = excluded.cap_client,
               last_seen_unix = excluded.last_seen_unix,
               public_endpoints_json = excluded.public_endpoints_json,
               labels_json = excluded.labels_json,
               last_version = CASE WHEN excluded.last_version != '' THEN excluded.last_version ELSE approved_nodes.last_version END",
            params![
                node_id.as_str(),
                final_name,
                ed_hex,
                x_hex,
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
        let conn = self.conn.lock();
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

    pub fn count_approved_nodes(&self) -> Result<usize> {
        let conn = self.conn.lock();
        let count: i64 = conn.query_row("SELECT COUNT(*) FROM approved_nodes", [], |r| r.get(0))?;
        Ok(count.max(0) as usize)
    }

    pub fn list_approved_node_ids(&self) -> Result<HashSet<NodeId>> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare("SELECT node_id FROM approved_nodes")?;
        let ids = stmt
            .query_map([], |r| Ok(NodeId(r.get(0)?)))?
            .collect::<std::result::Result<HashSet<_>, _>>()?;
        Ok(ids)
    }

    pub fn list_approved_nodes(&self) -> Result<Vec<NodeInfo>> {
        Ok(self
            .list_approved_nodes_v4()?
            .into_iter()
            .map(|r| r.info)
            .collect())
    }

    pub fn list_approved_nodes_v4(&self) -> Result<Vec<ApprovedNodeRecord>> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare(
            "SELECT node_id, display_name, ed25519_pubkey, x25519_pubkey, platform, cap_host, cap_client, last_seen_unix, public_endpoints_json, labels_json, last_version, protocol_version, identity_binding_sig
             FROM approved_nodes ORDER BY display_name ASC",
        )?;
        let rows = stmt
            .query_map([], row_to_node_v4)?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    pub fn get_approved_node(&self, node_id: &NodeId) -> Result<Option<NodeInfo>> {
        Ok(self.get_approved_node_v4(node_id)?.map(|r| r.info))
    }

    pub fn get_approved_node_v4(&self, node_id: &NodeId) -> Result<Option<ApprovedNodeRecord>> {
        let conn = self.conn.lock();
        let row = conn
            .query_row(
                "SELECT node_id, display_name, ed25519_pubkey, x25519_pubkey, platform, cap_host, cap_client, last_seen_unix, public_endpoints_json, labels_json, last_version, protocol_version, identity_binding_sig
                 FROM approved_nodes WHERE node_id = ?1",
                params![node_id.as_str()],
                row_to_node_v4,
            )
            .optional()?;
        Ok(row)
    }

    /// Updates non-privileged runtime telemetry on connect. NEVER modifies `cap_host` or
    /// `cap_client` (prevents self-escalation by an approved client node).
    pub fn touch_node_seen(
        &self,
        node_id: &NodeId,
        platform: Platform,
        version: Option<&str>,
        protocol_version: u16,
        identity_binding_sig: Option<&[u8]>,
    ) -> Result<()> {
        let conn = self.conn.lock();
        let now = Utc::now().timestamp();
        let ver_clean = version.map(|v| v.trim().chars().take(64).collect::<String>());
        let sig_hex = identity_binding_sig.map(hex::encode);
        conn.execute(
            "UPDATE approved_nodes
             SET last_seen_unix = ?1,
                 platform = ?2,
                 protocol_version = ?3,
                 last_version = COALESCE(?4, last_version),
                 identity_binding_sig = COALESCE(?5, identity_binding_sig)
             WHERE node_id = ?6",
            params![
                now,
                platform_to_str(platform),
                protocol_version as i64,
                ver_clean,
                sig_hex,
                node_id.as_str()
            ],
        )?;
        Ok(())
    }

    pub fn update_node_config(
        &self,
        node_id: &NodeId,
        display_name: Option<String>,
        public_endpoints: Option<Vec<String>>,
        labels: Option<BTreeMap<String, String>>,
    ) -> Result<Option<NodeInfo>> {
        let mut conn = self.conn.lock();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let Some(mut rec) = tx
            .query_row(
                "SELECT node_id, display_name, ed25519_pubkey, x25519_pubkey, platform, cap_host, cap_client, last_seen_unix, public_endpoints_json, labels_json, last_version, protocol_version, identity_binding_sig
                 FROM approved_nodes WHERE node_id = ?1",
                params![node_id.as_str()],
                row_to_node_v4,
            )
            .optional()?
        else {
            return Ok(None);
        };
        if let Some(name) = display_name {
            rec.info.display_name = sanitize_display_name(&name, &rec.info.display_name);
        }
        if let Some(eps) = public_endpoints {
            rec.info.public_endpoints = sanitize_endpoints(eps);
        }
        if let Some(lbl) = labels {
            rec.info.labels = sanitize_labels(lbl);
        }
        tx.execute(
            "UPDATE approved_nodes SET display_name = ?1, public_endpoints_json = ?2, labels_json = ?3 WHERE node_id = ?4",
            params![
                rec.info.display_name,
                serde_json::to_string(&rec.info.public_endpoints)?,
                serde_json::to_string(&rec.info.labels)?,
                node_id.as_str()
            ],
        )?;
        tx.commit()?;
        Ok(Some(rec.info))
    }

    pub fn patch_node_labels(
        &self,
        node_id: &NodeId,
        patch: &LabelPatch,
    ) -> Result<Option<NodeInfo>> {
        let mut conn = self.conn.lock();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let Some(mut rec) = tx
            .query_row(
                "SELECT node_id, display_name, ed25519_pubkey, x25519_pubkey, platform, cap_host, cap_client, last_seen_unix, public_endpoints_json, labels_json, last_version, protocol_version, identity_binding_sig
                 FROM approved_nodes WHERE node_id = ?1",
                params![node_id.as_str()],
                row_to_node_v4,
            )
            .optional()?
        else {
            return Ok(None);
        };
        if let Err(reason) = patch.validate_for(&rec.info.labels) {
            anyhow::bail!("invalid label patch: {reason}");
        }
        patch.apply(&mut rec.info.labels);
        tx.execute(
            "UPDATE approved_nodes SET labels_json = ?1 WHERE node_id = ?2",
            params![serde_json::to_string(&rec.info.labels)?, node_id.as_str()],
        )?;
        tx.commit()?;
        Ok(Some(rec.info))
    }

    pub fn revoke_node(&self, node_id: &NodeId) -> Result<bool> {
        let conn = self.conn.lock();
        let deleted = conn.execute(
            "DELETE FROM approved_nodes WHERE node_id = ?1",
            params![node_id.as_str()],
        )?;
        Ok(deleted > 0)
    }

    /// Periodic housekeeping removing expired admin sessions, stale enrollments, and old expired/revoked join tokens.
    pub fn cleanup_expired(&self) -> Result<()> {
        let now = Utc::now().timestamp();
        let old_cutoff = now - 86400;
        let token_cutoff = now - 7 * 86400;
        let conn = self.conn.lock();
        conn.execute(
            "DELETE FROM admin_sessions WHERE expires_at <= ?1",
            params![now],
        )?;
        conn.execute(
            "DELETE FROM enrollments WHERE (status = 'pending' AND expires_at <= ?1) OR (status != 'pending' AND expires_at <= ?2)",
            params![now, old_cutoff],
        )?;
        conn.execute(
            "DELETE FROM join_tokens WHERE (expires_at <= ?1) OR (revoked = 1 AND created_at <= ?1)",
            params![token_cutoff],
        )?;
        Ok(())
    }

    pub fn save_verified_manifest_cache(&self, channel: &str, json_blob: &str) -> Result<()> {
        let key = format!("verified_host_manifest_{channel}");
        let conn = self.conn.lock();
        conn.execute(
            "INSERT OR REPLACE INTO meta (key, value) VALUES (?1, ?2)",
            params![key, json_blob],
        )?;
        Ok(())
    }

    pub fn load_verified_manifest_cache(&self, channel: &str) -> Result<Option<String>> {
        let key = format!("verified_host_manifest_{channel}");
        let conn = self.conn.lock();
        let val = conn
            .query_row("SELECT value FROM meta WHERE key = ?1", params![key], |r| {
                r.get(0)
            })
            .optional()?;
        Ok(val)
    }
}

fn run_migrations(conn: &Connection) -> Result<()> {
    let version: i64 = conn.pragma_query_value(None, "user_version", |r| r.get(0))?;
    if version < 1 {
        ensure_column(
            conn,
            "approved_nodes",
            "last_version",
            "TEXT NOT NULL DEFAULT ''",
        )?;
        ensure_column(
            conn,
            "approved_nodes",
            "protocol_version",
            "INTEGER NOT NULL DEFAULT 3",
        )?;
        ensure_column(
            conn,
            "approved_nodes",
            "identity_binding_sig",
            "TEXT NOT NULL DEFAULT ''",
        )?;
        ensure_column(
            conn,
            "admin_sessions",
            "credential_id",
            "TEXT NOT NULL DEFAULT ''",
        )?;
        conn.execute_batch(
            r#"
            CREATE INDEX IF NOT EXISTS idx_enrollments_status_expires ON enrollments(status, expires_at);
            CREATE INDEX IF NOT EXISTS idx_admin_sessions_expires ON admin_sessions(expires_at);
            CREATE INDEX IF NOT EXISTS idx_admin_sessions_cred ON admin_sessions(credential_id);
            CREATE INDEX IF NOT EXISTS idx_join_tokens_created ON join_tokens(created_at DESC);
            "#,
        )?;
        // Migrate any legacy plaintext bootstrap token to hashed form immediately.
        let legacy_plain: Option<String> = conn
            .query_row(
                "SELECT value FROM meta WHERE key = 'bootstrap_token_plain'",
                [],
                |r| r.get(0),
            )
            .optional()?;
        if let Some(plain) = legacy_plain {
            let hash = sha256_hex(plain.as_bytes());
            conn.execute(
                "INSERT OR REPLACE INTO meta (key, value) VALUES ('bootstrap_token_hash', ?1)",
                params![hash],
            )?;
            conn.execute("DELETE FROM meta WHERE key = 'bootstrap_token_plain'", [])?;
        }
        conn.pragma_update(None, "user_version", CURRENT_SCHEMA_VERSION)?;
    }
    Ok(())
}

fn sha256_hex(bytes: &[u8]) -> String {
    hex::encode(Sha256::digest(bytes))
}

fn sanitize_display_name(raw: &str, fallback: &str) -> String {
    let cleaned: String = raw
        .trim()
        .chars()
        .filter(|c| !c.is_control())
        .take(128)
        .collect();
    if cleaned.is_empty() {
        fallback.to_string()
    } else {
        cleaned
    }
}

fn sanitize_labels(labels: BTreeMap<String, String>) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    for (k, v) in labels {
        if out.len() >= MAX_NODE_LABELS {
            break;
        }
        let kt = k.trim();
        let vt = v.trim();
        if kt.is_empty()
            || kt.len() > MAX_LABEL_KEY_BYTES
            || vt.len() > MAX_LABEL_VALUE_BYTES
            || kt.chars().any(|c| c.is_control())
            || vt.chars().any(|c| c.is_control())
        {
            continue;
        }
        out.insert(kt.to_string(), vt.to_string());
    }
    out
}

fn sanitize_endpoints(eps: Vec<String>) -> Vec<String> {
    let mut out = Vec::new();
    for ep in eps {
        if out.len() >= MAX_LAN_ENDPOINTS {
            break;
        }
        let t = ep.trim();
        if t.is_empty() || t.len() > MAX_LAN_ENDPOINT_BYTES || t.chars().any(|c| c.is_control()) {
            continue;
        }
        if !out.iter().any(|existing| existing == t) {
            out.push(t.to_string());
        }
    }
    out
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

fn decode_32_sql(col: usize, hex_str: &str) -> rusqlite::Result<[u8; 32]> {
    decode_32(hex_str).map_err(|e| {
        rusqlite::Error::FromSqlConversionFailure(
            col,
            rusqlite::types::Type::Text,
            Box::new(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                format!("corrupt 32-byte pubkey hex in column {col}: {e}"),
            )),
        )
    })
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

fn row_to_node_v4(r: &rusqlite::Row<'_>) -> rusqlite::Result<ApprovedNodeRecord> {
    let ed_hex: String = r.get(2)?;
    let x_hex: String = r.get(3)?;
    let plat_str: String = r.get(4)?;
    let pub_json: String = r.get(8)?;
    let lbl_json: String = r.get(9)?;
    let ver: String = r.get(10)?;
    let proto_v: i64 = r.get(11)?;
    let bind_sig_hex: String = r.get(12)?;

    let ed = decode_32_sql(2, &ed_hex)?;
    let x = decode_32_sql(3, &x_hex)?;
    let identity_binding_sig = if bind_sig_hex.trim().is_empty() {
        Vec::new()
    } else {
        hex::decode(bind_sig_hex.trim()).unwrap_or_default()
    };

    Ok(ApprovedNodeRecord {
        info: NodeInfo {
            node_id: NodeId(r.get(0)?),
            display_name: r.get(1)?,
            ed25519_pubkey: ed,
            x25519_pubkey: x,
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
        },
        protocol_version: proto_v.clamp(3, u16::MAX as i64) as u16,
        identity_binding_sig,
    })
}

fn row_to_enrollment(r: &rusqlite::Row<'_>) -> rusqlite::Result<EnrollmentRow> {
    let ed_hex: String = r.get(3)?;
    let x_hex: String = r.get(4)?;
    let ed = decode_32_sql(3, &ed_hex)?;
    let x = decode_32_sql(4, &x_hex)?;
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
        dual_fingerprint: dual_pubkey_fingerprint(&ed, &x),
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

#[cfg(test)]
mod tests {
    use super::*;
    use nyaterminal_crypto::NodeIdentity;

    fn temp_db() -> (std::path::PathBuf, RelayDb) {
        let dir =
            std::env::temp_dir().join(format!("nyaterminal-relay-db-test-{}", ulid::Ulid::new()));
        let db = RelayDb::open(&dir.join("relay.sqlite")).unwrap();
        (dir, db)
    }

    #[test]
    fn bootstrap_token_hashed_first_passkey_atomic_and_session_revocation() {
        let (dir, db) = temp_db();
        let tok = db.ensure_bootstrap_token().unwrap().unwrap();
        assert!(db.verify_bootstrap_token(&tok).unwrap());
        assert!(!db.verify_bootstrap_token("wrong-token").unwrap());

        // Ensure plaintext token is NOT stored in SQLite meta table.
        {
            let conn = db.conn.lock();
            let plain: Option<String> = conn
                .query_row(
                    "SELECT value FROM meta WHERE key = 'bootstrap_token_plain'",
                    [],
                    |r| r.get(0),
                )
                .optional()
                .unwrap();
            assert!(plain.is_none());
        }

        let pk1 = PasskeyRow {
            credential_id: "cred-1".into(),
            label: "Primary".into(),
            alg: -7,
            public_key: vec![1, 2, 3],
            sign_count: 0,
            created_at: 100,
            last_used_at: 100,
        };
        assert!(db.insert_first_passkey_atomic(&pk1).unwrap());
        // Second concurrent first-passkey registration MUST fail atomically!
        let pk2 = PasskeyRow {
            credential_id: "cred-2".into(),
            label: "Backup".into(),
            alg: -7,
            public_key: vec![4, 5, 6],
            sign_count: 5,
            created_at: 101,
            last_used_at: 101,
        };
        assert!(!db.insert_first_passkey_atomic(&pk2).unwrap());
        // Bootstrap token must be cleared now.
        assert!(!db.verify_bootstrap_token(&tok).unwrap());

        // Synced passkey 0 -> 0 CAS succeeds, non-zero replay fails!
        assert!(db.touch_passkey("cred-1", 0).unwrap());
        db.insert_passkey(&pk2).unwrap();
        assert!(!db.touch_passkey("cred-2", 5).unwrap());
        assert!(db.touch_passkey("cred-2", 6).unwrap());
        assert!(!db.touch_passkey("cred-2", 6).unwrap());

        // Deleting cred-2 revokes sessions bound to cred-2 while keeping cred-1's session.
        let s1 = db.create_admin_session("cred-1").unwrap();
        let s2 = db.create_admin_session("cred-2").unwrap();
        assert!(db.verify_admin_session(&s1).unwrap());
        assert!(db.verify_admin_session(&s2).unwrap());
        assert!(db.delete_passkey("cred-2").unwrap());
        assert!(db.verify_admin_session(&s1).unwrap());
        assert!(!db.verify_admin_session(&s2).unwrap());
        // Cannot delete last passkey.
        assert!(!db.delete_passkey("cred-1").unwrap());

        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn key_conflict_and_capability_immutability() {
        let (dir, db) = temp_db();
        let node = NodeIdentity::generate();
        let attacker = NodeIdentity::generate();

        let (tok, _) = db
            .create_join_token(
                "t".into(),
                Some("host-a".into()),
                BTreeMap::new(),
                vec![],
                2,
                600,
            )
            .unwrap();
        let approved = db
            .consume_join_token_and_approve(
                &tok,
                node.node_id(),
                "host-a",
                node.ed25519_pubkey(),
                node.x25519_pubkey(),
                Platform::Linux,
                Capabilities {
                    host: false,
                    client: true,
                },
                Some("0.4.0"),
            )
            .unwrap()
            .unwrap();
        assert!(!approved.capabilities.host && approved.capabilities.client);

        // Attempting to overwrite same node_id with a different X25519 key must return KeyConflict!
        let conflict = db
            .consume_join_token_and_approve(
                &tok,
                node.node_id(),
                "hijack",
                node.ed25519_pubkey(),
                attacker.x25519_pubkey(),
                Platform::Linux,
                Capabilities {
                    host: true,
                    client: true,
                },
                Some("0.4.0"),
            )
            .unwrap();
        assert_eq!(conflict.unwrap_err(), JoinTokenError::KeyConflict);

        // touch_node_seen updates version/proto/binding sig WITHOUT modifying capabilities.
        let bind_sig = node.identity_binding_sig();
        db.touch_node_seen(
            node.node_id(),
            Platform::MacOS,
            Some("0.4.1"),
            4,
            Some(&bind_sig),
        )
        .unwrap();
        let rec = db.get_approved_node_v4(node.node_id()).unwrap().unwrap();
        assert!(!rec.info.capabilities.host);
        assert!(rec.info.capabilities.client);
        assert_eq!(rec.protocol_version, 4);
        assert_eq!(rec.identity_binding_sig, bind_sig);
        assert_eq!(rec.info.version.as_deref(), Some("0.4.1"));

        let _ = std::fs::remove_dir_all(dir);
    }
}
