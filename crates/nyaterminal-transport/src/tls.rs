use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{CryptoProvider, verify_tls12_signature, verify_tls13_signature};
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, ServerName, UnixTime};
use rustls::{
    ClientConfig, DigitallySignedStruct, Error as TlsError, ServerConfig, SignatureScheme,
};
use sha2::{Digest, Sha256};
use std::sync::{Arc, Once};
use subtle::ConstantTimeEq;

static CRYPTO_INIT: Once = Once::new();

#[allow(deprecated)]
pub fn crypto_provider() -> Arc<CryptoProvider> {
    Arc::new(rustls::crypto::ring::default_provider())
}

#[allow(deprecated)]
pub fn ensure_crypto_provider() {
    CRYPTO_INIT.call_once(|| {
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
}

/// TLS server certificate trust policy for client connections (WSS relay / custom endpoints).
///
/// NOTE: Default roots use `webpki-roots` (pure Rust, zero OS keychain dependency). Enterprise
/// private CAs and self-signed relays should use `CustomCaPem` or `PinnedSha256` rather than
/// `InsecureSkipCertOnly`.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub enum TlsTrustMode {
    /// Standard Mozilla WebPKI root certificates.
    #[default]
    DefaultRoots,
    /// Mozilla WebPKI roots plus one or more PEM-encoded custom CA certificates.
    CustomCaPem(Vec<u8>),
    /// Pin the exact SHA-256 digest of the server's leaf X.509 DER certificate.
    PinnedSha256([u8; 32]),
    /// Skip certificate chain/hostname verification (still verifies TLS 1.2/1.3 handshake signatures!).
    InsecureSkipCertOnly,
}

/// Generates a self-signed TLS certificate valid for <= 365 days (Apple/modern TLS compliant).
#[cfg(feature = "server-tls")]
pub fn generate_self_signed_cert(
    sans: Vec<String>,
) -> Result<(Vec<CertificateDer<'static>>, PrivateKeyDer<'static>), String> {
    use rcgen::{CertificateParams, KeyPair};
    use rustls::pki_types::PrivatePkcs8KeyDer;
    use std::time::{Duration, SystemTime};

    let mut names = sans;
    if names.is_empty() {
        names.push("localhost".into());
        names.push("127.0.0.1".into());
    }
    let mut params = CertificateParams::new(names).map_err(|e| e.to_string())?;
    let now = SystemTime::now();
    params.not_before = now
        .checked_sub(Duration::from_secs(86_400))
        .unwrap_or(now)
        .into();
    params.not_after = (now + Duration::from_secs(364 * 86_400)).into();
    let key_pair = KeyPair::generate().map_err(|e| e.to_string())?;
    let cert = params.self_signed(&key_pair).map_err(|e| e.to_string())?;
    let cert_der = CertificateDer::from(cert.der().to_vec());
    let key_der = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key_pair.serialize_der()));
    Ok((vec![cert_der], key_der))
}

pub fn build_rustls_server_config(
    certs: Vec<CertificateDer<'static>>,
    key: PrivateKeyDer<'static>,
) -> Result<ServerConfig, String> {
    ensure_crypto_provider();
    let mut tls = ServerConfig::builder_with_provider(crypto_provider())
        .with_safe_default_protocol_versions()
        .map_err(|e| e.to_string())?
        .with_no_client_auth()
        .with_single_cert(certs, key)
        .map_err(|e| e.to_string())?;
    tls.alpn_protocols = vec![b"http/1.1".to_vec()];
    Ok(tls)
}

/// Builds a rustls ClientConfig using an explicit [`TlsTrustMode`].
pub fn build_rustls_client_config_with_trust(trust: &TlsTrustMode) -> Result<ClientConfig, String> {
    ensure_crypto_provider();
    let provider = crypto_provider();
    let builder = ClientConfig::builder_with_provider(provider.clone())
        .with_safe_default_protocol_versions()
        .map_err(|e| e.to_string())?;
    let cfg = match trust {
        TlsTrustMode::DefaultRoots => {
            let mut roots = rustls::RootCertStore::empty();
            roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
            builder.with_root_certificates(roots).with_no_client_auth()
        }
        TlsTrustMode::CustomCaPem(pem_bytes) => {
            let mut roots = rustls::RootCertStore::empty();
            roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
            let mut added = 0usize;
            for item in CertificateDer::pem_slice_iter(pem_bytes) {
                let cert = item.map_err(|e| format!("invalid custom CA PEM: {e}"))?;
                roots
                    .add(cert)
                    .map_err(|e| format!("failed to add custom CA certificate: {e}"))?;
                added += 1;
            }
            if added == 0 {
                return Err("custom CA PEM contains no certificates".into());
            }
            builder.with_root_certificates(roots).with_no_client_auth()
        }
        TlsTrustMode::PinnedSha256(expected) => builder
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(PinnedCertVerifier {
                expected_sha256: *expected,
                provider,
            }))
            .with_no_client_auth(),
        TlsTrustMode::InsecureSkipCertOnly => builder
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(SkipCertOnlyVerifier { provider }))
            .with_no_client_auth(),
    };
    Ok(cfg)
}

