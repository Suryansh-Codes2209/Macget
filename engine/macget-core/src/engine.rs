//! The download coordinator: probe → plan → preallocate → dynamic worker pool
//! (steal, then endgame split) → fsync.
//! Persistence and UI are the app's. [`run`] drives one [`Session`]; [`download`]
//! is the one-shot wrapper the CLI and benchmark use (it also renames).

use std::collections::{HashMap, VecDeque};
use std::net::SocketAddr;
use std::os::unix::fs::FileExt;
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::bail;
use bytes::Bytes;
use http_body_util::{BodyExt, Empty};
use hyper::body::Body as _;
use hyper::header;
use hyper::{Method, Request, StatusCode};
use tokio::sync::mpsc;
use tokio::task::JoinHandle;

use crate::net::{self, HttpMode, Link, Pool, Sender, Target};
use crate::plan::{self, Span};
use crate::request::{self, Challenge, Policy};
use crate::routes::{self, Answers, Routes};
use crate::session::{CapReason, Command, Event, FailureKind, LimitedBy, LinkProgress, LinkRef, LinkStatus, PieceState, Probed, Progress, Resume, Session, Spec, Stats};

#[derive(Debug, Clone)]
pub struct Options {
    pub url: String,
    pub output: PathBuf,
    /// Worker count, clamped to 1...16 like `Download.threadCount`.
    pub connections: usize,
    /// Interfaces to combine (BSD names), the default route's first. Fewer than
    /// two, or too few threads for >= 2 slots each, means no bonding.
    pub bond: Vec<String>,
    /// Delay between initial worker spawns (100 ms).
    pub stagger: Duration,
    /// Bytes buffered per worker before a positional write.
    pub write_buf: usize,
    /// Attempts inside one worker spawn (5).
    pub max_attempts: u32,
    /// No bytes for this long restarts every worker (`stallTimeout`, 30 s).
    pub stall_timeout: Duration,
    pub user_agent: String,
    /// ALPN offer: `Auto` (h2 + http/1.1) or HTTP/1.1 only.
    pub http: HttpMode,
    /// Most HTTP/2 connections per link; workers are spread across them as
    /// streams. URLSession uses one.
    pub h2_conns: usize,
    /// No response head within this long fails the attempt. Catches hosts
    /// that accept a connection over their per-IP limit and never answer it.
    pub header_timeout: Duration,
    /// No body bytes for this long fails the attempt (per worker; the stall
    /// watchdog only fires when *every* worker is silent).
    pub idle_timeout: Duration,
    /// Start at 2 workers and double as the host accepts them (see `Coordinator::ramp`).
    pub ramp: bool,
}

impl Options {
    pub fn new(url: impl Into<String>, output: impl Into<PathBuf>) -> Self {
        Options {
            url: url.into(),
            output: output.into(),
            connections: 8,
            bond: Vec::new(),
            stagger: Duration::from_millis(100),
            write_buf: 1 << 20,
            max_attempts: 5,
            stall_timeout: Duration::from_secs(30),
            user_agent: "macget-rs/0.1 (POC)".into(),
            http: HttpMode::Auto,
            h2_conns: 1,
            header_timeout: Duration::from_secs(15),
            idle_timeout: Duration::from_secs(20),
            ramp: true,
        }
    }
}

impl Options {
    fn spec(&self) -> Spec {
        Spec {
            url: self.url.clone(),
            connections: self.connections,
            links: self.bond.iter().enumerate().map(|(i, id)| LinkRef { id: id.clone(), default: i == 0 }).collect(),
            stagger: self.stagger,
            write_buf: self.write_buf,
            max_attempts: self.max_attempts,
            stall_timeout: self.stall_timeout,
            user_agent: self.user_agent.clone(),
            headers: Default::default(),
            credential: None,
            route: Default::default(),
            http: self.http,
            h2_conns: self.h2_conns,
            header_timeout: self.header_timeout,
            idle_timeout: self.idle_timeout,
            ramp: self.ramp,
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct Report {
    pub bytes: u64,
    pub supports_range: bool,
    pub pieces_planned: usize,
    pub pieces_final: usize,
    pub splits: u64,
    pub retries: u64,
    pub final_workers: usize,
    /// (link name, bytes carried). One entry when not bonding.
    pub link_bytes: Vec<(String, u64)>,
    pub bonded: bool,
    /// "h2" or "http/1.1" (the default link's protocol).
    pub protocol: &'static str,
    /// 429/503 answers received.
    pub throttled: u64,
}

/// Where workers send requests: the URL after redirects, and its addresses.
/// Swapped as a whole when the download re-resolves.
#[derive(Debug)]
struct Dest {
    target: Target,
    addrs: Vec<SocketAddr>,
}

struct Ctx {
    dest: std::sync::RwLock<Arc<Dest>>,
    /// The probe followed a redirect, so a 401/403/404 on the final URL may
    /// be an expired signed URL rather than a real refusal.
    redirected: AtomicBool,
    /// Where the download starts, before redirects.
    start: Target,
    routes: Routes,
    total: u64,
    etag: Option<String>,
    probe_deadline: Duration,
    file: Arc<std::fs::File>,
    /// A write took longer than [`SLOW_WRITE`]: from then on writes run on
    /// the blocking pool so a slow disk can't stall the async workers (and
    /// with them the 250 ms tick).
    slow_disk: AtomicBool,
    /// Sent as `If-Range`: a strong ETag, else Last-Modified (`If-Range`
    /// can't carry a weak ETag). From the resumed run when resuming.
    validator: Option<String>,
    ranged: bool,
    /// The probe's connection was HTTP/2.
    h2: bool,
    write_buf: usize,
    max_attempts: u32,
    http: HttpMode,
    header_timeout: Duration,
    idle_timeout: Duration,
    total_written: AtomicU64,
    retries: AtomicU64,
    throttled: AtomicU64,
    /// Default-link workers that got a good response head and are reading its
    /// body right now. The host's real connection allowance when it throttles.
    streaming: AtomicU64,
    /// The most there have been at once: the host takes at least that many.
    peak: AtomicU64,
    /// The same over every link.
    receiving: AtomicU64,
    /// Responses with a good head, ever. Drives the ramp.
    heads_ok: AtomicU64,
}

impl Ctx {
    /// Forgets what a single stream wrote.
    fn start_over(&self, slice: &Slice) {
        let w = slice.written.swap(0, Ordering::AcqRel);
        self.total_written.fetch_sub(w, Ordering::Relaxed);
    }
}

/// The last byte of the only piece while the file's size isn't known.
const OPEN_END: u64 = u64::MAX - 1;

/// Smaller files get no open-ended requests (`Coordinator::reach`): stopping
/// one early wastes what is already on the way.
const MIN_REACH_TOTAL: u64 = 32 << 20;

/// What a worker needs to use one link.
struct LinkState {
    link: Link,
    /// An extra link, bound to its interface. Its failures are the link's
    /// problem and never the download's.
    pinned: bool,
    pool: Pool,
    policy: Arc<Policy>,
    bytes: Arc<AtomicU64>,
    /// Follow the redirects over this link instead of using the default
    /// link's answer: signed URLs are often tied to the address that asked.
    resolve: bool,
    own: tokio::sync::Mutex<Option<Arc<Dest>>>,
}

impl LinkState {
    /// This link again, with no connections and nothing resolved.
    fn fresh(&self, link: Link, resolve: bool) -> Arc<LinkState> {
        Arc::new(LinkState {
            link,
            pinned: self.pinned,
            pool: self.pool.empty(),
            policy: self.policy.clone(),
            bytes: self.bytes.clone(),
            resolve,
            own: Default::default(),
        })
    }

    /// Where this link's workers send requests.
    async fn dest(&self, ctx: &Ctx) -> Result<Arc<Dest>, FetchErr> {
        if !self.resolve {
            return Ok(ctx.dest.read().unwrap().clone());
        }
        let mut own = self.own.lock().await;
        if let Some(d) = own.as_ref() {
            return Ok(d.clone());
        }
        let probing = probe(&ctx.start, &ctx.routes, &self.link, &self.pool, &self.policy, ctx.http);
        let (pr, dest, _) = match tokio::time::timeout(ctx.probe_deadline, probing).await {
            Ok(Ok(p)) => p,
            Ok(Err(f)) => {
                return Err(match f.http_status {
                    Some(status) if is_busy(status) => FetchErr::Throttled { status, retry_after: f.retry_after },
                    Some(st) if st >= 500 => FetchErr::Again(f.message),
                    _ if f.kind == FailureKind::Network => FetchErr::Retryable(f.message),
                    _ => FetchErr::Fatal(f),
                })
            }
            Err(_) => return Err(FetchErr::Retryable(format!("probe: no answer in {:?}", ctx.probe_deadline))),
        };
        if pr.total.is_some_and(|t| t != ctx.total) || !pr.ranges || (ctx.etag.is_some() && pr.etag != ctx.etag) {
            return Err(FetchErr::Fatal(Fail::new(FailureKind::ValidatorChanged, "another file over this link", None)));
        }
        let dest = Arc::new(dest);
        *own = Some(dest.clone());
        Ok(dest)
    }
}

/// Why a worker gave a piece on an extra link back.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum LinkTrouble {
    /// The server won't serve this file over it.
    Rejected,
    /// It can't be used (bad certificate, busy through every attempt).
    Unusable,
    /// A connection failed.
    Lost,
    /// A connection failed that another worker already reported.
    LostToo,
    /// Its URL stopped working, as a signed one does when it expires.
    Moved,
}

/// Counts a worker in `Ctx::streaming` until dropped (also on abort).
struct Streaming<'a>(&'a AtomicU64);
impl Drop for Streaming<'_> {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}

/// A failure that ends the session.
#[derive(Debug, Clone)]
pub struct Fail {
    pub kind: FailureKind,
    pub message: String,
    pub http_status: Option<u16>,
    /// The answer's `Retry-After` (429/503 to a probe).
    retry_after: Option<Duration>,
    /// Nothing answered there, so another way to the server is worth a try.
    unreached: bool,
    /// The proxy (host and port) that wants a password.
    proxy: Option<(String, u16)>,
}

impl Fail {
    fn new(kind: FailureKind, message: impl Into<String>, http_status: Option<u16>) -> Self {
        Fail { kind, message: message.into(), http_status, retry_after: None, unreached: false, proxy: None }
    }

    /// A status the download can't get past.
    fn status(st: u16) -> Self {
        let kind = if matches!(st, 401 | 407) { FailureKind::AuthRequired } else { FailureKind::HttpStatus };
        Fail::new(kind, format!("HTTP {st}"), Some(st))
    }
}

impl std::fmt::Display for Fail {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

#[derive(Debug)]
enum FetchErr {
    /// Never retried: the server can't serve this download correctly.
    Fatal(Fail),
    /// The URL moved under us (a 3xx on a worker request, or 401/403/404
    /// after the probe followed a redirect): re-resolve, or fail with this.
    Moved(Fail),
    /// The connection failed.
    Retryable(String),
    /// As `Retryable`, but another worker sharing the connection reported it.
    LostToo(String),
    /// The server answered and may do better next time.
    Again(String),
    /// A 401 or 407 that the same request, signed again, can get past.
    SignIn(String),
    /// 429 / 503: the host wants fewer connections from us (`Retry-After`, if sent).
    Throttled { status: u16, retry_after: Option<Duration> },
}

enum Outcome {
    Ok,
    Fatal(Fail),
    Moved(Fail),
    /// `attempts` counts only real failures: 429/503 are the host asking us
    /// to wait, not a broken piece, so they never move a piece toward the
    /// cap that fails the download.
    /// `truncated`: the last attempt delivered some bytes but not all.
    Exhausted { attempts: u32, progressed: bool, truncated: bool },
    /// Something about the extra link it ran on; says nothing about the piece.
    Link(LinkTrouble),
}

enum Ev {
    Done { id: u64, outcome: Outcome },
    /// An attempt on the default link failed having moved < 16 KiB.
    NoProgress,
    /// A worker on the default link got 429/503.
    Throttled { id: u64, wait: Duration },
}

/// A piece's bytes, shared with the worker moving them. The coordinator can
/// move the end while the worker runs: a request costs time on a host that
/// limits them, so a running one is better kept than replaced.
struct Slice {
    start: u64,
    written: AtomicU64,
    bounds: std::sync::Mutex<Bounds>,
}

struct Bounds {
    /// Inclusive.
    end: u64,
    /// The worker is writing, or has written, everything before this offset.
    claimed: u64,
}

impl Slice {
    fn new(start: u64, end: u64, written: u64) -> Arc<Slice> {
        Arc::new(Slice { start, written: AtomicU64::new(written), bounds: std::sync::Mutex::new(Bounds { end, claimed: start + written }) })
    }

