//! Range-capable HTTP/1.1 benchmark server serving deterministic generated
//! files, with knobs for per-connection rate limits, added latency and one
//! deliberately slow connection.
//!
//! Any size is served at `/gen/<bytes>.bin`. Content is a fixed pseudo-random
//! pattern repeating with a *prime* period, so a piece written at the wrong
//! offset changes the SHA-256 (chunk sizes are never multiples of the period).

use std::collections::HashMap;
use std::convert::Infallible;
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::Duration;

use bytes::Bytes;
use http_body_util::{combinators::BoxBody, BodyExt, Empty};
use hyper::body::{Body, Frame, Incoming, SizeHint};
use hyper::header::{self, HeaderValue};
use hyper::{Method, Request, Response, StatusCode};
use hyper_util::rt::TokioIo;
use sha2::{Digest, Sha256};
use tokio::net::TcpListener;
use tokio::time::{Instant, Sleep};

/// Pattern period: a prime just under 1 MiB.
pub const PERIOD: usize = 1_048_573;
/// Largest slice handed to hyper at once when unthrottled.
const MAX_SLICE: usize = 256 * 1024;

/// The repeating pattern, leaked so body frames are zero-copy `Bytes::from_static`.
pub fn pattern() -> &'static [u8] {
    static PATTERN: std::sync::OnceLock<&'static [u8]> = std::sync::OnceLock::new();
    PATTERN.get_or_init(|| {
        let mut buf = vec![0u8; PERIOD + MAX_SLICE];
        let mut x: u64 = 0x9E37_79B9_7F4A_7C15;
        for b in buf.iter_mut().take(PERIOD) {
            // xorshift64*
            x ^= x >> 12;
            x ^= x << 25;
            x ^= x >> 27;
            *b = (x.wrapping_mul(0x2545_F491_4F6C_DD1D) >> 56) as u8;
        }
        let (head, tail) = buf.split_at_mut(PERIOD);
        tail.copy_from_slice(&head[..MAX_SLICE]);
        Box::leak(buf.into_boxed_slice())
    })
}

/// Content bytes `[offset, offset+len)`; `len <= MAX_SLICE`.
pub fn slice(offset: u64, len: usize) -> &'static [u8] {
    assert!(len <= MAX_SLICE);
    let start = (offset % PERIOD as u64) as usize;
    &pattern()[start..start + len]
}

/// SHA-256 (hex) of the generated file of `size` bytes.
pub fn sha256_hex(size: u64) -> String {
    let mut h = Sha256::new();
    let mut off = 0u64;
    while off < size {
        let n = ((size - off) as usize).min(MAX_SLICE);
        h.update(slice(off, n));
        off += n as u64;
    }
    hex(&h.finalize())
}

pub fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

