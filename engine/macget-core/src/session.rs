//! One download as a session: commands in, events out.
//!
//! This is the shape the app drives (through the FFI layer in a later phase;
//! see `docs/plans/2026-12-22-rust-engine-migration.md`, section 4.2). The
//! caller owns everything around the transfer: where the partial file lives,
//! the final name, persistence and retry policy across runs. The session owns
//! one run: probe, connections, retries, demotion, stall restarts, and writes
//! into the partial path it is given. It never renames the partial.
//!
//! ```text
//! Session::start(spec)          -> probing
//!   Event::Probed                (then waits for a command)
//! Command::Begin { partial_path, initial_cap, resume }
//!   Event::Progress              every 250 ms
//!   Event::CapLearned            when demotion or throttling lowers the cap
//!   Event::Stalled               after 3 stall restarts (then Stopped)
//! Command::Cancel                at any point
//!   terminal: Done | Stopped | Failed   (exactly one, always last)
//! ```

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use tokio::sync::mpsc;

use crate::net::{HttpMode, Target};
use crate::request::Origin;
use crate::routes::Answers;
pub use crate::net::{Login, Proxy, ProxyKind, Route};
pub use crate::request::{Credential, Headers};

/// Everything a session needs before it starts.
#[derive(Debug, Clone)]
pub struct Spec {
    pub url: String,
    /// Worker count, clamped to 1...16 like `Download.threadCount`.
    pub connections: usize,
    /// The network links to combine, preferred first. See [`Command::SetLinks`].
    pub links: Vec<LinkRef>,
    /// Delay between initial worker spawns (`spawnStaggerNanos`, 100 ms).
    pub stagger: Duration,
    /// Bytes buffered per worker before a positional write.
    pub write_buf: usize,
    /// Attempts inside one worker spawn (`maxAttemptsPerChunk`, 5).
    pub max_attempts: u32,
    /// No bytes for this long restarts every worker (`stallTimeout`, 30 s).
    pub stall_timeout: Duration,
    /// Used unless `headers` carries a `User-Agent`.
    pub user_agent: String,
    /// Sent on every request (e.g. Cookie, Referer from the browser).
    /// `Authorization` and `Cookie` go only to the URL's own origin.
    pub headers: Headers,
    /// Basic: sent up front over https, and over http once the server asks.
    pub credential: Option<Credential>,
    /// The proxies to go through, if any. `links` are then ignored.
    pub route: Route,
    pub http: HttpMode,
    /// Most HTTP/2 connections per link.
    pub h2_conns: usize,
    /// No response head within this long fails the attempt.
    pub header_timeout: Duration,
    /// No body bytes for this long fails the attempt.
    pub idle_timeout: Duration,
    /// Start at 2 workers and double as the host accepts them.
    pub ramp: bool,
}

impl Spec {
    pub fn new(url: impl Into<String>) -> Self {
        Spec {
            url: url.into(),
            connections: 8,
            links: Vec::new(),
            stagger: Duration::from_millis(100),
            write_buf: 1 << 20,
            max_attempts: 5,
            stall_timeout: Duration::from_secs(30),
            user_agent: "macget-rs/0.1 (POC)".into(),
            headers: Headers::default(),
            credential: None,
            route: Route::default(),
            http: HttpMode::Auto,
            h2_conns: 1,
            header_timeout: Duration::from_secs(15),
            idle_timeout: Duration::from_secs(20),
            ramp: true,
        }
    }
}

/// A network link the caller offers for combining.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LinkRef {
    /// The interface's BSD name, e.g. `en0`.
    pub id: String,
    /// The default route uses this one. Its connections are left to the
    /// routing table (a VPN keeps working); the others are pinned.
    pub default: bool,
}

/// What the caller tells a running session.
#[derive(Debug, Clone)]
pub enum Command {
    /// Start transferring into `partial_path`. Without `resume` the session
    /// creates (or truncates) and sizes it; with `resume` it keeps the bytes
    /// the piece table says are there. `initial_cap` limits workers from the
    /// start, e.g. a cap the app learned for this host earlier.
    Begin { partial_path: PathBuf, initial_cap: Option<usize>, resume: Option<Resume> },
    /// Change the worker count mid-download (`adjustThreadCount`), 1...16.
    /// Learned, demoted and throttled caps still apply on top.
    SetConnections(usize),
    /// The links that can be used now, preferred first: every one the user
    /// allows and that is up. Fewer than two means the default route only, as
    /// does a proxy or a server without Range. A link that is missing loses
    /// its connections at once; one that comes back gets another chance unless
    /// the server refused it.
    SetLinks(Vec<LinkRef>),
    /// Stop as soon as possible; the session ends with `Stopped`.
    Cancel,
}