    fn end(&self) -> u64 {
        self.bounds.lock().unwrap().end
    }

    fn set_end(&self, end: u64) {
        self.bounds.lock().unwrap().end = end;
    }

    /// How many of the `n` bytes at `pos` are still this piece's. Those are
    /// the worker's to write: a later split can't take them.
    fn claim(&self, pos: u64, n: u64) -> u64 {
        let mut b = self.bounds.lock().unwrap();
        let n = n.min((b.end + 1).saturating_sub(pos));
        b.claimed = pos + n;
        n
    }

    /// The worker is gone: only what it finished writing counts.
    fn unclaim(&self) {
        let mut b = self.bounds.lock().unwrap();
        b.claimed = self.start + self.written.load(Ordering::Acquire);
    }

    /// Gives away the far half of what the worker hasn't claimed.
    fn split_off(&self, id: u64, ids: &mut impl FnMut() -> u64) -> Option<Span> {
        let mut b = self.bounds.lock().unwrap();
        let done = (b.claimed - self.start).max(self.written.load(Ordering::Acquire));
        let whole = Span { id, start: self.start, end: b.end, written: done };
        let d = plan::next_split(&[whole], plan::MIN_SPLIT_BYTES, ids)?;
        b.end = d.shrunken.end;
        Some(d.new_piece)
    }
}

struct Piece {
    id: u64,
    slice: Arc<Slice>,
    attempts: u32,
}

impl Piece {
    fn new(s: Span) -> Piece {
        Piece { id: s.id, slice: Slice::new(s.start, s.end, s.written), attempts: 0 }
    }

    fn span(&self) -> Span {
        Span { id: self.id, start: self.slice.start, end: self.slice.end(), written: self.written() }
    }