#[derive(Debug, Clone, Default)]
pub struct ServerConfig {
    /// Bytes/s cap applied to every connection (None = unthrottled).
    pub rate_per_conn: Option<u64>,
    /// Delay added before every response head (simulated request RTT).
    pub latency: Duration,
    /// 1-based index of the accepted TCP connection that is throttled to `slow_rate`.
    pub slow_conn: Option<usize>,
    pub slow_rate: u64,
    /// Answer HEAD with 405 (exercises the ranged-GET probe fallback).
    pub no_head: bool,
    /// Most connections open at once (per client; the server only sees
    /// loopback). Beyond it a connection gets `over_limit`. Models
    /// proof.ovh.net, which allows ~4 per IP.
    pub max_conns: Option<usize>,
    pub over_limit: OverLimit,
    /// Requests (HEAD too) answered per sliding window; the rest get 429 with
    /// the window as `Retry-After`. Models proof.ovh.net, which allows ~4 per
    /// 10 s even one after another.
    pub max_requests: Option<(usize, Duration)>,
    /// When the requests that count were answered.
    pub answered: Arc<std::sync::Mutex<std::collections::VecDeque<std::time::Instant>>>,
    /// Requests refused by `max_requests`.
    pub refused: Arc<AtomicUsize>,
    /// Speak HTTP/2 without TLS, to a client that expects it.
    pub h2: bool,
    /// Once this many body bytes have been served in total (all connections),
    /// every body goes silent: connections stay open, no more bytes. Models a
    /// dead link or a host that stops sending.
    pub stall_after: Option<u64>,
    /// After this many GET requests (server-wide) the ETag changes, as if the
    /// file were replaced. Content stays the same; `If-Range` with the old
    /// ETag then gets a full 200.
    pub etag_change_after: Option<usize>,
    /// Body bytes served so far, server-wide. Shared so tests can read it.
    pub served_bytes: Arc<AtomicU64>,
    /// GET requests answered so far, server-wide.
    pub get_requests: Arc<AtomicUsize>,
    /// `/r/<rest>` answers 302 to `<redirect_base>/<rest>` (same origin when
    /// `None`).
    pub redirect_base: Option<String>,
    /// Sent as `Set-Cookie` on every redirect.
    pub redirect_cookie: Option<String>,
    /// `/gen` answers 403 unless the request's `Cookie` contains this.
    pub require_cookie: Option<String>,
    /// `/gen` answers 401 unless `Authorization` equals this.
    pub basic_auth: Option<String>,
    /// The 401's `WWW-Authenticate` (default `Basic realm="bench"`).
    pub challenge: Option<String>,
    /// `/gen` wants a Digest sign-in.
    pub digest: Option<DigestAuth>,
    /// Same-origin redirects add `?t=<n>`, a fresh token each time (0, 1,
    /// ...). Token 0 is good for this many GETs, then `/gen` answers 403 to
    /// it (an expiring signed URL); later tokens never expire. Requests
    /// without a token are refused.
    pub token_uses: Option<usize>,
    /// Tokens issued so far.
    pub tokens_issued: Arc<AtomicUsize>,
    /// Ignore `Range` and send no `Accept-Ranges` (a server without range
    /// support).
    pub no_ranges: bool,
    /// Every body ends after this many bytes, short of its Content-Length
    /// (the connection is cut mid-transfer).
    pub drop_after: Option<u64>,
    /// Send no Content-Length (the size is unknown until the body ends).
    pub no_length: bool,
    /// Every request's method, path and query, and selected headers.
    pub seen: Arc<std::sync::Mutex<Vec<Seen>>>,
}

/// Digest (RFC 7616) with SHA-256, as strict as a server may be: the signed
/// address must be the requested one, and no nonce count may come twice.
#[derive(Debug, Clone, Default)]
pub struct DigestAuth {
    pub user: String,
    pub password: String,
    /// A nonce is good for this many requests. 0: for all.
    pub uses: usize,
    /// The counts seen for each nonce handed out.
    pub nonces: Arc<std::sync::Mutex<HashMap<String, Vec<String>>>>,
    /// Refusals of an answer that was wrong, not just old.
    pub wrong: Arc<AtomicUsize>,
}

impl DigestAuth {
    /// `Err`: the challenge to answer with.
    fn check(&self, answer: Option<&str>, method: &str, uri: &str) -> Result<(), String> {
        let mut nonces = self.nonces.lock().unwrap();
        let mut stale = false;
        if let Some(a) = answer.and_then(|a| a.strip_prefix("Digest ")) {
            let get = |name: &str| {
                let v = a.split(", ").find_map(|p| p.strip_prefix(name)?.strip_prefix('='))?;
                Some(v.trim_matches('"').to_string())
            };
            let [nonce, nc, cnonce, response] = ["nonce", "nc", "cnonce", "response"].map(|n| get(n).unwrap_or_default());
            let h = |s: String| hex(&Sha256::digest(s));
            let (a1, a2) = (h(format!("{}:bench:{}", self.user, self.password)), h(format!("{method}:{uri}")));
            let right = h(format!("{a1}:{nonce}:{nc}:{cnonce}:auth:{a2}")) == response && get("uri").as_deref() == Some(uri);
            match nonces.get_mut(&nonce) {
                Some(seen) if right && !seen.contains(&nc) => {
                    if self.uses == 0 || seen.len() < self.uses {
                        seen.push(nc);
                        return Ok(());
                    }
                    stale = true;
                }
                _ => {
                    self.wrong.fetch_add(1, Ordering::SeqCst);
                }
            }
        }
        let nonce = format!("n{}", nonces.len());
        nonces.insert(nonce.clone(), Vec::new());
        Err(format!("Digest realm=\"bench\", qop=\"auth\", algorithm=SHA-256, nonce=\"{nonce}\", stale={stale}"))
    }
}

