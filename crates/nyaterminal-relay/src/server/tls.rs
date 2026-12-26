use super::RelayConfig;
use axum::Router;
use axum::extract::ConnectInfo;
use nyaterminal_transport::generate_self_signed_cert;
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;
use tokio::net::TcpListener;
use tokio::sync::Semaphore;
use tokio_util::sync::CancellationToken;
use tracing::warn;

const MAX_CONCURRENT_CONNECTIONS: usize = 1024;
const TLS_HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
const HTTP1_HEADER_READ_TIMEOUT: Duration = Duration::from_secs(10);

pub fn load_or_generate_certs(
    cfg: &RelayConfig,
    rp_id: &str,
    addr: SocketAddr,
) -> anyhow::Result<(Vec<CertificateDer<'static>>, PrivateKeyDer<'static>)> {
    match (&cfg.tls_cert_pem, &cfg.tls_key_pem) {
        (Some(cert_path), Some(key_path)) => {
            let cert_pem = std::fs::read(cert_path)?;
            let key_pem = std::fs::read(key_path)?;
            let certs = pem_to_certs(&cert_pem)?;
            let key = pem_to_key(&key_pem)?;
            Ok((certs, key))
        }
        (Some(_), None) | (None, Some(_)) => {
            anyhow::bail!(
                "half-configured TLS: both --tls-cert and --tls-key must be provided together"
            );
        }
        (None, None) => {
            let sans = vec![
                rp_id.to_string(),
                "localhost".into(),
                "127.0.0.1".into(),
                addr.ip().to_string(),
            ];
            generate_self_signed_cert(sans).map_err(|e| anyhow::anyhow!(e))
        }
    }
}

pub fn pem_to_certs(pem: &[u8]) -> anyhow::Result<Vec<CertificateDer<'static>>> {
    let certs: Vec<CertificateDer<'static>> = CertificateDer::pem_slice_iter(pem)
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| anyhow::anyhow!("failed parsing certificate PEM: {e}"))?;
    anyhow::ensure!(!certs.is_empty(), "no certificates found in PEM");
    Ok(certs)
}

pub fn pem_to_key(pem: &[u8]) -> anyhow::Result<PrivateKeyDer<'static>> {
    PrivateKeyDer::from_pem_slice(pem)
        .map_err(|e| anyhow::anyhow!("no supported private key found in PEM: {e}"))
}

async fn serve_hyper_connection<IO>(
    io: IO,
    peer: SocketAddr,
    app: Router,
    conn_shutdown: CancellationToken,
) where
    IO: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    use hyper::body::Incoming;
    use hyper_util::rt::{TokioExecutor, TokioIo, TokioTimer};
    use hyper_util::server::conn::auto::Builder;
    use tower::Service;

    let io = TokioIo::new(io);
    let service = hyper::service::service_fn(move |mut req: hyper::Request<Incoming>| {
        let mut svc = app.clone();
        // Manually inject `ConnectInfo<SocketAddr>` so Axum handlers receive the real
        // TCP peer address identically to `into_make_service_with_connect_info`.
        req.extensions_mut().insert(ConnectInfo(peer));
        async move { svc.call(req).await }
    });
    let mut builder = Builder::new(TokioExecutor::new());
    builder
        .http1()
        .timer(TokioTimer::new())
        .header_read_timeout(HTTP1_HEADER_READ_TIMEOUT);
    let conn = builder.serve_connection_with_upgrades(io, service);
    tokio::pin!(conn);
    tokio::select! {
        _ = conn_shutdown.cancelled() => {
            conn.as_mut().graceful_shutdown();
            let _ = tokio::time::timeout(Duration::from_secs(2), conn).await;
        }
        _ = &mut conn => {}
    }
}

pub async fn serve_http_axum(listener: TcpListener, app: Router, shutdown: CancellationToken) {
    let conn_sem = Arc::new(Semaphore::new(MAX_CONCURRENT_CONNECTIONS));

    loop {
        let accept_res = tokio::select! {
            _ = shutdown.cancelled() => break,
            res = listener.accept() => res,
        };
        let (stream, peer) = match accept_res {
            Ok(v) => v,
            Err(e) => {
                warn!("http listener accept error: {e}");
                tokio::time::sleep(Duration::from_millis(50)).await;
                continue;
            }
        };
        let Ok(permit) = conn_sem.clone().try_acquire_owned() else {
            warn!(%peer, "rejecting HTTP connection: concurrent connection limit ({MAX_CONCURRENT_CONNECTIONS}) reached");
            drop(stream);
            continue;
        };

        let app = app.clone();
        let conn_shutdown = shutdown.clone();
        tokio::spawn(async move {
            let _permit = permit;
            serve_hyper_connection(stream, peer, app, conn_shutdown).await;
        });
    }
}

pub async fn serve_tls_axum(
    listener: TcpListener,
    acceptor: tokio_rustls::TlsAcceptor,
    app: Router,
    shutdown: CancellationToken,
) {
    let conn_sem = Arc::new(Semaphore::new(MAX_CONCURRENT_CONNECTIONS));

    loop {
        let accept_res = tokio::select! {
            _ = shutdown.cancelled() => break,
            res = listener.accept() => res,
        };
        let (stream, peer) = match accept_res {
            Ok(v) => v,
            Err(e) => {
                warn!("tls listener accept error: {e}");
                tokio::time::sleep(Duration::from_millis(50)).await;
                continue;
            }
        };
        let Ok(permit) = conn_sem.clone().try_acquire_owned() else {
            warn!(%peer, "rejecting TLS connection: concurrent connection limit ({MAX_CONCURRENT_CONNECTIONS}) reached");
            drop(stream);
            continue;
        };

        let acceptor = acceptor.clone();
        let app = app.clone();
        let conn_shutdown = shutdown.clone();
        tokio::spawn(async move {
            let _permit = permit;
            let Ok(Ok(tls_stream)) =
                tokio::time::timeout(TLS_HANDSHAKE_TIMEOUT, acceptor.accept(stream)).await
            else {
                return;
            };
            serve_hyper_connection(tls_stream, peer, app, conn_shutdown).await;
        });
    }
}
