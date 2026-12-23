//! Connections: DNS → TCP (optionally pinned to an interface with
//! `IP_BOUND_IF` / `IPV6_BOUND_IF`) → optional TLS (rustls with the platform
//! verifier, i.e. the macOS system trust store) → hyper HTTP/1.1 or HTTP/2.
//!
//! The protocol is picked by TLS ALPN ([`HttpMode::Auto`]). On HTTP/1.1 one
//! worker is one TCP connection, as with aria2 and curl. On HTTP/2 workers are
//! streams multiplexed over a few shared connections (see [`Pool`]), which is
//! what URLSession does and what keeps hosts with a per-IP connection limit
//! (proof.ovh.net answers 429 beyond ~4) happy. Plain `http://` is always
//! HTTP/1.1: there is no h2c.

use std::net::SocketAddr;
use std::num::NonZeroU32;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use anyhow::{anyhow, bail, Context as _};
use bytes::Bytes;
use http_body_util::Empty;
use hyper::body::Incoming;
use hyper::client::conn::{http1, http2};
use hyper::{Request, Response, Uri};
use hyper_util::rt::{TokioExecutor, TokioIo, TokioTimer};
use socket2::{Domain, Protocol, Socket, Type};
use tokio::net::TcpSocket;

use crate::request::Credential;

/// Which HTTP versions to offer in ALPN.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HttpMode {
    /// Offer `h2` and `http/1.1`; the server picks.
    Auto,
    /// Offer `http/1.1` only (the 2026-12-08 POC behaviour).
    H1,
    /// HTTP/2 without TLS, for tests: plain `http://` servers don't speak it.
    #[doc(hidden)]
    H2Plain,
}

/// A ready-to-use request sender on one connection.
///
/// `H2` is a clone of a shared connection's sender plus a lease: the pool
/// counts outstanding leases to know how many streams a connection carries.
pub enum Sender {
    H1(http1::SendRequest<Empty<Bytes>>),
    H2 { tx: http2::SendRequest<Empty<Bytes>>, _lease: Arc<()> },
}

impl Sender {
    pub fn is_h2(&self) -> bool {
        matches!(self, Sender::H2 { .. })
    }

    pub fn is_closed(&self) -> bool {
        match self {
            Sender::H1(s) => s.is_closed(),
            Sender::H2 { tx, .. } => tx.is_closed(),
        }
    }

    pub async fn ready(&mut self) -> hyper::Result<()> {
        match self {
            Sender::H1(s) => s.ready().await,
            Sender::H2 { tx, .. } => tx.ready().await,
        }
    }

    pub async fn send_request(&mut self, req: Request<Empty<Bytes>>) -> hyper::Result<Response<Incoming>> {
        match self {
            Sender::H1(s) => s.send_request(req).await,
            Sender::H2 { tx, .. } => tx.send_request(req).await,
        }
    }
}

/// A network link a connection may be pinned to.
#[derive(Debug, Clone)]
pub struct Link {
    pub name: String,
    /// `None` = let the routing table decide (default route).
    pub ifindex: Option<NonZeroU32>,
    /// Test links only: every connection goes here, whatever was asked for.
    pub to: Option<SocketAddr>,
}

static TEST_LINKS: Mutex<Vec<(String, SocketAddr)>> = Mutex::new(Vec::new());

/// Makes `name` a link that reaches only `to`, so tests can give an extra
/// link a server of its own without a second network. Process-wide.
#[doc(hidden)]
pub fn set_test_link(name: &str, to: SocketAddr) {
    TEST_LINKS.lock().unwrap().push((name.into(), to));
}

impl Link {
    /// Bound to an interface, unlike the default route.
    pub fn is_pinned(&self) -> bool {
        self.ifindex.is_some() || self.to.is_some()
    }

    pub fn default_route() -> Self {
        Link { name: "default".into(), ifindex: None, to: None }
    }