/// What a previous run left on disk, from its `Stopped` or `Failed` event
/// (or the app's persisted pieces), plus the validators it ran against.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Resume {
    /// Must tile `[0, total)` in order, each `written` within its piece.
    pub pieces: Vec<PieceState>,
    /// The `Probed::etag` of the run that wrote these bytes.
    pub etag: Option<String>,
    /// The `Probed::last_modified` of that run.
    pub last_modified: Option<String>,
}

/// The server's answer to the probe.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Probed {
    /// `None` when the server didn't say: the file then comes in one stream
    /// and can't be resumed.
    pub total: Option<u64>,
    pub ranges: bool,
    pub etag: Option<String>,
    pub last_modified: Option<String>,
    /// Raw header, for the caller's filename logic.
    pub content_disposition: Option<String>,
    pub content_type: Option<String>,
    /// "h2" or "http/1.1".
    pub protocol: &'static str,
}

/// One piece of the file and how much of it is on disk.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PieceState {
    pub id: u64,
    /// First byte, inclusive.
    pub start: u64,
    /// Last byte, inclusive.
    pub end: u64,
    /// Bytes written from `start`. Only bytes already in the partial file are
    /// counted, so `[start, start + written)` is safe to keep on resume.
    pub written: u64,
    /// A worker is on it right now.
    pub active: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Progress {
    pub bytes: u64,
    /// `None` while the size isn't known. `pieces` is empty then.
    pub total: Option<u64>,
    pub pieces: Vec<PieceState>,
    /// Workers in flight.
    pub workers: usize,
    /// Workers allowed right now (ramp and learned cap).
    pub cap: usize,
    /// What holds the worker count where it is.
    pub limited_by: LimitedBy,
    pub protocol: &'static str,
    /// Per link, while links are combined or one dropped out. Else empty.
    pub links: Vec<LinkProgress>,
}

/// One link's share of the download.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LinkProgress {
    pub id: String,
    /// Bytes carried this session.
    pub bytes: u64,
    /// Workers on it right now.
    pub connections: usize,
    pub status: LinkStatus,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LinkStatus {
    Active,
    /// The server refused it (an address-bound URL, another CDN edge, ...).
    /// Out for the rest of the session.
    Rejected,
    /// It went away or kept failing. Back in once it disappears and returns.
    Down,
}

/// Swift's `ThreadLimitReason`, plus `Throttled`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LimitedBy {
    /// Running at the user's setting.
    UserSetting,
    /// A cap the app learned for this host earlier (`initial_cap`).
    LearnedHostCap,
    /// This download halved itself after rapid failures.
    Demoted,
    /// The host answered 429/503 and the cap fell to the workers still receiving.
    Throttled,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CapReason {
    /// Too many attempts failed without progress (`DemotionPolicy`).
    Demoted,
    /// The host answered 429/503.
    Throttled,
}

/// Why a session failed. Mirrors the kinds in the migration plan; the app
/// decides from this whether to fall back to the Swift engine.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FailureKind {
    /// 401, or 407 with the proxy that asks in [`Event::Failed`].
    AuthRequired,
    /// A status the download can't continue past (403, 404, 410, 451, a
    /// failed probe, or 200 to a Range request). `http_status` says which.
    HttpStatus,
    /// The server sent a different byte range than requested.
    WrongContentRange,
    /// The server's TLS certificate was rejected.
    TlsCertificate,
    /// A download without Range support kept ending early (every attempt
    /// restarts from byte 0).
    Truncated,
    /// The file on the server is not the one the resumed bytes came from
    /// (ETag, Last-Modified or size differ, or `If-Range` got a full 200).
    /// Start over without the partial.
    ValidatorChanged,
    /// The resume table doesn't fit the partial file (wrong size, gaps,
    /// overlaps). Start over without it.
    PartialMismatch,
    BadUrl,
    /// Name resolution, or the probe could not reach the server.
    Network,
    /// Creating, sizing, writing or syncing the partial file failed.
    Disk,
    /// One piece failed too many times without progress.
    AttemptsExhausted,
    /// Something this engine doesn't handle (e.g. Digest authentication).
    Unsupported,
    /// A bug: a panic or a broken invariant.
    Internal,
}