    fn written(&self) -> u64 {
        self.slice.written.load(Ordering::Acquire)
    }
}

struct Running {
    handle: JoinHandle<()>,
    link: usize,
    /// The last byte it may have asked for, past its own piece.
    reach: u64,
    /// The host refused it (429/503): it is waiting to ask again.
    refused: bool,
}

pub struct ProbeResult {
    pub total: Option<u64>,
    pub ranges: bool,
    pub etag: Option<String>,
    pub last_modified: Option<String>,
    pub content_disposition: Option<String>,
    pub content_type: Option<String>,
}

impl ProbeResult {
    fn from_headers(h: &hyper::HeaderMap, total: Option<u64>, ranges: bool) -> Self {
        ProbeResult {
            total,
            ranges,
            etag: header_str(h, header::ETAG),
            last_modified: header_str(h, header::LAST_MODIFIED),
            content_disposition: header_str(h, header::CONTENT_DISPOSITION),
            content_type: header_str(h, header::CONTENT_TYPE),
        }
    }
}

/// The `If-Range` value for these validators.
fn if_range_validator(etag: Option<&str>, last_modified: Option<&str>) -> Option<String> {
    match etag {
        Some(e) if !e.starts_with("W/") => Some(e.to_string()),
        _ => last_modified.map(str::to_string),
    }
}

fn header_str(h: &hyper::HeaderMap, name: header::HeaderName) -> Option<String> {
    h.get(name).and_then(|v| v.to_str().ok()).map(str::to_string)
}

fn request(target: &Target, policy: &Policy, method: Method, h2: bool) -> hyper::http::request::Builder {
    // HTTP/2 takes the authority from the URI (`:authority`); HTTP/1.1 needs
    // origin-form plus a Host header.
    let b = if h2 {
        Request::builder().uri(target.absolute())
    } else {
        let uri = if target.needs_absolute_form() { target.absolute() } else { target.path_and_query() };
        Request::builder().uri(uri).header(header::HOST, target.authority())
    };
    let for_proxy = target.proxy_authorization(method.as_str());
    let b = policy.apply(b.method(method), target);
    match for_proxy {
        Some(a) => b.header(header::PROXY_AUTHORIZATION, a),
        None => b,
    }
}

/// Longest `Retry-After` honoured.
const RETRY_AFTER_CAP: Duration = Duration::from_secs(120);

/// `Retry-After` in delta-seconds or as an HTTP-date (RFC 9110 §10.2.3),
/// capped at 120 s.
fn retry_after(h: &hyper::HeaderMap) -> Option<Duration> {
    let v = h.get(header::RETRY_AFTER)?.to_str().ok()?.trim();
    let wait = match v.parse::<u64>() {
        Ok(secs) => Duration::from_secs(secs),
        Err(_) => {
            let at = http_date(v)?;
            let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).ok()?.as_secs();
            Duration::from_secs(at.saturating_sub(now))
        }
    };
    Some(wait.min(RETRY_AFTER_CAP))
}

/// Seconds since 1970 for an IMF-fixdate, `Sun, 06 Nov 1994 08:49:37 GMT`
/// (the only form senders may generate).
fn http_date(v: &str) -> Option<u64> {
    let parts: Vec<&str> = v.split_whitespace().collect();
    let [_, day, mon, year, time, "GMT"] = parts.as_slice() else { return None };
    let day: i64 = day.parse().ok()?;
    let year: i64 = year.parse().ok()?;
    const MONTHS: [&str; 12] = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
    let mon = MONTHS.iter().position(|m| m == mon)? as i64 + 1;
    let hms: Vec<i64> = time.split(':').map(|x| x.parse().ok()).collect::<Option<_>>()?;
    let [h, m, sec] = hms.as_slice() else { return None };
    // Days from civil (Howard Hinnant).
    let y = if mon <= 2 { year - 1 } else { year };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * (mon + if mon > 2 { -3 } else { 9 }) + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146097 + doe - 719468;
    u64::try_from(days * 86400 + h * 3600 + m * 60 + sec).ok()
}

const MAX_REDIRECTS: usize = 5;

/// The proxy wants a password. Never the server's: that one isn't sent to it.
fn proxy_auth(r: &net::ProxyRefused) -> Fail {
    let kind = match r.why {
        net::Refusal::Password => FailureKind::AuthRequired,
        net::Refusal::Scheme => FailureKind::Unsupported,
    };
    Fail { proxy: Some((r.host.clone(), r.port)), ..Fail::new(kind, r.to_string(), Some(407)) }
}

/// What a 407 to a request for `t` means: `Ok` to send it again. `None`: it
/// came through a tunnel, so it isn't the proxy's.
fn proxy_refused(t: &Target, sent: &hyper::HeaderMap, h: &hyper::HeaderMap) -> Option<Result<(), Fail>> {
    let proxy = t.proxy.as_ref().filter(|_| t.needs_absolute_form())?;
    let offers = h.get_all(header::PROXY_AUTHENTICATE).iter().filter_map(|v| v.to_str().ok());
    Some(proxy.on_refused(sent.get(header::PROXY_AUTHORIZATION), offers).map_err(|r| proxy_auth(&r)))
}

/// Trying again can't help: a bad certificate, or a proxy that wants a password
/// or speaks another protocol.
fn is_final_connect_error(e: &anyhow::Error) -> bool {
    request::is_certificate_error(e) || e.is::<net::ProxyRefused>() || e.is::<net::ProxyNotUnderstood>()
}

fn connect_fail(what: &str, e: anyhow::Error) -> Fail {
    if let Some(r) = e.downcast_ref::<net::ProxyRefused>() {
        return proxy_auth(r);
    }
    if e.is::<net::ProxyNotUnderstood>() {
        return Fail::new(FailureKind::Unsupported, net::ProxyNotUnderstood.to_string(), None);
    }
    let kind = if request::is_certificate_error(&e) { FailureKind::TlsCertificate } else { FailureKind::Network };
    Fail { unreached: e.is::<net::NotReached>(), ..Fail::new(kind, format!("{what}: {e:#}"), None) }
}

/// One probe request's answer.
enum Hop {
    Done(ProbeResult),
    Redirect(Target),
    /// Same URL again (the credential was just unlocked by a challenge).
    Again,
}

fn status_is_redirect(st: StatusCode) -> bool {
    matches!(st.as_u16(), 301 | 302 | 303 | 307 | 308)
}

/// Follows `Location`. From https to http too, as some mirrors ask: that is
/// another origin, so no password or cookie goes along. `pinned`: not on an
/// extra link, which the download can do without.
fn follow(from: &Target, h: &hyper::HeaderMap, pinned: bool) -> Result<Target, Fail> {
    let loc = header_str(h, header::LOCATION).ok_or_else(|| Fail::new(FailureKind::HttpStatus, "redirect without Location", None))?;
    let to = request::redirect_target(from, &loc).map_err(|e| Fail::new(FailureKind::BadUrl, format!("redirect: {e:#}"), None))?;
    if pinned && from.tls && !to.tls {
        return Err(Fail::new(FailureKind::Unsupported, "redirect from https to http on an extra link", None));
    }
    Ok(to)
}

/// Classifies a non-success probe status (`Ok(Hop::Again)` to retry).
/// `sent`: the request's headers.
fn probe_status(t: &Target, link: &Link, policy: &Policy, sent: &hyper::HeaderMap, st: StatusCode, h: &hyper::HeaderMap) -> Result<Hop, Fail> {
    if status_is_redirect(st) {
        return follow(t, h, link.is_pinned()).map(Hop::Redirect);
    }
    if st == StatusCode::UNAUTHORIZED {
        return match policy.on_unauthorized(t, sent.get(header::AUTHORIZATION), h) {
            Challenge::Retry => Ok(Hop::Again),
            Challenge::Unsupported => Err(Fail::new(FailureKind::Unsupported, "authentication scheme other than Basic or Digest", Some(401))),
            Challenge::AuthRequired => Err(Fail::status(401)),
        };
    }
    if st == StatusCode::PROXY_AUTHENTICATION_REQUIRED {
        if let Some(refused) = proxy_refused(t, sent, h) {
            return refused.map(|()| Hop::Again);
        }
    }
    Err(Fail { retry_after: retry_after(h), ..Fail::status(st.as_u16()) })
}

/// The host is full or overloaded for now. Says nothing about the file.
fn is_busy(st: u16) -> bool {
    matches!(st, 429 | 503)
}

/// One hop: HEAD, then `GET Range: bytes=0-0` if HEAD fails or isn't allowed.
/// `others`: there is another way to this server.
async fn probe_hop(t: &Target, others: bool, addrs: &[SocketAddr], link: &Link, pool: &Pool, policy: &Policy, mode: HttpMode) -> Result<Hop, Fail> {
    let head = async {
        let mut s = match pool.take() {
            Some(s) => s,
            None => pool.connect(t, addrs, link, mode).await?,
        };
        s.ready().await?;
        let h2 = s.is_h2();
        let req = request(t, policy, Method::HEAD, h2).body(Empty::new())?;
        let sent = req.headers().clone();
        let resp = s.send_request(req).await?;
        policy.store_cookies(t, resp.headers());
        let st = resp.status();
        let h = resp.headers().clone();
        drop(resp);
        // A host that limits connections can go on refusing this one after it
        // has room again, so the next request needs a new one. Proxies often
        // close theirs after a 407.
        if !is_busy(st.as_u16()) && st != StatusCode::PROXY_AUTHENTICATION_REQUIRED {
            pool.put(s);
        }
        Ok::<_, anyhow::Error>((st, h, sent))
    };
    match head.await {
        Ok((st, h, _)) if st.is_success() => {
            let total = header_str(&h, header::CONTENT_LENGTH).and_then(|v| v.parse().ok());
            let ranges = header_str(&h, header::ACCEPT_RANGES).map(|v| v.eq_ignore_ascii_case("bytes")).unwrap_or(false);
            return Ok(Hop::Done(ProbeResult::from_headers(&h, total, ranges)));
        }
        Ok((st, h, sent)) if status_is_redirect(st) || st == StatusCode::UNAUTHORIZED => return probe_status(t, link, policy, &sent, st, &h),
        // The proxy's answer, which a GET won't change.
        Ok((st, h, sent)) if st == StatusCode::PROXY_AUTHENTICATION_REQUIRED && t.needs_absolute_form() => return probe_status(t, link, policy, &sent, st, &h),
        Ok((st, _, _)) => debug(format_args!("probe: HEAD returned {st}, trying a ranged GET")),
        Err(e) if is_final_connect_error(&e) || (others && e.is::<net::NotReached>()) => return Err(connect_fail("probe", e)),
        Err(e) => debug(format_args!("probe: HEAD failed ({e:#}), trying a ranged GET")),
    }
    // Fallback: tiny ranged GET. Only the head matters. An HTTP/1.1
    // connection is dropped rather than draining a possibly-huge 200 body; on
    // HTTP/2 dropping the response resets just that stream.
    let get = async {
        let mut s = match pool.take() {
            Some(s) => s,
            None => pool.connect(t, addrs, link, mode).await?,
        };
        s.ready().await?;
        let h2 = s.is_h2();
        let req = request(t, policy, Method::GET, h2).header(header::RANGE, "bytes=0-0").body(Empty::new())?;
        let sent = req.headers().clone();
        let resp = s.send_request(req).await?;
        policy.store_cookies(t, resp.headers());
        Ok::<_, anyhow::Error>((resp.status(), resp.headers().clone(), sent))
    };
    let (st, h, sent) = get.await.map_err(|e| connect_fail("probe", e))?;
    if st == StatusCode::PARTIAL_CONTENT {
        let total = header_str(&h, header::CONTENT_RANGE).and_then(|cr| cr.rsplit('/').next().and_then(|t| t.parse().ok()));
        Ok(Hop::Done(ProbeResult::from_headers(&h, total, true)))
    } else if st.is_success() {
        let total = header_str(&h, header::CONTENT_LENGTH).and_then(|v| v.parse().ok());
        Ok(Hop::Done(ProbeResult::from_headers(&h, total, false)))
    } else {
        probe_status(t, link, policy, &sent, st, &h)
    }
}

/// The ways to reach `t`, in the order to try them.
async fn ways_to(t: &Target, routes: &Routes, link: &Link) -> Result<VecDeque<Option<net::Proxy>>, Fail> {
    let mut ways = routes.to(t).await;
    if ways.is_empty() {
        return Err(Fail::new(FailureKind::Unsupported, "no telling which proxy leads to the server", None));
    }
    if link.is_pinned() {
        // An extra link must go the way the default one does, and it can't
        // through a proxy, which needn't be reachable from there.
        ways.truncate(1);
        if ways[0].is_some() {
            return Err(Fail::new(FailureKind::Unsupported, "extra links don't go through a proxy", None));
        }
    }
    Ok(ways.into())
}

/// Takes the first of `ways` whose address is known.
async fn next_way(t: &Target, ways: &mut VecDeque<Option<net::Proxy>>) -> Result<(Target, Vec<SocketAddr>), Fail> {
    let mut last = Fail::new(FailureKind::Network, "no way to the server left", None);
    while let Some(proxy) = ways.pop_front() {
        let t = t.clone().via(proxy);
        match net::resolve(&t).await {
            Ok(addrs) => return Ok((t, addrs)),
            Err(e) => last = Fail::new(FailureKind::Network, format!("{e:#}"), None),
        }
    }
    Err(last)
}

/// `RangeProbe.probe`, following up to 5 redirects. Returns the answer and
/// where workers should go. `pool` ends up holding connections to that
/// final origin only.
async fn probe(start: &Target, routes: &Routes, link: &Link, pool: &Pool, policy: &Policy, mode: HttpMode) -> Result<(ProbeResult, Dest, bool), Fail> {
    let mut ways = ways_to(start, routes, link).await?;
    let (mut t, mut addrs) = next_way(start, &mut ways).await?;
    let mut hops = 0;
    let mut tries = 0;
    loop {
        tries += 1;
        let hop = match probe_hop(&t, !ways.is_empty(), &addrs, link, pool, policy, mode).await {
            Err(f) if f.unreached && !ways.is_empty() => {
                debug(format_args!("probe: {}, trying the next way there", f.message));
                (t, addrs) = next_way(&t, &mut ways).await?;
                tries -= 1;
                continue;
            }
            hop => hop?,
        };
        if !link.is_pinned() {
            routes.worked(&t);
        }
        match hop {
            Hop::Done(pr) => return Ok((pr, Dest { target: t, addrs }, hops > 0)),
            Hop::Again if tries <= MAX_REDIRECTS + 2 => {}
            Hop::Again => return Err(Fail::status(401)),
            Hop::Redirect(next) => {
                hops += 1;
                if hops > MAX_REDIRECTS {
                    return Err(Fail::new(FailureKind::HttpStatus, format!("more than {MAX_REDIRECTS} redirects"), None));
                }
                debug(format_args!("probe: redirect {hops}"));
                if request::Origin::of(&next) != request::Origin::of(&t) {
                    pool.reset();
                    ways = ways_to(&next, routes, link).await?;
                    (t, addrs) = next_way(&next, &mut ways).await?;
                } else {
                    t = next;
                }
            }
        }
    }
}

/// `probe`, asking again while the host answers 429/503, as workers do: up to
/// `max_attempts` times, waiting at least `Retry-After`. Gives up rather than
/// wait past `stall_timeout` in all; coming back later is the caller's call.
async fn patient_probe(start: &Target, routes: &Routes, link: &Link, pool: &Pool, policy: &Policy, spec: &Spec, deadline: Duration) -> Result<(ProbeResult, Dest, bool), Fail> {
    let began = Instant::now();
    let mut attempt = 0;
    loop {
        attempt += 1;
        let fail = match tokio::time::timeout(deadline, probe(start, routes, link, pool, policy, spec.http)).await {
            Ok(Ok(p)) => return Ok(p),
            Ok(Err(f)) => f,
            Err(_) => return Err(Fail::new(FailureKind::Network, format!("probe: no answer in {deadline:?}"), None)),
        };
        if !fail.http_status.is_some_and(is_busy) || attempt >= spec.max_attempts {
            return Err(fail);
        }
        let delay = Duration::from_secs_f64(plan::retry_delay_secs(attempt, rand01(attempt.into()))).max(fail.retry_after.unwrap_or_default());
        if began.elapsed() + delay > spec.stall_timeout {
            return Err(fail);
        }
        debug(format_args!("probe attempt {attempt}: {}, asking again in {delay:?}", fail.message));
        tokio::time::sleep(delay).await;
        // The next try starts from the original URL, maybe on another origin.
        pool.reset();
    }
}

type LogSink = Box<dyn Fn(&str) + Send + Sync>;
static LOG_SINK: std::sync::RwLock<Option<LogSink>> = std::sync::RwLock::new(None);

/// Sends engine decisions to `sink` instead of stderr; `None` restores
/// stderr. Lines never contain header values or credentials.
pub fn set_log_sink(sink: Option<LogSink>) {
    *LOG_SINK.write().unwrap() = sink;
}

/// Engine decisions go to the log sink when one is set, else to stderr when
/// `MACGET_RS_DEBUG=1`.
fn debug(args: std::fmt::Arguments) {
    if let Some(sink) = LOG_SINK.read().unwrap().as_ref() {
        sink(&args.to_string());
        return;
    }
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    if *ON.get_or_init(|| std::env::var_os("MACGET_RS_DEBUG").is_some()) {
        eprintln!("[macget-rs] {args}");
    }
}

/// A URL that makes the session panic, so callers can test that a panic
/// becomes `Failed { kind: Internal }`. No real URL has this scheme (it
/// would otherwise fail as `BadUrl`).
#[doc(hidden)]
pub const TEST_PANIC_URL: &str = "macget-test:panic";

/// Longest a worker holds received bytes before writing them.
const FLUSH_INTERVAL: Duration = Duration::from_millis(250);

/// One `pwrite` that took longer than this moves the session's writes to the
/// blocking pool (R4 in the plan).
const SLOW_WRITE: Duration = Duration::from_millis(20);

/// Test hook: every write first sleeps this long (nanoseconds).
static TEST_WRITE_DELAY: AtomicU64 = AtomicU64::new(0);

/// Simulates a slow disk in tests: every positional write first blocks its
/// thread for `d`. Process-wide.
#[doc(hidden)]
pub fn set_test_write_delay(d: Duration) {
    TEST_WRITE_DELAY.store(d.as_nanos() as u64, Ordering::Relaxed);
}

fn pwrite(file: &std::fs::File, buf: &[u8], at: u64) -> std::io::Result<()> {
    let delay = TEST_WRITE_DELAY.load(Ordering::Relaxed);
    if delay > 0 {
        std::thread::sleep(Duration::from_nanos(delay));
    }
    // pwrite(2): positional, no shared seek, no lock between workers.
    file.write_all_at(buf, at)
}

/// Writes `buf` at `pos` and counts it. Empties `buf`. `true`: the piece ends
/// before the buffer did, and the rest was dropped.
async fn write_out(ctx: &Ctx, link: &LinkState, buf: &mut Vec<u8>, pos: &mut u64, slice: &Slice) -> Result<bool, FetchErr> {
    let ours = slice.claim(*pos, buf.len() as u64) as usize;
    let cut = ours < buf.len();
    buf.truncate(ours);
    if buf.is_empty() {
        return Ok(cut);
    }
    let disk = |e: std::io::Error| FetchErr::Fatal(Fail::new(FailureKind::Disk, format!("write: {e}"), None));
    if ctx.slow_disk.load(Ordering::Relaxed) {
        let (file, data, at) = (ctx.file.clone(), std::mem::take(buf), *pos);
        let (data, r) = tokio::task::spawn_blocking(move || {
            let r = pwrite(&file, &data, at);
            (data, r)
        })
        .await
        .map_err(|e| FetchErr::Fatal(Fail::new(FailureKind::Internal, format!("write task: {e}"), None)))?;
        *buf = data;
        r.map_err(disk)?;
    } else {
        let t = Instant::now();
        pwrite(&ctx.file, buf, *pos).map_err(disk)?;
        if t.elapsed() > SLOW_WRITE && !ctx.slow_disk.swap(true, Ordering::Relaxed) {
            debug(format_args!("a write took {:?}: moving writes to the blocking pool", t.elapsed()));
        }
    }
    let n = buf.len() as u64;
    *pos += n;
    slice.written.fetch_add(n, Ordering::AcqRel);
    ctx.total_written.fetch_add(n, Ordering::Relaxed);
    link.bytes.fetch_add(n, Ordering::Relaxed);
    buf.clear();
    Ok(cut)
}

/// `reach`: the last byte worth asking for, should the piece grow meanwhile.
async fn fetch(ctx: &Ctx, link: &LinkState, slice: &Slice, reach: u64) -> Result<(), FetchErr> {
    use FetchErr::*;
    if !ctx.ranged {
        // The server always sends the file from its beginning, also after a
        // restart that left an earlier worker's count behind.
        ctx.start_over(slice);
    }
    let offset = slice.start + slice.written.load(Ordering::Acquire);
    if offset > slice.end() {
        return Ok(());
    }
    let pool = &link.pool;
    let dest = link.dest(ctx).await?;
    let mut sender: Sender = match pool.take() {
        Some(s) => s,
        None => pool.connect(&dest.target, &dest.addrs, &link.link, ctx.http).await.map_err(|e| {
            if is_final_connect_error(&e) {
                Fatal(connect_fail("connect", e))
            } else {
                Retryable(format!("connect: {e:#}"))
            }
        })?,
    };
    match exchange(ctx, &dest.target, link, &mut sender, offset, slice, reach).await {
        Ok(true) => {
            pool.put(sender);
            Ok(())
        }
        Ok(false) => Ok(()),
        Err(e) => {
            Err(match e {
                Retryable(m) if !pool.discard(&sender) => LostToo(m),
                Again(m) => {
                    pool.discard(&sender);
                    Again(m)
                }
                e => e,
            })
        }
    }
}

/// Sends the request and streams the body into the file. `Ok(true)` = the
/// connection is clean and can be reused.
#[allow(clippy::too_many_arguments)]
async fn exchange(ctx: &Ctx, target: &Target, link: &LinkState, sender: &mut Sender, offset: u64, slice: &Slice, reach: u64) -> Result<bool, FetchErr> {
    use FetchErr::*;
    sender.ready().await.map_err(|e| Retryable(format!("conn not ready: {e}")))?;

    // Stopping early costs an HTTP/1.1 connection but only a stream on HTTP/2.
    let end = if sender.is_h2() { slice.end().max(reach) } else { slice.end() };
    let mut rb = request(target, &link.policy, Method::GET, sender.is_h2());
    if ctx.ranged {
        rb = rb.header(header::RANGE, format!("bytes={offset}-{end}"));
        if let Some(v) = &ctx.validator {
            rb = rb.header(header::IF_RANGE, v.as_str());
        }
    }
    let req = rb.body(Empty::<Bytes>::new()).map_err(|e| Fatal(Fail::new(FailureKind::Internal, format!("request: {e}"), None)))?;
    let sent = req.headers().clone();
    let resp = match tokio::time::timeout(ctx.header_timeout, sender.send_request(req)).await {
        Ok(r) => r.map_err(|e| Retryable(format!("send: {e}")))?,
        Err(_) => return Err(Retryable(format!("no response head in {:?}", ctx.header_timeout))),
    };

    link.policy.store_cookies(target, resp.headers());
    // RangeResponseValidator.validate
    let st = resp.status().as_u16();
    if status_is_redirect(resp.status()) {
        return Err(Moved(Fail::new(FailureKind::HttpStatus, format!("HTTP {st}: the URL moved"), Some(st))));
    }
    if st == 401 {
        return Err(match link.policy.on_unauthorized(target, sent.get(header::AUTHORIZATION), resp.headers()) {
            Challenge::Retry => SignIn("HTTP 401: signing in".into()),
            Challenge::Unsupported => Fatal(Fail::new(FailureKind::Unsupported, "authentication scheme other than Basic or Digest", Some(401))),
            Challenge::AuthRequired if ctx.redirected.load(Ordering::Acquire) => Moved(Fail::status(401)),
            Challenge::AuthRequired => Fatal(Fail::status(401)),
        });
    }
    if st == 407 {
        if let Some(refused) = proxy_refused(target, &sent, resp.headers()) {
            return Err(refused.map_or_else(Fatal, |()| SignIn("HTTP 407: signing in to the proxy".into())));
        }
    }
    if matches!(st, 403 | 404) && ctx.redirected.load(Ordering::Acquire) {
        return Err(Moved(Fail::status(st)));
    }
    if ctx.ranged {
        if st == 200 {
            // With If-Range, a full 200 means the validator no longer matches.
            return Err(Fatal(if ctx.validator.is_some() {
                Fail::new(FailureKind::ValidatorChanged, "the file changed on the server (If-Range answered 200)", Some(200))
            } else {
                Fail::new(FailureKind::HttpStatus, "server refused Range (HTTP 200)", Some(200))
            }));
        }
        if st == 206 {
            let expected = format!("bytes {offset}-{end}/");
            if let Some(cr) = resp.headers().get(header::CONTENT_RANGE).and_then(|v| v.to_str().ok()) {
                if !cr.starts_with(&expected) {
                    return Err(Fatal(Fail::new(
                        FailureKind::WrongContentRange,
                        format!("wrong Content-Range: expected {expected}<total>, got {cr}"),
                        Some(206),
                    )));
                }
            }
        }
    }
    let ok = if ctx.ranged { st == 206 } else { (200..300).contains(&st) };
    if !ok {
        // isTerminalHTTPStatus + auth; 429/503 and everything else retry.
        return Err(match st {
            401 | 403 | 404 | 407 | 410 | 451 => Fatal(Fail::status(st)),
            429 | 503 => Throttled { status: st, retry_after: retry_after(resp.headers()) },
            // Over an extra link any other refusal is about the link.
            300..=499 if link.pinned => Fatal(Fail::status(st)),
            _ => Again(format!("HTTP {st}")),
        });
    }

    ctx.heads_ok.fetch_add(1, Ordering::AcqRel);
    ctx.receiving.fetch_add(1, Ordering::AcqRel);
    let _receiving = Streaming(&ctx.receiving);
    let _streaming = (!link.pinned).then(|| {
        let now = ctx.streaming.fetch_add(1, Ordering::AcqRel) + 1;
        ctx.peak.fetch_max(now, Ordering::AcqRel);
        Streaming(&ctx.streaming)
    });
    let limit = end + 1;
    let mut pos = offset;
    let mut buf: Vec<u8> = Vec::with_capacity(ctx.write_buf);

    let mut body = resp.into_body();
    let mut last_flush = Instant::now();
    let clean_end;
    // The server ended the body, as opposed to us stopping at the piece's end.
    let mut ended = false;
    loop {
        let next = match tokio::time::timeout(ctx.idle_timeout, body.frame()).await {
            Ok(n) => n,
            Err(_) => {
                write_out(ctx, link, &mut buf, &mut pos, slice).await?;
                return Err(Retryable(format!("no body bytes in {:?}", ctx.idle_timeout)));
            }
        };
        match next {
            Some(Ok(frame)) => {
                let Ok(data) = frame.into_data() else { continue };
                let room = (limit - pos) as usize - buf.len();
                let usable = data.len().min(room);
                buf.extend_from_slice(&data[..usable]);
                // The shared speed limit, charged per frame so pacing is
                // smooth.
                crate::rate::consume(usable as u64).await;
                // Flush when the buffer is full *or* has aged 250 ms. Without
                // the age bound a slow connection (e.g. 40 KB/s) holds a 1 MiB
                // buffer for ~25 s: progress is invisible to the 30 s stall
                // watchdog, and every cancel (split, demotion, stall restart)
                // throws the unflushed bytes away. Seen as "stalled" on OVH.
                let mut cut = false;
                if buf.len() >= ctx.write_buf || last_flush.elapsed() >= FLUSH_INTERVAL {
                    cut = write_out(ctx, link, &mut buf, &mut pos, slice).await?;
                    last_flush = Instant::now();
                }
                let have = pos + buf.len() as u64;
                if cut || have >= limit || have > slice.end() {
                    // Got everything we asked for, or all of the piece. If
                    // the server framed more, the connection can't be reused.
                    clean_end = usable == data.len() && body.is_end_stream();
                    break;
                }
            }
            Some(Err(e)) => {
                write_out(ctx, link, &mut buf, &mut pos, slice).await?;
                return Err(Retryable(format!("body: {e}")));
            }
            None => {
                clean_end = true;
                ended = true;
                break;
            }
        }
    }
    write_out(ctx, link, &mut buf, &mut pos, slice).await?;
    // A piece that grew meanwhile isn't short: its rest gets a new worker.
    if ended && pos < limit.min(slice.end() + 1) && end != OPEN_END {
        return Err(Retryable(format!("short body: {} of {} bytes", pos - offset, limit - offset)));
    }
    Ok(clean_end)
}

fn rand01(seed: u64) -> f64 {
    let mut x = seed ^ (Instant::now().elapsed().as_nanos() as u64) ^ 0x9E37_79B9_7F4A_7C15;
    x ^= std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos() as u64).unwrap_or(1);
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    (x.wrapping_mul(0x2545_F491_4F6C_DD1D) >> 11) as f64 / (1u64 << 53) as f64
}