/// Backward-compatible helper mapping a boolean to `DefaultRoots` / `InsecureSkipCertOnly`.
pub fn build_rustls_client_config(insecure_skip_verify: bool) -> Result<ClientConfig, String> {
    let mode = if insecure_skip_verify {
        TlsTrustMode::InsecureSkipCertOnly
    } else {
        TlsTrustMode::DefaultRoots
    };
    build_rustls_client_config_with_trust(&mode)
}

#[derive(Debug)]
struct PinnedCertVerifier {
    expected_sha256: [u8; 32],
    provider: Arc<CryptoProvider>,
}

impl ServerCertVerifier for PinnedCertVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, TlsError> {
        let actual: [u8; 32] = Sha256::digest(end_entity.as_ref()).into();
        if bool::from(actual.ct_eq(&self.expected_sha256)) {
            Ok(ServerCertVerified::assertion())
        } else {
            Err(TlsError::General(format!(
                "server certificate SHA-256 pin mismatch (got {})",
                hex::encode(actual)
            )))
        }
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, TlsError> {
        verify_tls12_signature(
            message,
            cert,
            dss,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, TlsError> {
        verify_tls13_signature(
            message,
            cert,
            dss,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.provider
            .signature_verification_algorithms
            .supported_schemes()
    }
}

/// Skips certificate chain/name checks for local self-signed relays while STILL verifying
/// TLS 1.2/1.3 handshake signatures cryptographically so servers must prove key possession.
#[derive(Debug)]
struct SkipCertOnlyVerifier {
    provider: Arc<CryptoProvider>,
}

impl ServerCertVerifier for SkipCertOnlyVerifier {
    fn verify_server_cert(
        &self,
        _end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, TlsError> {
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, TlsError> {
        verify_tls12_signature(
            message,
            cert,
            dss,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, TlsError> {
        verify_tls13_signature(
            message,
            cert,
            dss,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.provider
            .signature_verification_algorithms
            .supported_schemes()
    }
}

fn is_ignored_virtual_interface(name: &str) -> bool {
    let lower = name.to_lowercase();
    lower.starts_with("docker")
        || lower.starts_with("br-")
        || lower.starts_with("veth")
        || lower.starts_with("virbr")
        || lower.starts_with("cni")
        || lower.starts_with("flannel")
        || lower.starts_with("utun")
        || lower.starts_with("tun")
        || lower.starts_with("bridge")
        || lower.starts_with("vmnet")
        || lower.starts_with("vboxnet")
        || lower.starts_with("podman")
        || lower.starts_with("kube")
}

/// Discovers non-loopback, non-virtual local LAN IPv4 (and routable IPv6 ULA/GUA) addresses
/// formatted with `port`, capped to `MAX_LAN_ENDPOINTS`.
pub fn discover_lan_endpoints(port: u16) -> Vec<String> {
    let Ok(ifaces) = if_addrs::get_if_addrs() else {
        return Vec::new();
    };
    let mut v4_out = Vec::new();
    let mut v6_out = Vec::new();
    for iface in ifaces {
        if iface.is_loopback() || is_ignored_virtual_interface(&iface.name) {
            continue;
        }
        match iface.ip() {
            std::net::IpAddr::V4(v4) => {
                let oct = v4.octets();
                // Skip link-local 169.254.0.0/16 and RFC 2544 / proxy fake-IP 198.18.0.0/15
                if v4.is_link_local() || (oct[0] == 198 && (oct[1] == 18 || oct[1] == 19)) {
                    continue;
                }
                let addr = format!("{v4}:{port}");
                if !v4_out.contains(&addr) {
                    v4_out.push(addr);
                }
            }
            std::net::IpAddr::V6(v6) => {
                // Include non-link-local unicast (ULA fc00::/7 or GUA 2000::/3).
                let seg0 = v6.segments()[0];
                let is_ula = (seg0 & 0xfe00) == 0xfc00;
                let is_gua = (seg0 & 0xe000) == 0x2000;
                if is_ula || is_gua {
                    let addr = format!("[{v6}]:{port}");
                    if !v6_out.contains(&addr) {
                        v6_out.push(addr);
                    }
                }
            }
        }
    }
    v4_out.extend(v6_out);
    v4_out.truncate(nyaterminal_proto::MAX_LAN_ENDPOINTS);
    v4_out
}