/// What a request carried. Test-only server, so values are kept.
#[derive(Debug, Clone)]
pub struct Seen {
    pub method: String,
    pub path: String,
    pub authorization: Option<String>,
    pub cookie: Option<String>,
    pub referer: Option<String>,
    pub user_agent: Option<String>,
}

/// GETs made with token 0, per server.
static TOKEN0_GETS: std::sync::LazyLock<std::sync::Mutex<std::collections::HashMap<usize, usize>>> =
    std::sync::LazyLock::new(Default::default);

/// What a connection beyond `max_conns` gets.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum OverLimit {
    /// Every request answered `429 Too Many Requests` with `Retry-After: 1`.
    #[default]
    Reject,
    /// Accepted and never answered: the client must time it out.
    Silent,
}

/// Accepts connections forever.
pub async fn serve(listener: TcpListener, cfg: Arc<ServerConfig>) -> anyhow::Result<()> {
    let conn_counter = Arc::new(AtomicUsize::new(0));
    let open = Arc::new(AtomicUsize::new(0));
    loop {
        let (stream, _) = listener.accept().await?;
        let _ = stream.set_nodelay(true);
        let idx = conn_counter.fetch_add(1, Ordering::SeqCst) + 1;
        let rate = if cfg.slow_conn == Some(idx) { Some(cfg.slow_rate) } else { cfg.rate_per_conn };
        let cfg = cfg.clone();
        let over = cfg.max_conns.is_some_and(|max| open.load(Ordering::SeqCst) >= max);
        if over && cfg.over_limit == OverLimit::Silent {
            // Hold the socket, never read or answer it, until the client hangs up.
            tokio::spawn(async move {
                let mut stream = stream;
                let mut sink = [0u8; 4096];
                use tokio::io::AsyncReadExt;
                while matches!(stream.read(&mut sink).await, Ok(n) if n > 0) {}
            });
            continue;
        }
        if !over {
            open.fetch_add(1, Ordering::SeqCst);
        }
        let open = open.clone();
        let h2 = cfg.h2;
        tokio::spawn(async move {
            let svc = hyper::service::service_fn(move |req| {
                let cfg = cfg.clone();
                async move {
                    if over {
                        let mut r = status(StatusCode::TOO_MANY_REQUESTS);
                        r.headers_mut().insert(header::RETRY_AFTER, HeaderValue::from_static("1"));
                        return Ok::<_, Infallible>(r);
                    }
                    if let Some((max, window)) = cfg.max_requests {
                        let mut answered = cfg.answered.lock().unwrap();
                        while answered.front().is_some_and(|t| t.elapsed() >= window) {
                            answered.pop_front();
                        }
                        if answered.len() >= max {
                            cfg.refused.fetch_add(1, Ordering::SeqCst);
                            let mut r = status(StatusCode::TOO_MANY_REQUESTS);
                            r.headers_mut().insert(header::RETRY_AFTER, HeaderValue::from(window.as_secs().max(1)));
                            return Ok(r);
                        }
                        answered.push_back(std::time::Instant::now());
                    }
                    handle(req, cfg, rate).await
                }
            });
            if h2 {
                let _ = hyper::server::conn::http2::Builder::new(hyper_util::rt::TokioExecutor::new())
                    .serve_connection(TokioIo::new(stream), svc)
                    .await;
            } else {
                let _ = hyper::server::conn::http1::Builder::new()
                    .serve_connection(TokioIo::new(stream), svc)
                    .await;
            }
            if !over {
                open.fetch_sub(1, Ordering::SeqCst);
            }
        });
    }
}