    /// Resolves a BSD interface name (`en0`) to its index.
    pub fn named(name: &str) -> anyhow::Result<Self> {
        if let Some((_, to)) = TEST_LINKS.lock().unwrap().iter().rev().find(|(n, _)| n == name) {
            return Ok(Link { name: name.into(), ifindex: None, to: Some(*to) });
        }
        let c = std::ffi::CString::new(name)?;
        let idx = unsafe { libc::if_nametoindex(c.as_ptr()) };
        let ifindex = NonZeroU32::new(idx).ok_or_else(|| anyhow!("no such interface: {name}"))?;
        Ok(Link { name: name.into(), ifindex: Some(ifindex), to: None })
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum ProxyKind {
    /// Spoken to in plain text: `CONNECT` for https, the whole URL on the
    /// request line for http.
    #[default]
    Http,
    /// SOCKS version 5 (RFC 1928). Everything goes through a tunnel.
    Socks5,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Proxy {
    pub kind: ProxyKind,
    pub host: String,
    pub port: u16,
    pub login: Option<Login>,
}

/// A proxy's user name and password. Sent only once the proxy asked for Basic
/// (HTTP) or chose a password (SOCKS): neither hides it.
#[derive(Debug, Clone)]
pub struct Login {
    credential: Credential,
    /// The proxy asked for Basic, so every request carries it from now on.
    /// Shared by the copies of this proxy.
    asked: Arc<AtomicBool>,
}

impl Login {
    pub fn new(credential: Credential) -> Self {
        Login { credential, asked: Arc::default() }
    }
}

impl PartialEq for Login {
    fn eq(&self, other: &Self) -> bool {
        self.credential == other.credential
    }
}

impl Eq for Login {}

impl Proxy {
    /// `Proxy-Authorization` for an HTTP proxy that asked for it.
    pub fn authorization(&self) -> Option<String> {
        let login = self.login.as_ref().filter(|l| l.asked.load(Ordering::Acquire))?;
        Some(crate::request::basic(&login.credential.user, &login.credential.password))
    }

    /// What a 407 means: `Ok` to ask again, now with the password. `sent`: the
    /// request carried it already. `offers`: the `Proxy-Authenticate` values.
    pub fn on_refused<'a>(&self, sent: bool, offers: impl IntoIterator<Item = &'a str>) -> Result<(), ProxyRefused> {
        let refused = |why| ProxyRefused { host: self.host.clone(), port: self.port, why };
        let Some(login) = &self.login else { return Err(refused(Refusal::Password)) };
        let basic = offers
            .into_iter()
            .flat_map(|v| v.split(','))
            .any(|v| v.split_whitespace().next().is_some_and(|scheme| scheme.eq_ignore_ascii_case("basic")));
        if !basic {
            return Err(refused(Refusal::Scheme));
        }
        if sent {
            return Err(refused(Refusal::Password));
        }
        login.asked.store(true, Ordering::Release);
        Ok(())
    }
}

/// How to reach a download's servers.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Route {
    /// What to try, in order; `None` = connect directly. The next one is only
    /// for when this one can't be reached. Empty = directly.
    pub proxies: Vec<Option<Proxy>>,
    /// `proxies` were worked out for the download's own server only (the system
    /// settings can differ per address), so the caller is asked about any other
    /// ([`crate::session::Event::RouteNeeded`]): guessing could go around a
    /// proxy the user relies on.
    pub per_origin: bool,
}

/// Nothing answered at the address connected to: the proxy's, or the server's
/// without one.
#[derive(Debug)]
pub struct NotReached;

impl std::fmt::Display for NotReached {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("can't connect")
    }
}

/// The proxy speaks something else, such as SOCKS 4.
#[derive(Debug)]
pub struct ProxyNotUnderstood;

impl std::fmt::Display for ProxyNotUnderstood {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("the proxy doesn't speak SOCKS 5")
    }
}

impl std::error::Error for ProxyNotUnderstood {}

/// The proxy won't let us through without signing in.
#[derive(Debug)]
pub struct ProxyRefused {
    pub host: String,
    pub port: u16,
    pub why: Refusal,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Refusal {
    /// It wants a password, and we have none or the wrong one.
    Password,
    /// It wants one in a way the engine doesn't do, such as Digest.
    Scheme,
}

impl std::fmt::Display for ProxyRefused {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self.why {
            Refusal::Password => "the proxy asks for a password",
            Refusal::Scheme => "the proxy asks for a password in a way other than Basic",
        })
    }
}