/// Counters for the finished run (what `engine::Report` reports).
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Stats {
    pub supports_range: bool,
    pub pieces_planned: usize,
    pub pieces_final: usize,
    pub splits: u64,
    pub retries: u64,
    pub final_workers: usize,
    /// (link name, bytes carried). One entry when not bonding.
    pub link_bytes: Vec<(String, u64)>,
    /// An extra link was used at some point.
    pub bonded: bool,
    pub protocol: &'static str,
    /// 429/503 answers received.
    pub throttled: u64,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Event {
    Probed(Probed),
    /// A redirect led to a server the caller hasn't given a route for
    /// ([`Route::per_origin`]). The session waits for [`Session::set_route`]
    /// with this `origin` (`https://host:port`). Can come at any time.
    RouteNeeded { origin: String },
    Progress(Progress),
    CapLearned { cap: usize, reason: CapReason },
    /// No bytes through 3 stall restarts. Followed by `Stopped`; retrying
    /// later is the caller's decision.
    Stalled,
    /// Every byte is in the partial file and synced. The caller renames it.
    Done { bytes: u64, stats: Stats },
    /// Cancelled or stalled. `pieces` is what is on disk.
    Stopped { pieces: Vec<PieceState> },
    /// `proxy`: the host and port of the proxy that refused, if one did.
    Failed { kind: FailureKind, message: String, http_status: Option<u16>, proxy: Option<(String, u16)>, pieces: Vec<PieceState> },
}

impl Event {
    /// The last event of every session is terminal.
    pub fn is_terminal(&self) -> bool {
        matches!(self, Event::Done { .. } | Event::Stopped { .. } | Event::Failed { .. })
    }
}

/// A running download. Dropping it cancels the session.
pub struct Session {
    commands: mpsc::UnboundedSender<Command>,
    events: mpsc::UnboundedReceiver<Event>,
    answers: Arc<Answers>,
}

impl Session {
    /// Starts probing `spec.url` on the current tokio runtime.
    pub fn start(spec: Spec) -> Session {
        let (cmd_tx, mut cmd_rx) = mpsc::unbounded_channel();
        let (ev_tx, ev_rx) = mpsc::unbounded_channel();
        let terminal_tx = ev_tx.clone();
        let answers = Arc::<Answers>::default();
        let shared = answers.clone();
        tokio::spawn(async move {
            let run = tokio::spawn(async move { crate::engine::run(spec, shared, &mut cmd_rx, &ev_tx).await });
            let last = match run.await {
                Ok(ev) if ev.is_terminal() => ev,
                Ok(ev) => internal(format!("session ended on a non-terminal event: {ev:?}")),
                Err(e) if e.is_panic() => internal(format!("engine panicked: {}", panic_message(e.into_panic()))),
                Err(e) => internal(format!("engine task ended: {e}")),
            };
            let _ = terminal_tx.send(last);
        });
        Session { commands: cmd_tx, events: ev_rx, answers }
    }

    /// Sends `Command::Begin`. Ignored unless the session is waiting after `Probed`.
    pub fn begin(&self, partial_path: impl Into<PathBuf>, initial_cap: Option<usize>, resume: Option<Resume>) {
        let _ = self.commands.send(Command::Begin { partial_path: partial_path.into(), initial_cap, resume });
    }

    /// Sends `Command::SetConnections`. Takes effect once transferring.
    pub fn set_connections(&self, n: usize) {
        let _ = self.commands.send(Command::SetConnections(n));
    }

    /// Sends `Command::SetLinks`.
    pub fn set_links(&self, links: Vec<LinkRef>) {
        let _ = self.commands.send(Command::SetLinks(links));
    }

    /// Answers [`Event::RouteNeeded`]: the ways to reach `origin`, in the order
    /// to try them. None at all: the caller doesn't know, and the session ends
    /// as `Unsupported` rather than guess.
    pub fn set_route(&self, origin: &str, proxies: Vec<Option<Proxy>>) {
        if let Ok(t) = Target::parse(origin) {
            self.answers.set(Origin::of(&t), proxies);
        }
    }

    pub fn cancel(&self) {
        let _ = self.commands.send(Command::Cancel);
    }

    /// The next event; `None` after the terminal one.
    pub async fn next_event(&mut self) -> Option<Event> {
        self.events.recv().await
    }
}

fn internal(message: String) -> Event {
    Event::Failed { kind: FailureKind::Internal, message, http_status: None, proxy: None, pieces: Vec::new() }
}

fn panic_message(p: Box<dyn std::any::Any + Send>) -> String {
    if let Some(s) = p.downcast_ref::<&str>() {
        (*s).to_string()
    } else if let Some(s) = p.downcast_ref::<String>() {
        s.clone()
    } else {
        "unknown panic".into()
    }
}