/// What a failure on an extra link says about the link. `None`: not the
/// link's doing (a disk error), or worth another try in place.
fn link_trouble(e: &FetchErr) -> Option<LinkTrouble> {
    match e {
        FetchErr::Fatal(f) => match f.kind {
            FailureKind::Disk | FailureKind::Internal => None,
            FailureKind::TlsCertificate => Some(LinkTrouble::Unusable),
            _ => Some(LinkTrouble::Rejected),
        },
        FetchErr::Moved(_) => Some(LinkTrouble::Moved),
        FetchErr::Retryable(_) => Some(LinkTrouble::Lost),
        FetchErr::LostToo(_) => Some(LinkTrouble::LostToo),
        FetchErr::Again(_) | FetchErr::SignIn(_) | FetchErr::Throttled { .. } => None,
    }
}

/// One piece, with its retries.
async fn worker(ctx: Arc<Ctx>, id: u64, slice: Arc<Slice>, reach: u64, link: Arc<LinkState>, tx: mpsc::UnboundedSender<Ev>) {
    let written = &slice.written;
    let at_spawn = written.load(Ordering::Acquire);
    let mut attempt = 0u32;
    // Attempts that count toward the piece's cap (not 429/503).
    let mut counted = 0u32;
    let mut sign_ins = 0;
    loop {
        attempt += 1;
        let before = written.load(Ordering::Acquire);
        let got = fetch(&ctx, &link, &slice, reach).await;
        match &got {
            // An expired nonce, usually. Says nothing about the connection or
            // the host, so it costs neither a wait nor an attempt.
            Err(FetchErr::SignIn(m)) if sign_ins < net::MAX_SIGN_INS => {
                debug(format_args!("piece {id}: {m}"));
                sign_ins += 1;
                attempt -= 1;
                continue;
            }
            _ => sign_ins = 0,
        }
        match got {
            Ok(()) => {
                let _ = tx.send(Ev::Done { id, outcome: Outcome::Ok });
                return;
            }
            // An extra link's failure gives the piece back at once; the
            // coordinator decides about the link.
            Err(e) if link.pinned && link_trouble(&e).is_some() => {
                debug(format_args!("piece {id} over {}: {e:?}", link.link.name));
                ctx.retries.fetch_add(1, Ordering::Relaxed);
                let _ = tx.send(Ev::Done { id, outcome: Outcome::Link(link_trouble(&e).unwrap()) });
                return;
            }
            Err(FetchErr::Fatal(m)) => {
                let _ = tx.send(Ev::Done { id, outcome: Outcome::Fatal(m) });
                return;
            }
            Err(FetchErr::Moved(m)) => {
                let _ = tx.send(Ev::Done { id, outcome: Outcome::Moved(m) });
                return;
            }
            Err(e @ (FetchErr::Retryable(_) | FetchErr::LostToo(_) | FetchErr::Again(_) | FetchErr::SignIn(_) | FetchErr::Throttled { .. })) => {
                let mut floor = Duration::ZERO;
                let refused = matches!(e, FetchErr::Throttled { .. });
                match e {
                    FetchErr::Throttled { status, retry_after } => {
                        debug(format_args!("piece {id} attempt {attempt}: HTTP {status}, Retry-After {retry_after:?}"));
                        ctx.throttled.fetch_add(1, Ordering::Relaxed);
                        floor = retry_after.unwrap_or_default();
                        if !link.pinned {
                            let _ = tx.send(Ev::Throttled { id, wait: floor });
                        }
                    }
                    FetchErr::Retryable(m) | FetchErr::LostToo(m) | FetchErr::Again(m) | FetchErr::SignIn(m) => {
                        counted += 1;
                        debug(format_args!("piece {id} attempt {attempt}: {m}"));
                    }
                    FetchErr::Fatal(_) | FetchErr::Moved(_) => unreachable!(),
                }
                ctx.retries.fetch_add(1, Ordering::Relaxed);
                let got = written.load(Ordering::Acquire).saturating_sub(before);
                if !ctx.ranged {
                    // No-Range streams restart from byte 0.
                    ctx.start_over(&slice);
                }
                // Only default-link workers feed demotion (pinned links say nothing about the host).
                // A refusal has its own rule (`Coordinator::refused`).
                if !link.pinned && !refused && got < plan::PROGRESS_CUTOFF {
                    let _ = tx.send(Ev::NoProgress);
                }
                if attempt >= ctx.max_attempts && link.pinned {
                    let _ = tx.send(Ev::Done { id, outcome: Outcome::Link(LinkTrouble::Unusable) });
                    return;
                }
                if attempt >= ctx.max_attempts {
                    let progressed = written.load(Ordering::Acquire) > at_spawn;
                    let _ = tx.send(Ev::Done { id, outcome: Outcome::Exhausted { attempts: counted, progressed, truncated: got > 0 } });
                    return;
                }
                let delay = Duration::from_secs_f64(plan::retry_delay_secs(attempt, rand01(id))).max(floor);
                tokio::time::sleep(delay).await;
            }
        }
    }
}

/// Everything that limits the worker count; the smallest one binds.
#[derive(Debug, Clone, Copy)]
struct Caps {
    /// The user's setting (`set_connections`), 1...16.
    user: usize,
    /// A cap the app learned for this host before (`HostCapStore`).
    host: Option<usize>,
    /// Halved after rapid failures while bytes still flowed.
    demoted: Option<usize>,
    /// What the host showed it takes when it answered 429/503.
    throttled: Option<usize>,
    /// No Range support: always one stream.
    single: bool,
}

impl Caps {
    fn effective(&self) -> usize {
        if self.single {
            return 1;
        }
        [Some(self.user), self.host, self.demoted, self.throttled].into_iter().flatten().min().unwrap_or(1).max(1)
    }