type RespBody = BoxBody<Bytes, Infallible>;

fn empty() -> RespBody {
    Empty::<Bytes>::new().boxed()
}

fn status(code: StatusCode) -> Response<RespBody> {
    let mut r = Response::new(empty());
    *r.status_mut() = code;
    r
}

/// Parses a single `bytes=` range against `total`. `Err(())` = unsatisfiable.
pub fn parse_range(h: &str, total: u64) -> Option<Result<(u64, u64), ()>> {
    let spec = h.trim().strip_prefix("bytes=")?;
    if spec.contains(',') {
        return None; // multi-range: ignore, serve full body
    }
    let (a, b) = spec.split_once('-')?;
    let (a, b) = (a.trim(), b.trim());
    let r = if a.is_empty() {
        let n: u64 = b.parse().ok()?;
        if n == 0 || total == 0 {
            return Some(Err(()));
        }
        (total.saturating_sub(n), total - 1)
    } else {
        let start: u64 = a.parse().ok()?;
        let end: u64 = if b.is_empty() { total.saturating_sub(1) } else { b.parse::<u64>().ok()?.min(total.saturating_sub(1)) };
        if start >= total || end < start {
            return Some(Err(()));
        }
        (start, end)
    };
    Some(Ok(r))
}

async fn handle(req: Request<Incoming>, cfg: Arc<ServerConfig>, rate: Option<u64>) -> Result<Response<RespBody>, Infallible> {
    if !cfg.latency.is_zero() {
        tokio::time::sleep(cfg.latency).await;
    }
    let hv = |n: header::HeaderName| req.headers().get(n).and_then(|v| v.to_str().ok()).map(str::to_string);
    cfg.seen.lock().unwrap().push(Seen {
        method: req.method().to_string(),
        path: req.uri().path_and_query().map(|p| p.to_string()).unwrap_or_default(),
        authorization: hv(header::AUTHORIZATION),
        cookie: hv(header::COOKIE),
        referer: hv(header::REFERER),
        user_agent: hv(header::USER_AGENT),
    });
    let path = req.uri().path();
    if let Some(rest) = path.strip_prefix("/r/") {
        let mut loc = format!("{}/{rest}", cfg.redirect_base.as_deref().unwrap_or(""));
        if cfg.token_uses.is_some() && cfg.redirect_base.is_none() {
            loc = format!("{loc}?t={}", cfg.tokens_issued.fetch_add(1, Ordering::SeqCst));
        }
        let mut r = status(StatusCode::FOUND);
        r.headers_mut().insert(header::LOCATION, HeaderValue::from_str(&loc).unwrap());
        if let Some(c) = &cfg.redirect_cookie {
            r.headers_mut().insert(header::SET_COOKIE, HeaderValue::from_str(c).unwrap());
        }
        return Ok(r);
    }
    if let Some(want) = &cfg.require_cookie {
        if !hv(header::COOKIE).is_some_and(|c| c.contains(want.as_str())) {
            return Ok(status(StatusCode::FORBIDDEN));
        }
    }
    if let Some(want) = &cfg.basic_auth {
        if hv(header::AUTHORIZATION).as_deref() != Some(want.as_str()) {
            let mut r = status(StatusCode::UNAUTHORIZED);
            let c = cfg.challenge.clone().unwrap_or_else(|| "Basic realm=\"bench\"".into());
            r.headers_mut().insert(header::WWW_AUTHENTICATE, HeaderValue::from_str(&c).unwrap());
            return Ok(r);
        }
    }
    if let Some(d) = &cfg.digest {
        let uri = req.uri().path_and_query().map(|p| p.to_string()).unwrap_or_default();
        if let Err(challenge) = d.check(hv(header::AUTHORIZATION).as_deref(), req.method().as_str(), &uri) {
            let mut r = status(StatusCode::UNAUTHORIZED);
            r.headers_mut().insert(header::WWW_AUTHENTICATE, HeaderValue::from_str(&challenge).unwrap());
            return Ok(r);
        }
    }
    if let Some(uses) = cfg.token_uses {
        let token = req.uri().query().and_then(|q| q.strip_prefix("t=")).map(str::to_string);
        let ok = token.is_some_and(|t| {
            if t != "0" {
                return true;
            }
            let mut counts = TOKEN0_GETS.lock().unwrap();
            let n = counts.entry(Arc::as_ptr(&cfg) as usize).or_insert(0);
            if req.method() == Method::GET {
                *n += 1;
            }
            *n <= uses
        });
        if !ok {
            return Ok(status(StatusCode::FORBIDDEN));
        }
    }
    let Some(total) = path.strip_prefix("/gen/").and_then(|p| p.trim_end_matches(".bin").parse::<u64>().ok()) else {
        return Ok(status(StatusCode::NOT_FOUND));
    };
    let is_head = req.method() == Method::HEAD;
    let gets_before = if req.method() == Method::GET { cfg.get_requests.fetch_add(1, Ordering::SeqCst) } else { cfg.get_requests.load(Ordering::SeqCst) };
    let changed = cfg.etag_change_after.is_some_and(|n| gets_before >= n);
    let etag = if changed { format!("\"gen-{total}-v2\"") } else { format!("\"gen-{total}\"") };
    if is_head && cfg.no_head {
        return Ok(status(StatusCode::METHOD_NOT_ALLOWED));
    }
    if !is_head && req.method() != Method::GET {
        return Ok(status(StatusCode::METHOD_NOT_ALLOWED));
    }

    // If-Range: honour the Range only when the validator matches.
    let if_range_ok = req
        .headers()
        .get(header::IF_RANGE)
        .map(|v| v.to_str().map(|s| s == etag).unwrap_or(false))
        .unwrap_or(true);
    let range = if if_range_ok && !cfg.no_ranges {
        req.headers().get(header::RANGE).and_then(|v| v.to_str().ok()).and_then(|h| parse_range(h, total))
    } else {
        None
    };

    let (code, start, end_excl) = match range {
        Some(Ok((s, e))) => (StatusCode::PARTIAL_CONTENT, s, e + 1),
        Some(Err(())) => {
            let mut r = status(StatusCode::RANGE_NOT_SATISFIABLE);
            r.headers_mut().insert(header::CONTENT_RANGE, HeaderValue::from_str(&format!("bytes */{total}")).unwrap());
            return Ok(r);
        }
        None => (StatusCode::OK, 0, total),
    };

    let body: RespBody = if is_head {
        empty()
    } else {
        let mut b = GenBody::new(start, end_excl, rate, cfg.served_bytes.clone());
        b.stall_after = cfg.stall_after;
        b.drop_at = cfg.drop_after.map(|n| start + n);
        b.hide_len = cfg.no_length;
        b.boxed()
    };
    let mut resp = Response::new(body);
    *resp.status_mut() = code;
    let h = resp.headers_mut();
    if !cfg.no_length {
        h.insert(header::CONTENT_LENGTH, HeaderValue::from(end_excl - start));
    }
    if !cfg.no_ranges {
        h.insert(header::ACCEPT_RANGES, HeaderValue::from_static("bytes"));
    }
    h.insert(header::CONTENT_TYPE, HeaderValue::from_static("application/octet-stream"));
    h.insert(header::ETAG, HeaderValue::from_str(&etag).unwrap());
    h.insert(header::LAST_MODIFIED, HeaderValue::from_static("Mon, 07 Dec 2026 00:00:00 GMT"));
    if code == StatusCode::PARTIAL_CONTENT {
        h.insert(
            header::CONTENT_RANGE,
            HeaderValue::from_str(&format!("bytes {}-{}/{}", start, end_excl - 1, total)).unwrap(),
        );
    }
    Ok(resp)
}