impl std::error::Error for ProxyRefused {}

#[derive(Debug, Clone)]
pub struct Target {
    pub uri: Uri,
    pub host: String,
    pub port: u16,
    pub tls: bool,
    /// `None` = connect directly.
    pub proxy: Option<Proxy>,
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
        Ok(Target { uri, host, port, tls, proxy: None })
    }

    /// The same address reached through `proxy`.
    pub fn via(self, proxy: Option<Proxy>) -> Self {
        Target { proxy, ..self }
    }

    /// Requests go to a proxy that reads them, so they need the whole URL.
    /// (Not inside a tunnel: https, or anything through SOCKS.)
    pub fn needs_absolute_form(&self) -> bool {
        self.proxy.as_ref().is_some_and(|p| p.kind == ProxyKind::Http) && !self.tls
    }

    /// `Proxy-Authorization` for a request the proxy reads.
    pub fn proxy_authorization(&self) -> Option<String> {
        self.proxy.as_ref().filter(|_| self.needs_absolute_form())?.authorization()
    }

    /// `Host` header value.
    pub fn authority(&self) -> String {
        self.uri.authority().map(|a| a.to_string()).unwrap_or_else(|| self.host.clone())
    }

    /// The full URI (HTTP/2 requests carry `:scheme` and `:authority`).
    pub fn absolute(&self) -> String {
        self.uri.to_string()
    }

    pub fn path_and_query(&self) -> String {
        self.uri.path_and_query().map(|p| p.to_string()).unwrap_or_else(|| "/".into())
    }
}

fn tls_config(mode: HttpMode) -> anyhow::Result<Arc<rustls::ClientConfig>> {
    static CFG: OnceLock<[Arc<rustls::ClientConfig>; 2]> = OnceLock::new();
    if CFG.get().is_none() {
        // ring is deprecated in favour of aws-lc-rs in recent rustls; kept for a
        // dependency-light build. Both use the ARMv8 AES/PMULL instructions.
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();
        use rustls_platform_verifier::ConfigVerifierExt;
        let mut auto = rustls::ClientConfig::with_platform_verifier()?;
        auto.alpn_protocols = vec![b"h2".to_vec(), b"http/1.1".to_vec()];
        let mut h1 = rustls::ClientConfig::with_platform_verifier()?;
        h1.alpn_protocols = vec![b"http/1.1".to_vec()];
        let _ = CFG.set([Arc::new(auto), Arc::new(h1)]);
    }
    let cfgs = CFG.get().unwrap();
    Ok(cfgs[if mode == HttpMode::Auto { 0 } else { 1 }].clone())
}

/// Resolves what to connect to, preferring IPv4 (matches what a v4-bound
/// interface can reach). Behind a proxy that is the proxy; it looks up the
/// target itself, and the name is never sent to the local DNS.
pub async fn resolve(target: &Target) -> anyhow::Result<Vec<SocketAddr>> {
    let (host, port) = match &target.proxy {
        Some(p) => (p.host.trim_matches(['[', ']']), p.port),
        None => (target.host.as_str(), target.port),
    };
    let addrs = alternate(tokio::net::lookup_host((host, port)).await?.collect());
    if addrs.is_empty() {
        bail!("{host} did not resolve");
    }
    Ok(addrs)
}