    fn limited_by(&self) -> LimitedBy {
        let e = self.effective();
        if self.single || self.user == e {
            LimitedBy::UserSetting
        } else if self.demoted == Some(e) {
            LimitedBy::Demoted
        } else if self.throttled == Some(e) {
            LimitedBy::Throttled
        } else {
            LimitedBy::LearnedHostCap
        }
    }
}

/// A link this session knows, now or earlier.
struct LinkSlot {
    /// Interface name; `default` until the caller says which one it is.
    id: String,
    state: Arc<LinkState>,
    status: LinkStatus,
    /// When connections over it failed (`LinkStrikes`).
    strikes: VecDeque<Instant>,
    /// It resolved the URL again already.
    moved: bool,
}

struct Coordinator {
    ctx: Arc<Ctx>,
    /// Only ever grows, so `Running::link` stays valid.
    links: Vec<LinkSlot>,
    /// The unpinned slot, for the default route.
    default: usize,
    /// The slots the caller offers now, preferred first.
    offered: Vec<usize>,
    /// An extra link was used.
    bonded: bool,
    pieces: Vec<Piece>,
    inflight: HashMap<u64, Running>,
    tx: mpsc::UnboundedSender<Ev>,
    caps: Caps,
    /// `caps.effective()`, cached.
    cap: usize,
    /// Slow start on concurrency: workers allowed before the host has shown
    /// it accepts more (see `grow_ramp`; 2 → 4 → 8 → 16, about one round
    /// trip per step). Counting responses as well as workers streaming *at
    /// once* matters: with small pieces workers are often between requests,
    /// and the instantaneous count alone stalled the ramp at 8 on loopback
    /// scenario c. Growth is never judged on throughput,
    /// so a saturated link doesn't stop it; only a refusal does (`cap`).
    ramp: usize,
    /// `heads_ok` when `ramp` last grew.
    ramp_mark: u64,
    next_id: u64,
    splits: u64,
    /// Workers started so far.
    spawned: usize,
    /// The host refused a request: start nothing before this.
    quiet_until: Option<Instant>,
    /// `Ctx::peak` at the last refusal.
    refused_peak: usize,
    /// Tries for more workers in a row that brought none.
    fruitless: u32,
    /// Another try is due.
    try_more: bool,
    /// Refusals in a row, with no answer in between.
    strikes: u32,
    /// The worker started last after a refusal, and `heads_ok` at the time:
    /// the next one waits for its answer.
    asking: Option<(u64, u64)>,
    /// The least time between requests while something is coming in: the
    /// host's wait after a refusal, halved with every request it accepts.
    pace: Duration,
    asked_at: Instant,
}

impl LinkSlot {
    fn new(id: &str, state: Arc<LinkState>) -> Self {
        LinkSlot { id: id.into(), state, status: LinkStatus::Active, strikes: VecDeque::new(), moved: false }
    }
}

/// Tries for one more worker before the host's limit counts as learned.
const MAX_FRUITLESS: u32 = 3;
/// The wait after a refusal that names none.
const MIN_QUIET: Duration = Duration::from_secs(1);
const MAX_PACE: Duration = Duration::from_secs(10);

const MAX_CHUNK_ATTEMPTS_FACTOR: u32 = 5; // maxChunkAttempts = maxAttemptsPerChunk × 5

impl Coordinator {
    /// Workers allowed right now.
    fn limit(&self) -> usize {
        self.cap.min(self.ramp)
    }

    /// Doubles `ramp` once the host has accepted that many: `ramp` good
    /// responses since the last step (short pieces) or `ramp` workers
    /// streaming at once (long pieces). Returns true if it grew.
    fn grow_ramp(&mut self, heads_ok: u64, streaming: u64) -> bool {
        let accepted = heads_ok.saturating_sub(self.ramp_mark).max(streaming);
        if self.ramp < self.cap && accepted >= self.ramp as u64 {
            self.ramp = (self.ramp * 2).min(self.cap);
            self.ramp_mark = heads_ok;
            debug(format_args!("ramp -> {}", self.ramp));
            return true;
        }
        false
    }

    /// Extra links have their own share of the budget, and what they can take
    /// has nothing to do with the default link's refusals.
    fn default_only(&self) -> bool {
        !self.bonded && self.offered.iter().all(|&i| !self.links[i].state.pinned)
    }

    /// The host answered a worker on the default link with 429/503. It limits
    /// either connections or how often we may ask. Streams it served at once
    /// are proof for the first, so the cap never falls below their number;
    /// for the second, nothing new is asked until the wait is over, while
    /// those running take over what they can.
    async fn refused(&mut self, id: u64, wait: Duration, events: &mpsc::UnboundedSender<Event>) {
        if let Some(r) = self.inflight.get_mut(&id) {
            r.refused = true;
        }
        let peak = self.ctx.peak.load(Ordering::Acquire) as usize;
        // With extra links only the default route's share is too big, and
        // splitting the smaller budget again shrinks it: this converges over
        // a few answers.
        let own_cap = peak.max(1);
        let new_cap = own_cap + self.pinned_inflight();
        let lowered = new_cap < self.cap;
        if lowered {
            debug(format_args!("throttled: cap {} -> {new_cap}", self.cap));
        }
        self.caps.throttled = Some(new_cap);
        self.cap = self.caps.effective();
        if !self.default_only() {
            if lowered {
                let _ = events.send(Event::CapLearned { cap: self.cap.min(own_cap), reason: CapReason::Throttled });
            }
        } else {
            let now = Instant::now();
            self.pace = wait.clamp(MIN_QUIET, MAX_PACE);
            // Several workers refused at once are one try.
            if self.quiet_until.is_none() {
                if peak > self.refused_peak {
                    self.fruitless = 0;
                } else if self.ctx.streaming.load(Ordering::Acquire) as usize >= peak {
                    self.fruitless += 1; // else it was no try for more
                }
                self.refused_peak = peak;
                self.strikes += 1;
                self.try_more = self.fruitless < MAX_FRUITLESS;
                if self.fruitless == MAX_FRUITLESS {
                    debug(format_args!("throttled: the host takes {own_cap}"));
                    let _ = events.send(Event::CapLearned { cap: self.cap.min(own_cap), reason: CapReason::Throttled });
                }
            }
            // Some hosts block a client that goes on asking.
            let until = now + wait.max(MIN_QUIET) * (1 << self.strikes.saturating_sub(1).min(3));
            self.quiet_until = Some(self.quiet_until.map_or(until, |q| q.max(until)));
            // It would only sleep, and a running one may take its piece. With
            // nothing running, one stays to ask again.
            let another = self.inflight.iter().any(|(i, r)| *i != id && r.refused);
            if another || self.ctx.streaming.load(Ordering::Acquire) > 0 {
                self.cancel(id).await;
            }
        }
        self.cancel_excess().await;
        let merged = self.coalesce_unstarted();
        if merged > 0 {
            debug(format_args!("throttled: merged {merged} unstarted pieces, {} left", self.pieces.len()));
        }
    }

    /// Once the wait after a refusal is over: tries one more worker, and twice
    /// as many as soon as the host takes them. True if there may be work to
    /// start.
    fn ask_again(&mut self) -> bool {
        if self.quiet_until.is_some_and(|t| Instant::now() < t) {
            return false;
        }
        // First of all, whatever else holds: nothing starts until this ends.
        let over = self.quiet_until.take().is_some();
        let Some(cap) = self.caps.throttled.filter(|_| self.default_only()) else { return over };
        let streaming = self.ctx.streaming.load(Ordering::Acquire) as usize;
        // Only once those it had are back.
        let more = if self.try_more && streaming >= cap {
            self.try_more = false;
            cap + 1
        } else if streaming >= cap && streaming > self.refused_peak {
            cap * 2
        } else {
            return over;
        };
        self.caps.throttled = Some(more.min(plan::MAX_THREADS));
        self.cap = self.caps.effective();
        debug(format_args!("throttled: trying {} workers", self.cap));
        true
    }

    fn spans(&self) -> Vec<Span> {
        self.pieces.iter().map(Piece::span).collect()
    }

    /// The piece table as the caller sees it, ordered by offset. Empty while
    /// the size isn't known: there is nothing to resume from.
    fn piece_states(&self) -> Vec<PieceState> {
        let mut v: Vec<PieceState> = self
            .pieces
            .iter()
            .map(Piece::span)
            .filter(|s| s.end != OPEN_END)
            .map(|s| PieceState { id: s.id, start: s.start, end: s.end, written: s.written, active: self.inflight.contains_key(&s.id) })
            .collect();
        v.sort_by_key(|p| p.start);
        v
    }

    /// A piece's worker got everything. For one without an end, that says
    /// where the file ends.
    fn close(&mut self, id: u64) {
        let Some(i) = self.pieces.iter().position(|p| p.id == id && p.slice.end() == OPEN_END) else { return };
        match self.pieces[i].written() {
            0 => drop(self.pieces.remove(i)),
            n => self.pieces[i].slice.set_end(n - 1),
        }
    }

    fn all_complete(&self) -> bool {
        self.pieces.iter().all(|p| p.span().is_complete())
    }

    /// The worker budget split over the usable links; empty = default only.
    fn quotas(&self) -> Vec<plan::LinkQuota> {
        let usable: Vec<usize> = self.offered.iter().copied().filter(|&i| self.links[i].status == LinkStatus::Active).collect();
        let mut quotas = plan::link_quotas(usable.len(), self.cap);
        quotas.iter_mut().for_each(|q| q.link = usable[q.link]);
        quotas
    }

    /// `pickRoute`: the link with the most free slots. A piece the default
    /// route `failed` to move goes to an extra link even if that is full, or a
    /// dead Wi-Fi would fail a download the phone could finish.
    fn pick_link(&self, failed: bool) -> usize {
        let (quotas, taken) = (self.quotas(), self.connections_per_link());
        if failed {
            if let Some(q) = quotas.iter().filter(|q| q.link != self.default).min_by_key(|q| taken[q.link]) {
                return q.link;
            }
        }
        plan::next_link(&quotas, &taken).unwrap_or(self.default)
    }

    fn connections_per_link(&self) -> Vec<usize> {
        let mut n = vec![0usize; self.links.len()];
        self.inflight.values().for_each(|r| n[r.link] += 1);
        n
    }

    fn pinned_inflight(&self) -> usize {
        self.inflight.values().filter(|r| self.links[r.link].state.pinned).count()
    }

    /// Bytes the default route carried. Alone it judges the host: total speed
    /// would hide a dead default link behind a healthy phone.
    fn default_bytes(&self) -> u64 {
        self.links.iter().filter(|l| !l.state.pinned).map(|l| l.state.bytes.load(Ordering::Relaxed)).sum()
    }

    /// Every link's share, one entry per interface.
    fn link_progress(&self) -> Vec<LinkProgress> {
        let connections = self.connections_per_link();
        let mut out: Vec<LinkProgress> = Vec::new();
        for (i, l) in self.links.iter().enumerate() {
            let bytes = l.state.bytes.load(Ordering::Relaxed);
            // An interface has two slots when it became, or was, the default
            // route: the one in use says how it is.
            let current = i == self.default || self.offered.contains(&i);
            match out.iter_mut().find(|o| o.id == l.id) {
                Some(o) => {
                    o.bytes += bytes;
                    o.connections += connections[i];
                    if current {
                        o.status = l.status;
                    }
                }
                None => out.push(LinkProgress { id: l.id.clone(), bytes, connections: connections[i], status: l.status }),
            }
        }
        out
    }

    /// `link_progress` while there is a split to show.
    fn shown_links(&self) -> Vec<LinkProgress> {
        let involved = !self.quotas().is_empty() || self.pinned_inflight() > 0 || self.links.iter().any(|l| l.status != LinkStatus::Active);
        if involved { self.link_progress() } else { Vec::new() }
    }

    async fn cancel_link(&mut self, link: usize) -> bool {
        let ids: Vec<u64> = self.inflight.iter().filter(|(_, r)| r.link == link).map(|(id, _)| *id).collect();
        for id in &ids {
            self.cancel(*id).await;
        }
        !ids.is_empty()
    }

    /// `excludeLink`: its other workers would only fail too.
    async fn exclude(&mut self, link: usize, status: LinkStatus) {
        debug(format_args!("link {}: {status:?}", self.links[link].id));
        self.links[link].status = status;
        self.cancel_link(link).await;
    }

