//! Connections: DNS → TCP (optionally pinned to an interface with
//! `IP_BOUND_IF` / `IPV6_BOUND_IF`) → optional TLS (rustls with the platform
//! verifier, i.e. the macOS system trust store) → hyper HTTP/1.1.
//!
//! HTTP/1.1 only, on purpose: one worker = one TCP connection, the same model
//! aria2 and curl use. (URLSession may multiplex workers over HTTP/2 or try
//! HTTP/3 — see the benchmark README's fairness notes.)

use std::net::SocketAddr;
use std::num::NonZeroU32;
use std::sync::{Arc, Mutex, OnceLock};

use anyhow::{anyhow, bail, Context as _};
use bytes::Bytes;
use http_body_util::Empty;
use hyper::client::conn::http1::SendRequest;
use hyper::Uri;
use hyper_util::rt::TokioIo;
use socket2::{Domain, Protocol, Socket, Type};
use tokio::net::TcpSocket;

pub type Sender = SendRequest<Empty<Bytes>>;

/// A network link a connection may be pinned to.
#[derive(Debug, Clone)]
pub struct Link {
    pub name: String,
    /// `None` = let the routing table decide (default route).
    pub ifindex: Option<NonZeroU32>,
}

impl Link {
    pub fn default_route() -> Self {
        Link { name: "default".into(), ifindex: None }
    }

    /// Resolves a BSD interface name (`en0`) to its index.
    pub fn named(name: &str) -> anyhow::Result<Self> {
        let c = std::ffi::CString::new(name)?;
        let idx = unsafe { libc::if_nametoindex(c.as_ptr()) };
        let ifindex = NonZeroU32::new(idx).ok_or_else(|| anyhow!("no such interface: {name}"))?;
        Ok(Link { name: name.into(), ifindex: Some(ifindex) })
    }
}

#[derive(Debug, Clone)]
pub struct Target {
    pub uri: Uri,
    pub host: String,
    pub port: u16,
    pub tls: bool,
}

impl Target {
    pub fn parse(url: &str) -> anyhow::Result<Self> {
        let uri: Uri = url.parse().context("bad URL")?;
        let tls = match uri.scheme_str() {
            Some("https") => true,
            Some("http") => false,
            _ => bail!("only http(s) URLs are supported"),
        };
        let host = uri.host().ok_or_else(|| anyhow!("URL has no host"))?.trim_matches(['[', ']']).to_string();
        let port = uri.port_u16().unwrap_or(if tls { 443 } else { 80 });
        Ok(Target { uri, host, port, tls })
    }

    /// `Host` header value.
    pub fn authority(&self) -> String {
        self.uri.authority().map(|a| a.to_string()).unwrap_or_else(|| self.host.clone())
    }

    pub fn path_and_query(&self) -> String {
        self.uri.path_and_query().map(|p| p.to_string()).unwrap_or_else(|| "/".into())
    }
}

fn tls_config() -> anyhow::Result<Arc<rustls::ClientConfig>> {
    static CFG: OnceLock<Arc<rustls::ClientConfig>> = OnceLock::new();
    if let Some(c) = CFG.get() {
        return Ok(c.clone());
    }
    // ring is deprecated in favour of aws-lc-rs in recent rustls; kept for a
    // dependency-light build. Both use the ARMv8 AES/PMULL instructions.
    #[allow(deprecated)]
    let _ = rustls::crypto::ring::default_provider().install_default();
    use rustls_platform_verifier::ConfigVerifierExt;
    let mut cfg = rustls::ClientConfig::with_platform_verifier()?;
    cfg.alpn_protocols = vec![b"http/1.1".to_vec()];
    Ok(CFG.get_or_init(|| Arc::new(cfg)).clone())
}

/// Resolves the target, preferring IPv4 (matches what a v4-bound interface can reach).
pub async fn resolve(target: &Target) -> anyhow::Result<Vec<SocketAddr>> {
    let mut addrs: Vec<SocketAddr> = tokio::net::lookup_host((target.host.as_str(), target.port)).await?.collect();
    addrs.sort_by_key(|a| if a.is_ipv4() { 0 } else { 1 });
    if addrs.is_empty() {
        bail!("{} did not resolve", target.host);
    }
    Ok(addrs)
}

/// Opens a TCP stream to `addr`, pinned to `link` when it names an interface.
pub async fn connect_tcp(addr: SocketAddr, link: &Link) -> anyhow::Result<tokio::net::TcpStream> {
    let domain = if addr.is_ipv4() { Domain::IPV4 } else { Domain::IPV6 };
    let sock = Socket::new(domain, Type::STREAM, Some(Protocol::TCP))?;
    if let Some(idx) = link.ifindex {
        // macOS: setsockopt(IP_BOUND_IF / IPV6_BOUND_IF). Every packet of this
        // socket leaves through that interface regardless of the routing table.
        if addr.is_ipv4() {
            sock.bind_device_by_index_v4(Some(idx))
        } else {
            sock.bind_device_by_index_v6(Some(idx))
        }
        .with_context(|| format!("IP_BOUND_IF {}", link.name))?;
    }
    sock.set_nonblocking(true)?;
    sock.set_tcp_nodelay(true)?;
    let std_stream: std::net::TcpStream = sock.into();
    let stream = TcpSocket::from_std_stream(std_stream).connect(addr).await?;
    Ok(stream)
}

/// Opens an HTTP/1.1 connection over `link` and spawns its driver task.
pub async fn connect(target: &Target, addrs: &[SocketAddr], link: &Link) -> anyhow::Result<Sender> {
    let mut last_err = None;
    for addr in addrs {
        match connect_tcp(*addr, link).await {
            Ok(tcp) => {
                return if target.tls {
                    let connector = tokio_rustls::TlsConnector::from(tls_config()?);
                    let name = rustls::pki_types::ServerName::try_from(target.host.clone())?;
                    let tls = connector.connect(name, tcp).await?;
                    handshake(tls).await
                } else {
                    handshake(tcp).await
                };
            }
            Err(e) => last_err = Some(e),
        }
    }
    Err(last_err.unwrap_or_else(|| anyhow!("no addresses")))
}

async fn handshake<T>(io: T) -> anyhow::Result<Sender>
where
    T: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    let (sender, conn) = hyper::client::conn::http1::Builder::new()
        .max_buf_size(1 << 20)
        .handshake(TokioIo::new(io))
        .await?;
    tokio::spawn(async move {
        let _ = conn.await;
    });
    Ok(sender)
}

/// Keep-alive pool for one link. A connection goes back only after its
/// response body was read to the end (hyper enforces framing).
#[derive(Default)]
pub struct Pool {
    idle: Mutex<Vec<Sender>>,
}

impl Pool {
    pub fn take(&self) -> Option<Sender> {
        let mut idle = self.idle.lock().unwrap();
        while let Some(s) = idle.pop() {
            if !s.is_closed() {
                return Some(s);
            }
        }
        None
    }

    pub fn put(&self, s: Sender) {
        if !s.is_closed() {
            self.idle.lock().unwrap().push(s);
        }
    }
}