/// The system's order (it knows which routes work best), with IPv6 and IPv4
/// taking turns (RFC 8305). If one of them is broken, the other is next.
fn alternate(addrs: Vec<SocketAddr>) -> Vec<SocketAddr> {
    let Some(v4_first) = addrs.first().map(SocketAddr::is_ipv4) else { return addrs };
    let (first, second): (Vec<_>, Vec<_>) = addrs.into_iter().partition(|a| a.is_ipv4() == v4_first);
    let mut out = Vec::with_capacity(first.len() + second.len());
    let (mut first, mut second) = (first.into_iter(), second.into_iter());
    loop {
        match (first.next(), second.next()) {
            (None, None) => return out,
            (a, b) => out.extend(a.into_iter().chain(b)),
        }
    }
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

/// A freshly opened connection.
pub enum Conn {
    H1(http1::SendRequest<Empty<Bytes>>),
    H2(http2::SendRequest<Empty<Bytes>>),
}

/// How long one address gets before the next one is tried alongside it.
pub const ADDRESS_STAGGER: std::time::Duration = std::time::Duration::from_millis(250);

/// TCP to the first of `addrs` that answers. Addresses start
/// [`ADDRESS_STAGGER`] apart (sooner when one fails), and the attempts race,
/// so one blackholed address (a dead IPv6 route, a stale DNS answer) costs a
/// quarter second instead of the whole connect timeout. The caller bounds the
/// total time.
pub async fn connect_any(addrs: &[SocketAddr], link: &Link) -> anyhow::Result<tokio::net::TcpStream> {
    let addrs = link.to.as_ref().map_or(addrs, std::slice::from_ref);
    let mut racing = tokio::task::JoinSet::new();
    let mut next = 0;
    let mut last_err = None;
    loop {
        if next < addrs.len() {
            let (addr, link) = (addrs[next], link.clone());
            racing.spawn(async move { connect_tcp(addr, &link).await });
            next += 1;
        }
        if racing.is_empty() {
            return Err(last_err.unwrap_or_else(|| anyhow!("no addresses")));
        }
        tokio::select! {
            Some(r) = racing.join_next() => match r {
                // Dropping the set aborts the attempts still racing.
                Ok(Ok(tcp)) => return Ok(tcp),
                Ok(Err(e)) => last_err = Some(e),
                Err(e) => last_err = Some(anyhow!("connect task: {e}")),
            },
            _ = tokio::time::sleep(ADDRESS_STAGGER), if next < addrs.len() => {}
        }
    }
}

/// Asks an HTTP `proxy` on `tcp` for a tunnel to `target`. Sends nothing about
/// the download but the server's name and port. `false`: ask again, on a new
/// connection.
async fn open_tunnel(tcp: &mut tokio::net::TcpStream, proxy: &Proxy, target: &Target) -> anyhow::Result<bool> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let host = if target.host.contains(':') { format!("[{}]", target.host) } else { target.host.clone() };
    let to = format!("{host}:{}", target.port);
    let auth = proxy.authorization();
    let line = auth.as_ref().map(|a| format!("Proxy-Authorization: {a}\r\n")).unwrap_or_default();
    tcp.write_all(format!("CONNECT {to} HTTP/1.1\r\nHost: {to}\r\n{line}\r\n").as_bytes()).await?;
    // One byte at a time: whatever follows the head belongs to the tunnel.
    let mut head = Vec::with_capacity(256);
    while !head.ends_with(b"\r\n\r\n") {
        if head.len() >= 16 * 1024 {
            bail!("proxy: the answer to CONNECT is too long");
        }
        head.push(tcp.read_u8().await.context("proxy: closed before answering CONNECT")?);
    }
    let head = String::from_utf8_lossy(&head);
    let status = head.split_whitespace().nth(1).and_then(|s| s.parse::<u16>().ok());
    match status {
        Some(200..=299) => Ok(true),
        Some(407) => {
            let fields = head.lines().skip(1).filter_map(|l| l.split_once(':'));
            let offers = fields.filter(|(name, _)| name.eq_ignore_ascii_case("proxy-authenticate")).map(|(_, v)| v);
            proxy.on_refused(auth.is_some(), offers)?;
            Ok(false)
        }
        Some(st) => bail!("proxy: CONNECT answered {st}"),
        None => bail!("proxy: unreadable answer to CONNECT"),
    }
}