    async fn link_failed(&mut self, link: usize, trouble: LinkTrouble) {
        if self.links[link].status != LinkStatus::Active {
            return;
        }
        match trouble {
            LinkTrouble::Rejected => self.exclude(link, LinkStatus::Rejected).await,
            LinkTrouble::Unusable => self.exclude(link, LinkStatus::Down).await,
            LinkTrouble::LostToo => {}
            LinkTrouble::Lost => {
                let now = Instant::now();
                let strikes = &mut self.links[link].strikes;
                strikes.retain(|t| now.duration_since(*t) <= plan::STRIKE_WINDOW);
                strikes.push_back(now);
                if strikes.len() >= plan::MAX_STRIKES {
                    self.exclude(link, LinkStatus::Down).await;
                }
            }
            LinkTrouble::Moved if self.links[link].moved => self.exclude(link, LinkStatus::Rejected).await,
            LinkTrouble::Moved => {
                // Start over from the original URL, over this link. Its other
                // workers hold connections to the old address.
                self.cancel_link(link).await;
                let slot = &mut self.links[link];
                slot.moved = true;
                slot.state = slot.state.fresh(slot.state.link.clone(), true);
            }
        }
    }

    /// `refreshLinks` / `updateBonding`: the links that can be used now.
    async fn set_links(&mut self, refs: &[LinkRef]) {
        // A proxy must not be bypassed, and one stream can't be shared out.
        if self.caps.single || self.ctx.routes.any_proxy() {
            return;
        }
        if let Some(d) = refs.iter().find(|r| r.default) {
            if self.links[self.default].id == Link::default_route().name {
                self.links[self.default].id = d.id.clone();
            } else if self.links[self.default].id != d.id {
                // The default route moved to another interface. New
                // connections must not reuse the old one's.
                let state = self.links[self.default].state.clone();
                let state = LinkState { bytes: Arc::default(), ..Arc::into_inner(state.fresh(Link::default_route(), false)).unwrap() };
                self.default = self.links.len();
                self.links.push(LinkSlot::new(&d.id, Arc::new(state)));
            }
        }
        let resolve = self.ctx.redirected.load(Ordering::Acquire);
        let mut offered = Vec::new();
        for r in refs {
            if r.default {
                offered.push(self.default);
                continue;
            }
            let known = self.links.iter().position(|l| l.state.pinned && l.id == r.id);
            if let Some(i) = known.filter(|i| self.offered.contains(i)) {
                offered.push(i);
                continue;
            }
            // New, or back: a replugged phone can have another index.
            let link = match Link::named(&r.id) {
                Ok(l) => l,
                Err(e) => {
                    debug(format_args!("link {}: {e:#}", r.id));
                    continue;
                }
            };
            match known {
                Some(i) => {
                    self.cancel_link(i).await;
                    let slot = &mut self.links[i];
                    slot.state = slot.state.fresh(link, slot.state.resolve || resolve);
                    // A refusal is about the link's address, so that one stays.
                    if slot.status == LinkStatus::Down {
                        slot.status = LinkStatus::Active;
                        slot.strikes.clear();
                    }
                    offered.push(i);
                }
                None => {
                    let base = &self.links[self.default].state;
                    let state = LinkState {
                        link,
                        pinned: true,
                        pool: base.pool.empty(),
                        policy: Arc::new(base.policy.fork()),
                        bytes: Arc::default(),
                        resolve,
                        own: Default::default(),
                    };
                    offered.push(self.links.len());
                    self.links.push(LinkSlot::new(&r.id, Arc::new(state)));
                }
            }
        }
        self.offered = offered;
        // Workers on a link that is gone would only notice at a timeout.
        for i in 0..self.links.len() {
            let gone = !refs.iter().any(|r| r.id == self.links[i].id);
            let pinned = self.links[i].state.pinned;
            // The default route's own are left alone unless it moved away.
            if gone && (pinned || i != self.default) && self.cancel_link(i).await && pinned && self.links[i].status == LinkStatus::Active {
                self.links[i].status = LinkStatus::Down;
            }
        }
        debug(format_args!("links: {:?}", self.offered.iter().map(|&i| &self.links[i].id).collect::<Vec<_>>()));
    }

    /// Forgets every connection. No worker may be running.
    fn reset_links(&self) {
        self.links.iter().for_each(|l| l.state.pool.reset());
    }

    /// Not started and nobody's.
    fn is_fresh(&self, p: &Piece) -> bool {
        !self.inflight.contains_key(&p.id) && p.written() == 0
    }

    /// The untouched pieces right after `id`, up to the next one that isn't.
    fn fresh_after(&self, id: u64) -> Vec<Span> {
        let Some(p) = self.pieces.iter().find(|p| p.id == id) else { return Vec::new() };
        let mut fresh: Vec<Span> = self.pieces.iter().filter(|q| q.id != id && self.is_fresh(q)).map(Piece::span).collect();
        fresh.sort_by_key(|s| s.start);
        let mut next = p.slice.end() + 1;
        fresh.retain(|s| {
            let follows = s.start == next;
            if follows {
                next = s.end + 1;
            }
            follows
        });
        fresh
    }

    /// Adds the untouched pieces after `id` to it, also while its worker
    /// runs. If that one is just finishing, the rest is picked up as an
    /// unfinished piece.
    fn absorb(&mut self, id: u64) -> usize {
        let run = self.fresh_after(id);
        let Some(last) = run.last() else { return 0 };
        let Some(p) = self.pieces.iter().find(|p| p.id == id) else { return 0 };
        p.slice.set_end(last.end);
        self.pieces.retain(|p| !run.iter().any(|s| s.id == p.id));
        run.len()
    }

    /// How far a new worker's request goes. The first ones, one per allowed
    /// worker, ask for all that follows: if the host then refuses more, the
    /// last one it took carries on instead of asking again.
    fn reach(&self, id: u64) -> u64 {
        if self.caps.single || self.spawned >= self.caps.user || self.ctx.total < MIN_REACH_TOTAL {
            return 0;
        }
        self.fresh_after(id).last().map_or(0, |s| s.end)
    }

    fn spawn(&mut self, id: u64) {
        // Alone, a worker needs no pieces: one request for all of it.
        if self.cap == 1 && !self.caps.single {
            self.absorb(id);
        }
        let reach = self.reach(id);
        self.spawned += 1;
        let Some(p) = self.pieces.iter().find(|p| p.id == id) else { return };
        let link = self.pick_link(p.attempts > 0);
        let state = self.links[link].state.clone();
        self.bonded |= state.pinned;
        let handle = tokio::spawn(worker(self.ctx.clone(), p.id, p.slice.clone(), reach, state, self.tx.clone()));
        // Also what the request covers if a split takes some of it away.
        let reach = reach.max(p.slice.end());
        self.inflight.insert(id, Running { handle, link, reach, refused: false });
    }

    async fn cancel(&mut self, id: u64) {
        if let Some(r) = self.inflight.remove(&id) {
            r.handle.abort();
            let _ = r.handle.await;
            // It may have been stopped in the middle of a write.
            if let Some(p) = self.pieces.iter().find(|p| p.id == id) {
                p.slice.unclaim();
            }
        }
    }

    /// Fills free slots: steal the next outstanding piece, else split the
    /// largest in-flight one, until the cap is reached or nothing is left.
    async fn fill_idle_slots(&mut self) {
        if self.quiet_until.is_some() {
            return; // `ask_again` ends it
        }
        loop {
            if self.caps.throttled.is_some() && self.default_only() {
                let ok = self.ctx.heads_ok.load(Ordering::Acquire);
                match self.asking {
                    Some((id, before)) if ok == before && self.inflight.contains_key(&id) => return,
                    Some((_, before)) if ok > before => {
                        self.strikes = 0;
                        self.pace /= 2;
                    }
                    _ => {}
                }
                self.asking = None;
                if self.ctx.streaming.load(Ordering::Acquire) > 0 && self.asked_at.elapsed() < self.pace {
                    return; // the next tick looks again
                }
            }
            let spans = self.spans();
            let inflight = &self.inflight;
            let action = plan::next_action(
                &spans,
                &|id| inflight.contains_key(&id),
                inflight.len(),
                self.limit(),
                plan::MIN_SPLIT_BYTES,
                plan::MAX_PIECES_AFTER_SPLIT,
            );
            match action {
                plan::SlotAction::None => return,
                plan::SlotAction::Spawn(id) => {
                    self.asking = Some((id, self.ctx.heads_ok.load(Ordering::Acquire)));
                    self.asked_at = Instant::now();
                    self.spawn(id)
                }
                plan::SlotAction::Split(id) => {
                    // `applySplit`. The worker keeps its request and stops at
                    // the new end, unless a new connection may do better:
                    // HTTP/2 streams share one anyway, and a host that
                    // refused us shouldn't be asked twice.
                    let keep = self.ctx.h2 || self.caps.throttled.is_some();
                    if !keep {
                        self.cancel(id).await;
                    }
                    let Some(idx) = self.pieces.iter().position(|p| p.id == id) else { continue };
                    let mut nid = self.next_id;
                    let new = self.pieces[idx].slice.split_off(id, &mut || {
                        nid += 1;
                        nid
                    });
                    self.next_id = nid;
                    let Some(new) = new else {
                        if keep {
                            return; // it got too far meanwhile
                        }
                        continue; // now unassigned; next round re-spawns it
                    };
                    let new_id = new.id;
                    self.pieces.push(Piece::new(new));
                    self.splits += 1;
                    if !keep {
                        self.pieces[idx].attempts = 0;
                        self.spawn(id);
                    }
                    self.asking = Some((new_id, self.ctx.heads_ok.load(Ordering::Acquire)));
                    self.asked_at = Instant::now();
                    self.spawn(new_id);
                }
            }
        }
    }

    /// Merges runs of adjacent pieces that are neither in flight nor started
    /// into one piece each. Used once a host throttles: it then sees one long
    /// request per worker instead of one per 8 MiB, the way curl downloads.
    /// (proof.ovh.net answers 429 + `Retry-After: 10` to request *rate*, not
    /// just concurrency, so per-piece requests cost ~10 s each.)
    fn coalesce_unstarted(&mut self) -> usize {
        let before = self.pieces.len();
        // A worker that has to ask again, or whose answer covers more than
        // its piece, takes what follows without another request.
        let growable: Vec<u64> = self
            .pieces
            .iter()
            .filter(|p| self.inflight.get(&p.id).is_some_and(|r| r.refused || r.reach > p.slice.end()))
            .map(|p| p.id)
            .collect();
        for id in growable {
            self.absorb(id);
        }
        let mut fresh: Vec<Span> = self.pieces.iter().filter(|p| self.is_fresh(p)).map(Piece::span).collect();
        fresh.sort_by_key(|s| s.start);
        for s in fresh {
            // Gone already if the one before it took it.
            self.absorb(s.id);
        }
        before - self.pieces.len()
    }

    /// `cancelExcessWorkers`: drop the in-flight workers with the least progress,
    /// those the host refused first. Early on nobody has progress to compare,
    /// and a stream that got through is worth keeping.
    async fn cancel_excess(&mut self) {
        if self.inflight.len() <= self.limit() {
            return;
        }
        let mut by_progress: Vec<(bool, u64, u64)> = self
            .inflight
            .iter()
            .filter_map(|(id, r)| self.pieces.iter().find(|p| p.id == *id).map(|p| (!r.refused, p.written(), *id)))
            .collect();
        by_progress.sort();
        let excess = self.inflight.len() - self.limit();
        for (_, _, id) in by_progress.into_iter().take(excess) {
            self.cancel(id).await;
        }
    }

    async fn abort_all(&mut self) {
        let ids: Vec<u64> = self.inflight.keys().copied().collect();
        for id in ids {
            self.cancel(id).await;
        }
    }
}

pub(crate) fn partial_path(output: &Path) -> PathBuf {
    let name = output.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_else(|| "download".into());
    output.with_file_name(format!(".{name}.macget-partial"))
}