/// Streams generated bytes `[pos, end)`, optionally paced to `rate` bytes/s.
struct GenBody {
    pos: u64,
    end: u64,
    rate: Option<u64>,
    started: Instant,
    sent: u64,
    sleep: Option<Pin<Box<Sleep>>>,
    /// Bytes served server-wide.
    served: Arc<AtomicU64>,
    /// Past this many server-wide bytes the body goes silent.
    stall_after: Option<u64>,
    /// The body ends (early) at this offset.
    drop_at: Option<u64>,
    /// Report no exact size, so hyper sends no Content-Length.
    hide_len: bool,
}

impl GenBody {
    fn new(pos: u64, end: u64, rate: Option<u64>, served: Arc<AtomicU64>) -> Self {
        GenBody { pos, end, rate, started: Instant::now(), sent: 0, sleep: None, served, stall_after: None, drop_at: None, hide_len: false }
    }
}

impl Body for GenBody {
    type Data = Bytes;
    type Error = Infallible;

    fn poll_frame(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Result<Frame<Bytes>, Infallible>>> {
        if self.pos >= self.end || self.drop_at.is_some_and(|d| self.pos >= d) {
            return Poll::Ready(None);
        }
        let mut n = MAX_SLICE;
        if let Some(rate) = self.rate {
            // Pace: the next frame may go out once `sent / rate` seconds elapsed.
            if let Some(s) = self.sleep.as_mut() {
                if s.as_mut().poll(cx).is_pending() {
                    return Poll::Pending;
                }
                self.sleep = None;
            } else {
                let due = self.started + Duration::from_secs_f64(self.sent as f64 / rate as f64);
                if due > Instant::now() {
                    let mut s = Box::pin(tokio::time::sleep_until(due));
                    if s.as_mut().poll(cx).is_pending() {
                        self.sleep = Some(s);
                        return Poll::Pending;
                    }
                }
            }
            // ~20 frames per second per connection, 1 KiB..64 KiB each.
            n = ((rate / 20) as usize).clamp(1024, 64 * 1024);
        }
        let mut n = n.min((self.end - self.pos) as usize);
        if let Some(d) = self.drop_at {
            n = n.min((d - self.pos) as usize);
        }
        if let Some(limit) = self.stall_after {
            let before = self.served.load(Ordering::SeqCst);
            if before >= limit {
                // Never woken: the connection stays open with no more bytes.
                return Poll::Pending;
            }
            n = n.min((limit - before) as usize);
        }
        self.served.fetch_add(n as u64, Ordering::SeqCst);
        let data = Bytes::from_static(slice(self.pos, n));
        self.pos += n as u64;
        self.sent += n as u64;
        Poll::Ready(Some(Ok(Frame::data(data))))
    }

    fn is_end_stream(&self) -> bool {
        self.pos >= self.end
    }

    fn size_hint(&self) -> SizeHint {
        if self.hide_len {
            return SizeHint::default();
        }
        SizeHint::with_exact(self.end - self.pos)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn slices_are_consistent_across_offsets() {
        let a = slice(PERIOD as u64 - 10, 100);
        let b = slice(0, 90);
        assert_eq!(&a[10..], b);
        assert_eq!(slice(5, 50), slice(PERIOD as u64 * 3 + 5, 50));
    }

    #[test]
    fn range_parsing() {
        assert_eq!(parse_range("bytes=0-0", 10), Some(Ok((0, 0))));
        assert_eq!(parse_range("bytes=5-", 10), Some(Ok((5, 9))));
        assert_eq!(parse_range("bytes=-3", 10), Some(Ok((7, 9))));
        assert_eq!(parse_range("bytes=2-100", 10), Some(Ok((2, 9))));
        assert_eq!(parse_range("bytes=10-12", 10), Some(Err(())));
        assert_eq!(parse_range("bytes=0-1,4-5", 10), None);
    }

    #[test]
    fn sha_of_small_file_matches_direct_hash() {
        let size = PERIOD as u64 + 12345;
        let mut direct = Vec::new();
        let mut off = 0;
        while off < size {
            let n = ((size - off) as usize).min(1000);
            direct.extend_from_slice(slice(off, n));
            off += n as u64;
        }
        assert_eq!(sha256_hex(size), hex(&Sha256::digest(&direct)));
    }
}

/// A plain HTTP proxy for tests: tunnels `CONNECT`, and passes on requests
/// that carry a whole URL. Or a SOCKS 5 proxy.
#[derive(Debug, Clone, Default)]
pub struct ProxyConfig {
    /// Connect here whatever name was asked for, so tests can use names that
    /// don't resolve.
    pub upstream: Option<std::net::SocketAddr>,
    /// Answer 407 to everything (SOCKS: accept no way to sign in), except to
    /// `accepts`.
    pub wants_password: bool,
    /// The `Proxy-Authorization` that gets through; for SOCKS, `user:password`.
    pub accepts: Option<String>,
    /// The `Proxy-Authenticate` value. Empty: Basic.
    pub offers: String,
    /// Wants a Digest sign-in, instead of `wants_password`.
    pub digest: Option<DigestAuth>,
    /// Speak SOCKS 5 instead of HTTP.
    pub socks: bool,
    /// The head of the first request on every connection; for SOCKS, the
    /// `host:port` asked for.
    pub heads: Arc<std::sync::Mutex<Vec<String>>>,
}

pub async fn serve_proxy(listener: TcpListener, cfg: ProxyConfig) -> anyhow::Result<()> {
    loop {
        let (client, _) = listener.accept().await?;
        let cfg = cfg.clone();
        tokio::spawn(async move {
            let _ = if cfg.socks { socks_connection(client, cfg).await } else { proxy_connection(client, cfg).await };
        });
    }
}

async fn socks_connection(mut client: tokio::net::TcpStream, cfg: ProxyConfig) -> anyhow::Result<()> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let (version, methods) = (client.read_u8().await?, client.read_u8().await?);
    let mut offered = vec![0u8; methods as usize];
    client.read_exact(&mut offered).await?;
    let method = if !cfg.wants_password { 0 } else { 2 };
    if version != 5 || !offered.contains(&method) || (cfg.wants_password && cfg.accepts.is_none()) {
        client.write_all(&[5, 0xff]).await?;
        return Ok(());
    }
    client.write_all(&[5, method]).await?;
    if method == 2 {
        let _version = client.read_u8().await?;
        let mut parts = Vec::new();
        for _ in 0..2 {
            let mut part = vec![0u8; client.read_u8().await? as usize];
            client.read_exact(&mut part).await?;
            parts.push(String::from_utf8(part)?);
        }
        let ok = cfg.accepts == Some(parts.join(":"));
        client.write_all(&[1, u8::from(!ok)]).await?;
        if !ok {
            return Ok(());
        }
    }
    let mut ask = [0u8; 4];
    client.read_exact(&mut ask).await?;
    let host = match ask[3] {
        1 => std::net::Ipv4Addr::from(client.read_u32().await?).to_string(),
        4 => format!("[{}]", std::net::Ipv6Addr::from(client.read_u128().await?)),
        _ => {
            let mut name = vec![0u8; client.read_u8().await? as usize];
            client.read_exact(&mut name).await?;
            String::from_utf8(name)?
        }
    };
    let to = format!("{host}:{}", client.read_u16().await?);
    cfg.heads.lock().unwrap().push(to.clone());
    let server = match cfg.upstream {
        Some(a) => tokio::net::TcpStream::connect(a).await,
        None => tokio::net::TcpStream::connect(&to).await,
    };
    let Ok(mut server) = server else {
        client.write_all(&[5, 5, 0, 1, 0, 0, 0, 0, 0, 0]).await?;
        return Ok(());
    };
    client.write_all(&[5, 0, 0, 1, 127, 0, 0, 1, 0, 80]).await?;
    tokio::io::copy_bidirectional(&mut client, &mut server).await?;
    Ok(())
}

async fn proxy_connection(mut client: tokio::net::TcpStream, cfg: ProxyConfig) -> anyhow::Result<()> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let mut head = Vec::new();
    while !head.ends_with(b"\r\n\r\n") {
        head.push(client.read_u8().await?);
    }
    let text = String::from_utf8_lossy(&head).to_string();
    cfg.heads.lock().unwrap().push(text.clone());
    let sent = text.lines().find_map(|l| l.split_once(": ").filter(|(n, _)| n.eq_ignore_ascii_case("proxy-authorization")).map(|(_, v)| v));
    if cfg.wants_password && (sent.is_none() || sent != cfg.accepts.as_deref()) {
        let offers = if cfg.offers.is_empty() { "Basic realm=\"p\"" } else { &cfg.offers };
        client.write_all(format!("HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: {offers}\r\nContent-Length: 0\r\n\r\n").as_bytes()).await?;
        return Ok(());
    }
    let mut words = text.split_whitespace();
    let (method, url) = (words.next().unwrap_or(""), words.next().unwrap_or(""));
    if let Some(d) = &cfg.digest {
        let path = url.strip_prefix("http://").and_then(|r| r.find('/').map(|i| &r[i..])).unwrap_or(url);
        if let Err(challenge) = d.check(sent, method, path) {
            client.write_all(format!("HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: {challenge}\r\nContent-Length: 0\r\n\r\n").as_bytes()).await?;
            return Ok(());
        }
    }
    let tunnel = method == "CONNECT";
    let authority = if tunnel { url } else { url.strip_prefix("http://").and_then(|r| r.split('/').next()).unwrap_or("") };
    if authority.is_empty() {
        client.write_all(b"HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n").await?;
        return Ok(());
    }
    let mut server = match cfg.upstream {
        Some(a) => tokio::net::TcpStream::connect(a).await?,
        None if authority.contains(':') => tokio::net::TcpStream::connect(authority).await?,
        None => tokio::net::TcpStream::connect((authority, 80)).await?,
    };
    if tunnel {
        client.write_all(b"HTTP/1.1 200 Connection established\r\n\r\n").await?;
    } else {
        server.write_all(&head).await?;
    }
    tokio::io::copy_bidirectional(&mut client, &mut server).await?;
    Ok(())
}

/// A new empty folder for a test, deleted with everything in it when the test
/// program ends. (Downloads add up: these used to stay in the temporary folder.)
pub fn test_dir(name: &str) -> std::path::PathBuf {
    use std::path::PathBuf;
    use std::sync::OnceLock;
    static ROOT: OnceLock<PathBuf> = OnceLock::new();
    extern "C" fn clean_up() {
        if let Some(root) = ROOT.get() {
            let _ = std::fs::remove_dir_all(root);
        }
    }
    extern "C" {
        fn atexit(f: extern "C" fn()) -> std::ffi::c_int;
    }
    let root = ROOT.get_or_init(|| {
        // SAFETY: `clean_up` doesn't unwind, and std's file calls work in exit handlers.
        unsafe { atexit(clean_up) };
        std::env::temp_dir().join(format!("macget-tests-{}", std::process::id()))
    });
    let dir = root.join(name);
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}