/// Asks a SOCKS 5 proxy on `tcp` for a tunnel to `target`. The proxy looks the
/// name up.
async fn open_socks5(tcp: &mut tokio::net::TcpStream, proxy: &Proxy, target: &Target) -> anyhow::Result<()> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    // Version 5, and the ways to sign in: none, or a password if there is one.
    // Offering one we don't have would make some proxies insist on it.
    tcp.write_all(if proxy.login.is_some() { &[5, 2, 0, 2] } else { &[5, 1, 0] }).await?;
    let mut chosen = [0u8; 2];
    tcp.read_exact(&mut chosen).await.context("proxy: closed during the SOCKS greeting")?;
    match chosen {
        [5, 0] => {}
        [5, 2] if proxy.login.is_some() => socks5_sign_in(tcp, proxy).await?,
        [5, _] => {
            let why = if proxy.login.is_some() { Refusal::Scheme } else { Refusal::Password };
            return Err(ProxyRefused { host: proxy.host.clone(), port: proxy.port, why }.into());
        }
        _ => return Err(ProxyNotUnderstood.into()),
    }
    let mut ask = vec![5, 1, 0]; // connect
    match target.host.parse::<std::net::IpAddr>() {
        Ok(std::net::IpAddr::V4(ip)) => {
            ask.push(1);
            ask.extend(ip.octets());
        }
        Ok(std::net::IpAddr::V6(ip)) => {
            ask.push(4);
            ask.extend(ip.octets());
        }
        Err(_) => {
            ask.push(3);
            ask.push(u8::try_from(target.host.len()).context("the server's name is too long for SOCKS")?);
            ask.extend(target.host.as_bytes());
        }
    }
    ask.extend(target.port.to_be_bytes());
    tcp.write_all(&ask).await?;
    let mut answer = [0u8; 4];
    tcp.read_exact(&mut answer).await.context("proxy: closed before opening the tunnel")?;
    if answer[0] != 5 {
        return Err(ProxyNotUnderstood.into());
    }
    if answer[1] != 0 {
        let why = match answer[1] {
            2 => "not allowed",
            3 => "network unreachable",
            4 => "host unreachable",
            5 => "connection refused",
            6 => "timed out",
            _ => "failed",
        };
        bail!("proxy: SOCKS answered {} ({why})", answer[1]);
    }
    // The address it connected from, which says nothing useful. Whatever
    // follows belongs to the tunnel.
    let len = match answer[3] {
        1 => 4,
        4 => 16,
        3 => tcp.read_u8().await? as usize,
        t => bail!("proxy: unknown SOCKS address type {t}"),
    };
    tcp.read_exact(&mut vec![0u8; len + 2]).await?;
    Ok(())
}

/// User name and password for a SOCKS 5 proxy that chose them (RFC 1929).
async fn socks5_sign_in(tcp: &mut tokio::net::TcpStream, proxy: &Proxy) -> anyhow::Result<()> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let refused = || ProxyRefused { host: proxy.host.clone(), port: proxy.port, why: Refusal::Password };
    let Some(Login { credential, .. }) = &proxy.login else { return Err(refused().into()) };
    let mut ask = vec![1];
    for part in [&credential.user, &credential.password] {
        // Longer than the protocol can carry, so it can't be right.
        ask.push(u8::try_from(part.len()).map_err(|_| refused())?);
        ask.extend(part.as_bytes());
    }
    tcp.write_all(&ask).await?;
    let mut answer = [0u8; 2];
    tcp.read_exact(&mut answer).await.context("proxy: closed during the SOCKS sign-in")?;
    if answer[1] != 0 {
        return Err(refused().into());
    }
    Ok(())
}

/// Opens a connection over `link` (HTTP/2 when ALPN says so) and spawns its driver task.
pub async fn connect(target: &Target, addrs: &[SocketAddr], link: &Link, mode: HttpMode) -> anyhow::Result<Conn> {
    let mut tcp = connect_any(addrs, link).await.context(NotReached)?;
    match &target.proxy {
        Some(p) if p.kind == ProxyKind::Socks5 => open_socks5(&mut tcp, p, target).await?,
        // Once more at most: the second time the password was sent.
        Some(p) if target.tls => {
            while !open_tunnel(&mut tcp, p, target).await? {
                tcp = connect_any(addrs, link).await.context(NotReached)?;
            }
        }
        _ => {}
    }
    if !target.tls {
        if mode == HttpMode::H2Plain {
            return handshake_h2(tcp).await;
        }
        return handshake_h1(tcp).await;
    }
    let connector = tokio_rustls::TlsConnector::from(tls_config(mode)?);
    let name = rustls::pki_types::ServerName::try_from(target.host.clone())?;
    let tls = connector.connect(name, tcp).await?;
    let h2 = tls.get_ref().1.alpn_protocol() == Some(b"h2");
    if h2 {
        handshake_h2(tls).await
    } else {
        handshake_h1(tls).await
    }
}