/// Downloads `opts.url` to `opts.output`: one [`Session`], then the rename
/// the session leaves to its caller. A stall ends the download with an error
/// (the app decides when to retry; this wrapper doesn't).
pub async fn download(opts: Options) -> anyhow::Result<Report> {
    if let Some(dir) = opts.output.parent() {
        if !dir.as_os_str().is_empty() {
            std::fs::create_dir_all(dir)?;
        }
    }
    let partial = partial_path(&opts.output);
    let mut session = Session::start(opts.spec());
    let mut stalled = false;
    while let Some(ev) = session.next_event().await {
        match ev {
            Event::Probed(_) => session.begin(&partial, None, None),
            Event::Stalled => stalled = true,
            Event::Done { bytes, stats } => {
                std::fs::rename(&partial, &opts.output)?;
                return Ok(Report {
                    bytes,
                    supports_range: stats.supports_range,
                    pieces_planned: stats.pieces_planned,
                    pieces_final: stats.pieces_final,
                    splits: stats.splits,
                    retries: stats.retries,
                    final_workers: stats.final_workers,
                    link_bytes: stats.link_bytes,
                    bonded: stats.bonded,
                    protocol: stats.protocol,
                    throttled: stats.throttled,
                });
            }
            Event::Stopped { .. } if stalled => bail!("stalled: no data received"),
            Event::Stopped { .. } => bail!("stopped"),
            Event::Failed { kind, message, .. } => bail!("{message} ({kind:?})"),
            Event::Progress(_) | Event::CapLearned { .. } | Event::RouteNeeded { .. } => {}
        }
    }
    bail!("session ended without a result")
}

/// A resume may only continue the same file, from a table that fits it.
fn check_resume(r: &Resume, pr: &ProbeResult, total: u64) -> Result<(), Fail> {
    let changed = |what: &str| Fail::new(FailureKind::ValidatorChanged, format!("the file changed on the server ({what})"), None);
    if r.etag.is_some() && r.etag != pr.etag {
        return Err(changed("ETag"));
    }
    if r.etag.is_none() && r.last_modified.is_some() && r.last_modified != pr.last_modified {
        return Err(changed("Last-Modified"));
    }
    let mismatch = |m: String| Fail::new(FailureKind::PartialMismatch, m, None);
    let Some(last) = r.pieces.last() else { return Err(mismatch("empty piece table".into())) };
    if last.end + 1 != total {
        return Err(changed(&format!("size {total}, resumed pieces cover {}", last.end + 1)));
    }
    let mut next = 0;
    for p in &r.pieces {
        if p.start != next || p.end < p.start || p.written > p.end - p.start + 1 {
            return Err(mismatch(format!("piece {} ({}-{}, {} written) doesn't fit at offset {next}", p.id, p.start, p.end, p.written)));
        }
        next = p.end + 1;
    }
    Ok(())
}

/// How the transfer loop ended.
enum End {
    Complete,
    Fail(Fail),
    Cancelled,
    Stalled,
}

fn failed(f: Fail, pieces: Vec<PieceState>) -> Event {
    Event::Failed { kind: f.kind, message: f.message, http_status: f.http_status, proxy: f.proxy, pieces }
}

/// Runs one session to its terminal event (returned, not sent; the caller
/// sends it). Non-terminal events go to `events`. A closed command channel
/// counts as `Cancel`.
pub(crate) async fn run(spec: Spec, answers: Arc<Answers>, cmds: &mut mpsc::UnboundedReceiver<Command>, events: &mpsc::UnboundedSender<Event>) -> Event {
    if spec.url == TEST_PANIC_URL {
        panic!("test panic requested");
    }
    let target = match Target::parse(&spec.url) {
        Ok(t) => t,
        Err(e) => return failed(Fail::new(FailureKind::BadUrl, format!("{e:#}"), None), Vec::new()),
    };
    let policy = Policy::new(&target, &spec.user_agent, &spec.headers, spec.credential.clone());
    let threads = spec.connections.clamp(1, plan::MAX_THREADS);

    // HTTP/2: spread a link's workers over up to `h2_conns` connections.
    let h2_conns = spec.h2_conns.clamp(1, plan::MAX_THREADS);
    let base = LinkState {
        link: Link::default_route(),
        pinned: false,
        pool: Pool::new(h2_conns, threads.div_ceil(h2_conns)),
        policy: Arc::new(policy),
        bytes: Arc::default(),
        resolve: false,
        own: Default::default(),
    };
    let mut links = spec.links.clone();

    // Probe, cancellable. Connect (10 s) plus two request heads bounds one try.
    // Each further way there costs another connect, and asking takes a moment.
    let mut probe_deadline = net::CONNECT_TIMEOUT * spec.route.proxies.len().max(1) as u32 + spec.header_timeout * 2;
    if spec.route.per_origin {
        probe_deadline += routes::ANSWER_TIMEOUT;
    }
    let routes = Routes::new(&target, spec.route.clone(), answers, events.clone());
    let mut pending_connections = None;
    let probed = {
        let probing = patient_probe(&target, &routes, &base.link, &base.pool, &base.policy, &spec, probe_deadline);
        tokio::pin!(probing);
        loop {
            tokio::select! {
                r = &mut probing => break r,
                cmd = cmds.recv() => match cmd {
                    Some(Command::Cancel) | None => return Event::Stopped { pieces: Vec::new() },
                    Some(Command::Begin { .. }) => debug(format_args!("Begin before Probed: ignored")),
                    Some(Command::SetConnections(n)) => pending_connections = Some(n),
                    Some(Command::SetLinks(l)) => links = l,
                },
            }
        }
    };
    let (pr, dest, redirected) = match probed {
        Ok(p) => p,
        Err(f) => return failed(f, Vec::new()),
    };
    let protocol = if base.pool.is_h2() { "h2" } else { "http/1.1" };
    let _ = events.send(Event::Probed(Probed {
        total: pr.total,
        ranges: pr.ranges,
        etag: pr.etag.clone(),
        last_modified: pr.last_modified.clone(),
        content_disposition: pr.content_disposition.clone(),
        content_type: pr.content_type.clone(),
        protocol,
    }));

    let mut threads = pending_connections.map_or(threads, |n: usize| n.clamp(1, plan::MAX_THREADS));
    let (partial, initial_cap, resume) = loop {
        match cmds.recv().await {
            Some(Command::Begin { partial_path, initial_cap, resume }) => break (partial_path, initial_cap, resume),
            Some(Command::SetConnections(n)) => threads = n.clamp(1, plan::MAX_THREADS),
            Some(Command::SetLinks(l)) => links = l,
            Some(Command::Cancel) | None => return Event::Stopped { pieces: Vec::new() },
        }
    };
    // A No-Range server can't continue from an offset: start over.
    let resume = match resume {
        Some(_) if !pr.ranges => {
            debug(format_args!("resume ignored: the server doesn't support Range"));
            None
        }
        r => r,
    };
    // A server that didn't give the size this time can still continue a file
    // whose size an earlier run learned. Without any, it is one stream that
    // ends where the server ends it.
    let known = pr.total.or_else(|| resume.as_ref()?.pieces.last().map(|p| p.end + 1));
    let total = known.unwrap_or(OPEN_END + 1);
    let ranged = pr.ranges && known.is_some();
    if let Some(r) = &resume {
        if let Err(f) = check_resume(r, &pr, total) {
            return failed(f, Vec::new());
        }
    }

    // Pieces: the resumed table, or a new plan with the 8 MiB target.
    let mut next_id = 0u64;
    let spans: Vec<Span> = match &resume {
        Some(r) => {
            next_id = r.pieces.iter().map(|p| p.id).max().unwrap_or(0);
            r.pieces.iter().map(|p| Span { id: p.id, start: p.start, end: p.end, written: p.written }).collect()
        }
        None => {
            let mut ids = || {
                next_id += 1;
                next_id
            };
            if known.is_none() {
                vec![Span { id: ids(), start: 0, end: OPEN_END, written: 0 }]
            } else if ranged {
                plan::plan(total, threads, Some(plan::TARGET_PIECE_BYTES), &mut ids)
            } else {
                plan::plan(total, 1, None, &mut ids)
            }
        }
    };

    // FileWriter: create the partial and size it (sparse on APFS), or open
    // the resumed one as it is.
    let disk = |what: &str, e: std::io::Error| failed(Fail::new(FailureKind::Disk, format!("{what} {}: {e}", partial.display()), None), Vec::new());
    let file = if resume.is_some() {
        let file = match std::fs::OpenOptions::new().read(true).write(true).open(&partial) {
            Ok(f) => f,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                return failed(Fail::new(FailureKind::PartialMismatch, format!("no partial at {}", partial.display()), None), Vec::new());
            }
            Err(e) => return disk("open", e),
        };
        match file.metadata() {
            Ok(m) if m.len() == total => file,
            Ok(m) => {
                let msg = format!("partial is {} bytes, expected {total}", m.len());
                return failed(Fail::new(FailureKind::PartialMismatch, msg, None), Vec::new());
            }
            Err(e) => return disk("stat", e),
        }
    } else {
        let file = match std::fs::OpenOptions::new().create(true).truncate(true).read(true).write(true).open(&partial) {
            Ok(f) => f,
            Err(e) => return disk("open", e),
        };
        if let Err(e) = file.set_len(known.unwrap_or(0)) {
            return disk("size", e);
        }
        file
    };
    let validator = match &resume {
        Some(r) => if_range_validator(r.etag.as_deref(), r.last_modified.as_deref()),
        None => if_range_validator(pr.etag.as_deref(), pr.last_modified.as_deref()),
    };
    let already: u64 = spans.iter().map(|s| s.written).sum();

    let ctx = Arc::new(Ctx {
        dest: std::sync::RwLock::new(Arc::new(dest)),
        redirected: AtomicBool::new(redirected),
        start: target.clone(),
        routes,
        total,
        etag: pr.etag.clone(),
        probe_deadline,
        file: Arc::new(file),
        slow_disk: AtomicBool::new(false),
        validator,
        ranged,
        h2: protocol == "h2",
        write_buf: spec.write_buf.max(16 * 1024),
        max_attempts: spec.max_attempts.max(1),
        http: spec.http,
        header_timeout: spec.header_timeout,
        idle_timeout: spec.idle_timeout,
        total_written: AtomicU64::new(already),
        retries: AtomicU64::new(0),
        throttled: AtomicU64::new(0),
        streaming: AtomicU64::new(0),
        peak: AtomicU64::new(0),
        receiving: AtomicU64::new(0),
        heads_ok: AtomicU64::new(0),
    });

    let (tx, mut rx) = mpsc::unbounded_channel();
    let pieces_planned = spans.len();
    let caps = Caps { user: threads, host: initial_cap.map(|c| c.clamp(1, plan::MAX_THREADS)), demoted: None, throttled: None, single: !ranged };
    let cap = caps.effective();
    let mut co = Coordinator {
        ctx: ctx.clone(),
        links: vec![LinkSlot::new(&Link::default_route().name, Arc::new(base))],
        default: 0,
        offered: Vec::new(),
        bonded: false,
        pieces: spans
            .into_iter()
            .map(Piece::new)
            .collect(),
        inflight: HashMap::new(),
        tx,
        caps,
        cap,
        ramp: if spec.ramp { 2 } else { plan::MAX_THREADS },
        ramp_mark: 0,
        quiet_until: None,
        refused_peak: 0,
        fruitless: 0,
        try_more: false,
        strikes: 0,
        asking: None,
        pace: Duration::ZERO,
        asked_at: Instant::now(),
        next_id,
        splits: 0,
        spawned: 0,
    };
    co.set_links(&links).await;

    let total_attempt_cap = spec.max_attempts.max(1) * MAX_CHUNK_ATTEMPTS_FACTOR;
    let mut staggering = true;
    let mut stagger = tokio::time::interval(spec.stagger.max(Duration::from_millis(1)));
    stagger.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut tick = tokio::time::interval(Duration::from_millis(250));
    let mut samples: VecDeque<(Instant, u64)> = VecDeque::new();
    let mut rapid_failures: VecDeque<Instant> = VecDeque::new();
    let mut last_progress = (Instant::now(), already);
    let mut stall_restarts = 0u32;
    let mut ticks = 0u64;
    // A 3xx on a worker, or 401/403/404 after a redirect (an expired signed
    // URL), re-runs the probe from the original URL. Once per session, as in
    // the plan.
    let mut re_resolves = 1u32;

    let end: End = loop {
        if total == 0 || co.all_complete() {
            break End::Complete;
        }
        tokio::select! {
            cmd = cmds.recv() => match cmd {
                Some(Command::Cancel) | None => break End::Cancelled,
                Some(Command::Begin { .. }) => debug(format_args!("second Begin: ignored")),
                Some(Command::SetConnections(n)) => {
                    // `adjustThreadCount`: learned and demoted caps still apply.
                    co.caps.user = n.clamp(1, plan::MAX_THREADS);
                    let before = co.cap;
                    co.cap = co.caps.effective();
                    debug(format_args!("connections set to {n}: cap {before} -> {}", co.cap));
                    if co.cap < before {
                        co.cancel_excess().await;
                    } else if co.cap > before {
                        staggering = false;
                        co.fill_idle_slots().await;
                    }
                }
                Some(Command::SetLinks(l)) => {
                    co.set_links(&l).await;
                    co.fill_idle_slots().await;
                }
            },
            // `fillWorkersUpToTarget`: one spawn per stagger tick.
            _ = stagger.tick(), if staggering => {
                co.grow_ramp(ctx.heads_ok.load(Ordering::Acquire), ctx.receiving.load(Ordering::Acquire));
                let spans = co.spans();
                let next = spans.iter().find(|s| !s.is_complete() && !co.inflight.contains_key(&s.id)).map(|s| s.id);
                match next {
                    Some(id) if co.inflight.len() < co.limit() && co.quiet_until.is_none() => co.spawn(id),
                    // Held back by the ramp: keep ticking until it opens up.
                    Some(_) if co.inflight.len() < co.cap => {}
                    _ => staggering = false,
                }
            }
            ev = rx.recv() => {
                let Some(ev) = ev else { break End::Fail(Fail::new(FailureKind::Internal, "worker channel closed", None)) };
                match ev {
                    Ev::Done { id, outcome } => {
                        let Some(Running { link, .. }) = co.inflight.remove(&id) else {
                            continue; // a worker we already cancelled (split/demotion)
                        };
                        match outcome {
                            Outcome::Ok => co.close(id),
                            Outcome::Link(trouble) => co.link_failed(link, trouble).await,
                            Outcome::Fatal(f) => break End::Fail(f),
                            Outcome::Moved(f) => {
                                if re_resolves == 0 {
                                    break End::Fail(f);
                                }
                                re_resolves -= 1;
                                debug(format_args!("{}: re-resolving from the original URL", f.message));
                                // The pools hold connections to the old final
                                // origin; the probe must not reuse them for
                                // the original one.
                                co.abort_all().await;
                                co.reset_links();
                                let main = co.links[co.default].state.clone();
                                let again = tokio::time::timeout(probe_deadline, probe(&target, &ctx.routes, &main.link, &main.pool, &main.policy, spec.http)).await;
                                match again {
                                    Ok(Ok((p2, d2, r2))) => {
                                        if p2.total != pr.total || (pr.etag.is_some() && p2.etag != pr.etag) {
                                            break End::Fail(Fail::new(FailureKind::ValidatorChanged, "the file changed on the server (re-resolve)", None));
                                        }
                                        for l in co.links.iter_mut().filter(|l| l.state.pinned) {
                                            l.state = l.state.fresh(l.state.link.clone(), r2);
                                        }
                                        *ctx.dest.write().unwrap() = Arc::new(d2);
                                        ctx.redirected.store(r2, Ordering::Release);
                                    }
                                    Ok(Err(f2)) => break End::Fail(f2),
                                    Err(_) => break End::Fail(f),
                                }
                            }
                            Outcome::Exhausted { truncated, .. } if !ctx.ranged => {
                                // A single stream gets `max_attempts` from byte 0
                                // (`runSingleStream`), not a fresh spawn.
                                break End::Fail(if truncated {
                                    Fail::new(FailureKind::Truncated, "the server kept ending the file early", None)
                                } else {
                                    Fail::new(FailureKind::AttemptsExhausted, format!("failed {} times", spec.max_attempts.max(1)), None)
                                });
                            }
                            Outcome::Exhausted { attempts, progressed, .. } => {
                                if let Some(p) = co.pieces.iter_mut().find(|p| p.id == id) {
                                    p.attempts = if progressed { attempts } else { p.attempts + attempts };
                                    if p.attempts >= total_attempt_cap {
                                        break End::Fail(Fail::new(
                                            FailureKind::AttemptsExhausted,
                                            format!("piece {}-{} failed {} times", p.slice.start, p.slice.end(), p.attempts),
                                            None,
                                        ));
                                    }
                                }
                            }
                        }
                        // Fills up to the cap, even mid-stagger.
                        co.fill_idle_slots().await;
                    }
                    Ev::NoProgress => {
                        let now = Instant::now();
                        while rapid_failures.front().is_some_and(|t| now.duration_since(*t).as_secs_f64() > plan::DEMOTE_WINDOW_SECS) {
                            rapid_failures.pop_front();
                        }
                        rapid_failures.push_back(now);
                        let speed = speed_of(&samples);
                        if plan::should_demote(rapid_failures.len(), speed) && co.cap > 1 {
                            co.caps.demoted = Some((co.cap / 2).max(1));
                            co.cap = co.caps.effective();
                            debug(format_args!("demoted to {} workers", co.cap));
                            let _ = events.send(Event::CapLearned { cap: co.cap, reason: CapReason::Demoted });
                            rapid_failures.clear();
                            co.cancel_excess().await;
                        }
                    }
                    Ev::Throttled { id, wait } => {
                        staggering = false;
                        co.refused(id, wait, &events).await;
                    }
                }
            }
            _ = tick.tick() => {
                let now = Instant::now();
                let bytes = ctx.total_written.load(Ordering::Relaxed);
                samples.push_back((now, co.default_bytes()));
                ticks += 1;
                if !staggering && co.grow_ramp(ctx.heads_ok.load(Ordering::Acquire), ctx.receiving.load(Ordering::Acquire)) {
                    co.fill_idle_slots().await;
                }
                // One worker at a time from here on, so every tick may start one.
                if co.ask_again() || co.caps.throttled.is_some() {
                    co.fill_idle_slots().await;
                }
                if ticks % 20 == 0 {
                    debug(format_args!("{:.0}s: {bytes} bytes, {} workers, cap {}", ticks as f64 / 4.0, co.inflight.len(), co.limit()));
                }
                let _ = events.send(Event::Progress(Progress {
                    bytes,
                    total: known,
                    pieces: co.piece_states(),
                    workers: co.inflight.len(),
                    cap: co.limit(),
                    limited_by: co.caps.limited_by(),
                    protocol,
                    links: co.shown_links(),
                }));
                while samples.front().is_some_and(|(t, _)| now.duration_since(*t) > Duration::from_secs(3)) {
                    samples.pop_front();
                }
                // Stall watchdog.
                if bytes > last_progress.1 {
                    last_progress = (now, bytes);
                    stall_restarts = 0;
                } else if bytes < last_progress.1 {
                    // A single stream started over: measure from there.
                    last_progress = (now, bytes);
                } else if now.duration_since(last_progress.0) >= spec.stall_timeout && !co.inflight.is_empty() {
                    if stall_restarts >= 3 {
                        // The app parks the download ("Waiting to retry — no data
                        // received") and DownloadEngine retries it on a backoff.
                        // That policy belongs to the caller: report and stop.
                        let _ = events.send(Event::Stalled);
                        break End::Stalled;
                    }
                    stall_restarts += 1;
                    debug(format_args!("stall restart {stall_restarts}: {} workers in flight", co.inflight.len()));
                    // The addresses may have gone stale (DNS failover, a
                    // network change): look them up again before reconnecting.
                    let cur = ctx.dest.read().unwrap().clone();
                    if let Ok(Ok(addrs)) = tokio::time::timeout(Duration::from_secs(5), net::resolve(&cur.target)).await {
                        if addrs != cur.addrs {
                            debug(format_args!("stall restart: addresses changed"));
                            *ctx.dest.write().unwrap() = Arc::new(Dest { target: cur.target.clone(), addrs });
                        }
                    }
                    last_progress.0 = now;
                    co.abort_all().await;
                    co.reset_links();
                    co.fill_idle_slots().await;
                }
            }
        }
    };

    let final_workers = co.limit();
    co.abort_all().await;
    let pieces = co.piece_states();
    match end {
        End::Complete => {
            // An earlier, longer try may have left bytes past the end.
            if known.is_none() {
                if let Err(e) = ctx.file.set_len(ctx.total_written.load(Ordering::Relaxed)) {
                    return failed(Fail::new(FailureKind::Disk, format!("size: {e}"), None), pieces);
                }
            }
            // FileWriter.close(): synchronize() is fsync(2) (not F_FULLFSYNC).
            if unsafe { libc::fsync(ctx.file.as_raw_fd()) } != 0 {
                let e = std::io::Error::last_os_error();
                return failed(Fail::new(FailureKind::Disk, format!("fsync: {e}"), None), pieces);
            }
            Event::Done {
                bytes: ctx.total_written.load(Ordering::Relaxed),
                stats: Stats {
                    supports_range: ranged,
                    pieces_planned,
                    pieces_final: co.pieces.len(),
                    splits: co.splits,
                    retries: ctx.retries.load(Ordering::Relaxed),
                    final_workers,
                    link_bytes: co.link_progress().into_iter().map(|l| (l.id, l.bytes)).collect(),
                    bonded: co.bonded,
                    protocol: if co.links[co.default].state.pool.is_h2() { "h2" } else { "http/1.1" },
                    throttled: ctx.throttled.load(Ordering::Relaxed),
                },
            }
        }
        End::Fail(f) => failed(f, pieces),
        End::Cancelled | End::Stalled => Event::Stopped { pieces },
    }
}

fn speed_of(samples: &VecDeque<(Instant, u64)>) -> f64 {
    match (samples.front(), samples.back()) {
        (Some((t0, b0)), Some((t1, b1))) if t1 > t0 => (b1 - b0) as f64 / t1.duration_since(*t0).as_secs_f64(),
        _ => 0.0,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn loc(v: &str) -> hyper::HeaderMap {
        let mut h = hyper::HeaderMap::new();
        h.insert(header::LOCATION, v.parse().unwrap());
        h
    }

    #[test]
    fn a_split_only_takes_what_the_worker_has_not_claimed() {
        const MIB: u64 = 1 << 20;
        let slice = Slice::new(0, 10 * MIB - 1, 0);
        assert_eq!(slice.claim(0, 4 * MIB), 4 * MIB);
        // Claimed but not written yet: still the worker's.
        let new = slice.split_off(1, &mut || 2).unwrap();
        assert_eq!((slice.end(), new.start, new.end), (7 * MIB - 1, 7 * MIB, 10 * MIB - 1));
        // Bytes past the new end are the other worker's.
        assert_eq!(slice.claim(6 * MIB, 4 * MIB), MIB);
        assert_eq!(slice.claim(7 * MIB, MIB), 0);
        assert!(slice.split_off(1, &mut || 3).is_none());
        // Its worker was stopped before anything was written.
        slice.unclaim();
        assert!(slice.split_off(1, &mut || 3).is_some());
    }

    #[test]
    fn retry_after_reads_seconds_and_http_dates() {
        assert_eq!(http_date("Sun, 06 Nov 1994 08:49:37 GMT"), Some(784111777));
        assert_eq!(http_date("Thu, 01 Jan 1970 00:00:00 GMT"), Some(0));
        assert_eq!(http_date("Sunday, 06-Nov-94 08:49:37 GMT"), None);
        let mut h = hyper::HeaderMap::new();
        h.insert(header::RETRY_AFTER, "7".parse().unwrap());
        assert_eq!(retry_after(&h), Some(Duration::from_secs(7)));
        h.insert(header::RETRY_AFTER, "86400".parse().unwrap());
        assert_eq!(retry_after(&h), Some(RETRY_AFTER_CAP));
        h.insert(header::RETRY_AFTER, "Sun, 06 Nov 1994 08:49:37 GMT".parse().unwrap());
        assert_eq!(retry_after(&h), Some(Duration::ZERO), "a date in the past means now");
        h.insert(header::RETRY_AFTER, "Fri, 01 Jan 2100 00:00:00 GMT".parse().unwrap());
        assert_eq!(retry_after(&h), Some(RETRY_AFTER_CAP));
    }

    #[test]
    fn only_the_default_link_follows_https_to_http() {
        let from = Target::parse("https://a.example/f").unwrap();
        let err = follow(&from, &loc("http://a.example/f"), true).unwrap_err();
        assert_eq!(err.kind, FailureKind::Unsupported);
        let to = follow(&from, &loc("http://a.example/f"), false).unwrap();
        assert!(!to.tls && request::Origin::of(&to) != request::Origin::of(&from), "another origin gets no password");
        assert!(follow(&from, &loc("https://b.example/g"), true).is_ok());
        let plain = Target::parse("http://a.example/f").unwrap();
        assert!(follow(&plain, &loc("https://a.example/f"), true).is_ok(), "upgrades are fine");
        assert_eq!(follow(&from, &hyper::HeaderMap::new(), false).unwrap_err().kind, FailureKind::HttpStatus);
    }
}