async fn handshake_h1<T>(io: T) -> anyhow::Result<Conn>
where
    T: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    let (sender, conn) = http1::Builder::new().max_buf_size(1 << 20).handshake(TokioIo::new(io)).await?;
    tokio::spawn(async move {
        let _ = conn.await;
    });
    Ok(Conn::H1(sender))
}

/// Per-stream receive window. With up to 16 streams sharing a connection the
/// connection window is the real limit; both are fixed and large rather than
/// adaptive, because BDP probing starts at 64 KiB and needs several RTTs to
/// open up — that's seconds at 250 ms RTT, a big share of a 100 MB download.
const H2_STREAM_WINDOW: u32 = 8 << 20;
const H2_CONN_WINDOW: u32 = 32 << 20;

async fn handshake_h2<T>(io: T) -> anyhow::Result<Conn>
where
    T: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    let (sender, conn) = http2::Builder::new(TokioExecutor::new())
        .timer(TokioTimer::new())
        .initial_stream_window_size(H2_STREAM_WINDOW)
        .initial_connection_window_size(H2_CONN_WINDOW)
        // Larger DATA frames: fewer frame headers and wakeups per byte.
        .max_frame_size(256 * 1024)
        .handshake(TokioIo::new(io))
        .await?;
    tokio::spawn(async move {
        let _ = conn.await;
    });
    Ok(Conn::H2(sender))
}

pub const CONNECT_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10);

/// Connections for one link.
///
/// * HTTP/1.1: a keep-alive stack. A connection goes back only after its
///   response body was read to the end (hyper enforces framing).
/// * HTTP/2: up to `h2_conns` shared connections. [`Pool::take`] hands out the
///   least-loaded one until each carries `streams_per_conn` streams, and only
///   then asks the caller to open another. Cancelling a worker drops its
///   response, which resets just that stream (RST_STREAM): splits and
///   demotions cost no new TCP or TLS handshake.
#[derive(Default)]
struct Shared {
    conns: Vec<(http2::SendRequest<Empty<Bytes>>, Arc<()>)>,
    /// HTTP/2 connections being opened right now. Counted against `h2_conns`
    /// so a burst of staggered workers doesn't each open one while the first
    /// TLS handshake (≈1 s from India) is still in flight.
    pending: usize,
}

pub struct Pool {
    idle: Mutex<Vec<http1::SendRequest<Empty<Bytes>>>>,
    shared: Mutex<Shared>,
    h2_conns: usize,
    streams_per_conn: usize,
}

impl Pool {
    pub fn new(h2_conns: usize, streams_per_conn: usize) -> Self {
        Pool { idle: Mutex::default(), shared: Mutex::default(), h2_conns: h2_conns.max(1), streams_per_conn: streams_per_conn.max(1) }
    }

    /// A pool of the same shape with nothing in it.
    pub fn empty(&self) -> Pool {
        Pool::new(self.h2_conns, self.streams_per_conn)
    }

    pub fn take(&self) -> Option<Sender> {
        {
            let mut shared = self.shared.lock().unwrap();
            shared.conns.retain(|(tx, _)| !tx.is_closed());
            let opened = shared.conns.len() + shared.pending;
            // Leases held by workers = strong count minus the pool's own.
            let best = shared.conns.iter().min_by_key(|(_, lease)| Arc::strong_count(lease));
            if let Some((tx, lease)) = best {
                let load = Arc::strong_count(lease) - 1;
                if load < self.streams_per_conn || opened >= self.h2_conns {
                    return Some(Sender::H2 { tx: tx.clone(), _lease: lease.clone() });
                }
                // Caller opens another; it must call `adopt` or `connect_failed`.
                shared.pending += 1;
                return None;
            }
        }
        let mut idle = self.idle.lock().unwrap();
        while let Some(s) = idle.pop() {
            if !s.is_closed() {
                return Some(Sender::H1(s));
            }
        }
        None
    }

    /// Turns a new connection into a sender, registering HTTP/2 ones for sharing.
    pub fn adopt(&self, conn: Conn) -> Sender {
        match conn {
            Conn::H1(s) => Sender::H1(s),
            Conn::H2(tx) => {
                let lease = Arc::new(());
                let mut shared = self.shared.lock().unwrap();
                shared.pending = shared.pending.saturating_sub(1);
                shared.conns.push((tx.clone(), lease.clone()));
                Sender::H2 { tx, _lease: lease }
            }
        }
    }

    /// Stops handing out `s`'s connection after it timed out or broke. An
    /// HTTP/2 connection can go silent while still open (proof.ovh.net does
    /// this after a burst of 429s); without eviction every retry would land
    /// on the same dead connection. In-flight streams on it keep their
    /// clones and end on their own timeouts.
    ///
    /// False when another stream already reported this connection, so one lost
    /// connection counts as one failure however many workers shared it.
    pub fn discard(&self, s: &Sender) -> bool {
        let Sender::H2 { _lease: lease, .. } = s else { return true };
        let mut shared = self.shared.lock().unwrap();
        let before = shared.conns.len();
        shared.conns.retain(|(_, l)| !Arc::ptr_eq(l, lease));
        shared.conns.len() < before
    }

    /// Forgets every shared HTTP/2 connection (stall watchdog restart).
    pub fn reset(&self) {
        self.shared.lock().unwrap().conns.clear();
        self.idle.lock().unwrap().clear();
    }

    pub fn connect_failed(&self) {
        let mut shared = self.shared.lock().unwrap();
        shared.pending = shared.pending.saturating_sub(1);
    }

    /// Opens a connection when [`Pool::take`] had none to give.
    pub async fn connect(&self, target: &Target, addrs: &[SocketAddr], link: &Link, mode: HttpMode) -> anyhow::Result<Sender> {
        // A TCP or TLS handshake that never completes would otherwise hold
        // the worker until the 30 s stall watchdog.
        match tokio::time::timeout(CONNECT_TIMEOUT, connect(target, addrs, link, mode)).await {
            Ok(Ok(c)) => Ok(self.adopt(c)),
            Ok(Err(e)) => {
                self.connect_failed();
                Err(e)
            }
            Err(_) => {
                self.connect_failed();
                Err(anyhow!("connect timed out after {CONNECT_TIMEOUT:?}").context(NotReached))
            }
        }
    }

    /// Returns a sender after a cleanly finished response. HTTP/2 senders just
    /// drop their lease.
    pub fn put(&self, s: Sender) {
        if let Sender::H1(s) = s {
            if !s.is_closed() {
                self.idle.lock().unwrap().push(s);
            }
        }
    }

    /// Whether this link has spoken HTTP/2.
    pub fn is_h2(&self) -> bool {
        !self.shared.lock().unwrap().conns.is_empty()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn addresses_keep_the_system_order_and_take_turns() {
        let order = |list: &[&str]| -> Vec<String> {
            alternate(list.iter().map(|a| SocketAddr::new(a.parse().unwrap(), 443)).collect()).iter().map(|a| a.ip().to_string()).collect()
        };
        assert_eq!(order(&["::1", "::2", "::3", "1.1.1.1", "2.2.2.2"]), ["::1", "1.1.1.1", "::2", "2.2.2.2", "::3"]);
        assert_eq!(order(&["1.1.1.1", "::1"]), ["1.1.1.1", "::1"]);
        assert_eq!(order(&["::1"]), ["::1"]);
        assert!(order(&[]).is_empty());
    }
}
