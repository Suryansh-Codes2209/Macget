//! The download coordinator: probe → plan → preallocate → dynamic worker pool
//! (steal, then endgame split) → fsync → rename. Mirrors
//! `DownloadCoordinator.runDownload` minus persistence/UI concerns.

use std::collections::{HashMap, VecDeque};
use std::net::SocketAddr;
use std::os::unix::fs::FileExt;
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Context as _};
use bytes::Bytes;
use http_body_util::{BodyExt, Empty};
use hyper::body::Body as _;
use hyper::header;
use hyper::{Method, Request, StatusCode};
use tokio::sync::mpsc;
use tokio::task::JoinHandle;

use crate::net::{self, Link, Pool, Sender, Target};
use crate::plan::{self, Span};

#[derive(Debug, Clone)]
pub struct Options {
    pub url: String,
    pub output: PathBuf,
    /// Worker count, clamped to 1...16 like `Download.threadCount`.
    pub connections: usize,
    /// Interfaces to bond across (BSD names, preference order). Fewer than two
    /// usable links, or too few threads for >= 2 slots each, means no bonding.
    pub bond: Vec<String>,
    /// Delay between initial worker spawns (`spawnStaggerNanos`, 100 ms).
    pub stagger: Duration,
    /// Bytes buffered per worker before a positional write. Swift uses 64 KiB.
    pub write_buf: usize,
    /// Attempts inside one worker spawn (`maxAttemptsPerChunk`, 5).
    pub max_attempts: u32,
    /// No bytes for this long restarts every worker (`stallTimeout`, 30 s).
    pub stall_timeout: Duration,
    pub user_agent: String,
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
}

struct Ctx {
    target: Target,
    addrs: Vec<SocketAddr>,
    links: Vec<Link>,
    pools: Vec<Pool>,
    file: std::fs::File,
    etag: Option<String>,
    ranged: bool,
    write_buf: usize,
    max_attempts: u32,
    user_agent: String,
    total_written: AtomicU64,
    link_bytes: Vec<AtomicU64>,
    retries: AtomicU64,
}

#[derive(Debug)]
enum FetchErr {
    /// Never retried: the server can't serve this download correctly.
    Fatal(String),
    Retryable(String),
}

enum Outcome {
    Ok,
    Fatal(String),
    Exhausted { attempts: u32, progressed: bool },
}

enum Ev {
    Done { id: u64, outcome: Outcome },
    /// An attempt on the default link failed having moved < 16 KiB.
    NoProgress,
}

struct Piece {
    id: u64,
    start: u64,
    end: u64,
    written: Arc<AtomicU64>,
    attempts: u32,
}

impl Piece {
    fn span(&self) -> Span {
        Span { id: self.id, start: self.start, end: self.end, written: self.written.load(Ordering::Acquire) }
    }
}

struct Running {
    handle: JoinHandle<()>,
    link: usize,
}

pub struct ProbeResult {
    pub total: Option<u64>,
    pub ranges: bool,
    pub etag: Option<String>,
}

fn header_str(h: &hyper::HeaderMap, name: header::HeaderName) -> Option<String> {
    h.get(name).and_then(|v| v.to_str().ok()).map(str::to_string)
}

fn request(ctx_target: &Target, ua: &str, method: Method) -> hyper::http::request::Builder {
    Request::builder()
        .method(method)
        .uri(ctx_target.path_and_query())
        .header(header::HOST, ctx_target.authority())
        .header(header::USER_AGENT, ua)
        .header(header::ACCEPT, "*/*")
}

/// `RangeProbe.probe`: HEAD first, then `GET Range: bytes=0-0`.
pub async fn probe(target: &Target, addrs: &[SocketAddr], link: &Link, pool: &Pool, ua: &str) -> anyhow::Result<ProbeResult> {
    let head = async {
        let mut s = match pool.take() {
            Some(s) => s,
            None => net::connect(target, addrs, link).await?,
        };
        s.ready().await?;
        let resp = s.send_request(request(target, ua, Method::HEAD).body(Empty::new())?).await?;
        let st = resp.status();
        if st == StatusCode::UNAUTHORIZED || st == StatusCode::PROXY_AUTHENTICATION_REQUIRED {
            bail!("auth required ({st})");
        }
        if !st.is_success() {
            bail!("HEAD returned {st}");
        }
        let h = resp.headers();
        let total = header_str(h, header::CONTENT_LENGTH).and_then(|v| v.parse().ok());
        let ranges = header_str(h, header::ACCEPT_RANGES).map(|v| v.eq_ignore_ascii_case("bytes")).unwrap_or(false);
        let etag = header_str(h, header::ETAG);
        drop(resp);
        pool.put(s);
        Ok::<_, anyhow::Error>(ProbeResult { total, ranges, etag })
    };
    if let Ok(r) = head.await {
        return Ok(r);
    }
    // Fallback: tiny ranged GET. Only the head matters; the connection is
    // dropped rather than draining a possibly-huge 200 body.
    let mut s = net::connect(target, addrs, link).await?;
    s.ready().await?;
    let req = request(target, ua, Method::GET).header(header::RANGE, "bytes=0-0").body(Empty::new())?;
    let resp = s.send_request(req).await?;
    let st = resp.status();
    let h = resp.headers();
    let etag = header_str(h, header::ETAG);
    if st == StatusCode::PARTIAL_CONTENT {
        let total = header_str(h, header::CONTENT_RANGE).and_then(|cr| cr.rsplit('/').next().and_then(|t| t.parse().ok()));
        Ok(ProbeResult { total, ranges: true, etag })
    } else if st.is_success() {
        let total = header_str(h, header::CONTENT_LENGTH).and_then(|v| v.parse().ok());
        Ok(ProbeResult { total, ranges: false, etag })
    } else {
        bail!("probe failed: HTTP {st}")
    }
}

/// `MACGET_RS_DEBUG=1` prints engine decisions to stderr.
fn debug(args: std::fmt::Arguments) {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    if *ON.get_or_init(|| std::env::var_os("MACGET_RS_DEBUG").is_some()) {
        eprintln!("[macget-rs] {args}");
    }
}

/// Longest a worker holds received bytes before writing them.
const FLUSH_INTERVAL: Duration = Duration::from_millis(250);

/// One HTTP attempt for `[start+written, end]` (`ChunkWorker.run`).
async fn fetch(ctx: &Ctx, link: usize, start: u64, end: u64, written: &AtomicU64) -> Result<(), FetchErr> {
    use FetchErr::*;
    let offset = start + written.load(Ordering::Acquire);
    if offset > end {
        return Ok(());
    }
    let pool = &ctx.pools[link];
    let mut sender: Sender = match pool.take() {
        Some(s) => s,
        None => net::connect(&ctx.target, &ctx.addrs, &ctx.links[link]).await.map_err(|e| Retryable(format!("connect: {e:#}")))?,
    };
    sender.ready().await.map_err(|e| Retryable(format!("conn not ready: {e}")))?;

    let mut rb = request(&ctx.target, &ctx.user_agent, Method::GET);
    if ctx.ranged {
        rb = rb.header(header::RANGE, format!("bytes={offset}-{end}"));
        if let Some(etag) = &ctx.etag {
            rb = rb.header(header::IF_RANGE, etag.as_str());
        }
    }
    let req = rb.body(Empty::<Bytes>::new()).map_err(|e| Fatal(e.to_string()))?;
    let resp = sender.send_request(req).await.map_err(|e| Retryable(format!("send: {e}")))?;

    // RangeResponseValidator.validate
    let st = resp.status().as_u16();
    if ctx.ranged {
        if st == 200 {
            return Err(Fatal("server refused Range (HTTP 200)".into()));
        }
        if st == 206 {
            let expected = format!("bytes {offset}-{end}/");
            if let Some(cr) = resp.headers().get(header::CONTENT_RANGE).and_then(|v| v.to_str().ok()) {
                if !cr.starts_with(&expected) {
                    return Err(Fatal(format!("wrong Content-Range: expected {expected}<total>, got {cr}")));
                }
            }
        }
    }
    let ok = if ctx.ranged { st == 206 } else { (200..300).contains(&st) };
    if !ok {
        // isTerminalHTTPStatus + auth; 429/503 and everything else retry.
        return Err(match st {
            401 | 403 | 404 | 407 | 410 | 451 => Fatal(format!("HTTP {st}")),
            _ => Retryable(format!("HTTP {st}")),
        });
    }

    let limit = end + 1;
    let mut pos = offset;
    let mut buf: Vec<u8> = Vec::with_capacity(ctx.write_buf);
    let flush = |buf: &mut Vec<u8>, pos: &mut u64| -> Result<(), FetchErr> {
        if buf.is_empty() {
            return Ok(());
        }
        // pwrite(2): positional, no shared seek, no lock between workers.
        ctx.file.write_all_at(buf, *pos).map_err(|e| Fatal(format!("write: {e}")))?;
        let n = buf.len() as u64;
        *pos += n;
        written.fetch_add(n, Ordering::AcqRel);
        ctx.total_written.fetch_add(n, Ordering::Relaxed);
        ctx.link_bytes[link].fetch_add(n, Ordering::Relaxed);
        buf.clear();
        Ok(())
    };

    let mut body = resp.into_body();
    let mut last_flush = Instant::now();
    let clean_end;
    loop {
        match body.frame().await {
            Some(Ok(frame)) => {
                let Ok(data) = frame.into_data() else { continue };
                let room = (limit - pos) as usize - buf.len();
                let usable = data.len().min(room);
                buf.extend_from_slice(&data[..usable]);
                // Flush when the buffer is full *or* has aged 250 ms. Without
                // the age bound a slow connection (e.g. 40 KB/s) holds a 1 MiB
                // buffer for ~25 s: progress is invisible to the 30 s stall
                // watchdog, and every cancel (split, demotion, stall restart)
                // throws the unflushed bytes away. Seen as "stalled" on OVH.
                if buf.len() >= ctx.write_buf || last_flush.elapsed() >= FLUSH_INTERVAL {
                    flush(&mut buf, &mut pos)?;
                    last_flush = Instant::now();
                }
                if pos + buf.len() as u64 >= limit {
                    // Got everything we asked for. If the server framed more,
                    // the connection can't be reused.
                    clean_end = usable == data.len() && body.is_end_stream();
                    break;
                }
            }
            Some(Err(e)) => {
                flush(&mut buf, &mut pos)?;
                return Err(Retryable(format!("body: {e}")));
            }
            None => {
                clean_end = true;
                break;
            }
        }
    }
    flush(&mut buf, &mut pos)?;
    if pos < limit {
        return Err(Retryable(format!("short body: {} of {} bytes", pos - offset, limit - offset)));
    }
    if clean_end {
        drop(body);
        pool.put(sender);
    }
    Ok(())
}

fn rand01(seed: u64) -> f64 {
    let mut x = seed ^ (Instant::now().elapsed().as_nanos() as u64) ^ 0x9E37_79B9_7F4A_7C15;
    x ^= std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos() as u64).unwrap_or(1);
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    (x.wrapping_mul(0x2545_F491_4F6C_DD1D) >> 11) as f64 / (1u64 << 53) as f64
}

/// `processChunkWithRetries`.
async fn worker(ctx: Arc<Ctx>, id: u64, start: u64, end: u64, written: Arc<AtomicU64>, link: usize, tx: mpsc::UnboundedSender<Ev>) {
    let at_spawn = written.load(Ordering::Acquire);
    let mut attempt = 0u32;
    loop {
        attempt += 1;
        let before = written.load(Ordering::Acquire);
        match fetch(&ctx, link, start, end, &written).await {
            Ok(()) => {
                let _ = tx.send(Ev::Done { id, outcome: Outcome::Ok });
                return;
            }
            Err(FetchErr::Fatal(m)) => {
                let _ = tx.send(Ev::Done { id, outcome: Outcome::Fatal(m) });
                return;
            }
            Err(FetchErr::Retryable(m)) => {
                debug(format_args!("piece {id} attempt {attempt}: {m}"));
                ctx.retries.fetch_add(1, Ordering::Relaxed);
                if !ctx.ranged {
                    // No-Range streams restart from byte 0.
                    let w = written.swap(0, Ordering::AcqRel);
                    ctx.total_written.fetch_sub(w, Ordering::Relaxed);
                }
                // Only default-link workers feed demotion (pinned links say nothing about the host).
                if link == 0 && written.load(Ordering::Acquire).saturating_sub(before) < plan::PROGRESS_CUTOFF {
                    let _ = tx.send(Ev::NoProgress);
                }
                if attempt >= ctx.max_attempts {
                    let progressed = written.load(Ordering::Acquire) > at_spawn;
                    let _ = tx.send(Ev::Done { id, outcome: Outcome::Exhausted { attempts: attempt, progressed } });
                    return;
                }
                let delay = plan::retry_delay_secs(attempt, rand01(id));
                tokio::time::sleep(Duration::from_secs_f64(delay)).await;
            }
        }
    }
}

struct Coordinator {
    ctx: Arc<Ctx>,
    pieces: Vec<Piece>,
    inflight: HashMap<u64, Running>,
    tx: mpsc::UnboundedSender<Ev>,
    cap: usize,
    quotas: Vec<plan::LinkQuota>,
    next_id: u64,
    splits: u64,
}

const MAX_CHUNK_ATTEMPTS_FACTOR: u32 = 5; // maxChunkAttempts = maxAttemptsPerChunk × 5

impl Coordinator {
    fn spans(&self) -> Vec<Span> {
        self.pieces.iter().map(Piece::span).collect()
    }

    fn all_complete(&self) -> bool {
        self.pieces.iter().all(|p| p.span().is_complete())
    }

    /// `pickRoute`: the link with the most free slots.
    fn pick_link(&self) -> usize {
        if self.quotas.is_empty() {
            return 0;
        }
        let mut occupied = vec![0usize; self.ctx.links.len()];
        for r in self.inflight.values() {
            occupied[r.link] += 1;
        }
        plan::next_link(&self.quotas, &occupied).unwrap_or(0)
    }

    fn spawn(&mut self, id: u64) {
        let Some(p) = self.pieces.iter().find(|p| p.id == id) else { return };
        let link = self.pick_link();
        let handle = tokio::spawn(worker(self.ctx.clone(), p.id, p.start, p.end, p.written.clone(), link, self.tx.clone()));
        self.inflight.insert(id, Running { handle, link });
    }

    async fn cancel(&mut self, id: u64) {
        if let Some(r) = self.inflight.remove(&id) {
            r.handle.abort();
            let _ = r.handle.await;
        }
    }

    /// `fillIdleSlots`: steal the next outstanding piece, else split the
    /// largest in-flight one, until the cap is reached or nothing is left.
    async fn fill_idle_slots(&mut self) {
        loop {
            let spans = self.spans();
            let inflight = &self.inflight;
            let action = plan::next_action(
                &spans,
                &|id| inflight.contains_key(&id),
                inflight.len(),
                self.cap,
                plan::MIN_SPLIT_BYTES,
                plan::MAX_PIECES_AFTER_SPLIT,
            );
            match action {
                plan::SlotAction::None => return,
                plan::SlotAction::Spawn(id) => self.spawn(id),
                plan::SlotAction::Split(id) => {
                    // `applySplit`: cancel the original first, then decide on
                    // its exact progress (the worker can't race us any more).
                    self.cancel(id).await;
                    let Some(idx) = self.pieces.iter().position(|p| p.id == id) else { continue };
                    let span = self.pieces[idx].span();
                    let mut nid = self.next_id;
                    let decision = plan::next_split(std::slice::from_ref(&span), plan::MIN_SPLIT_BYTES, &mut || {
                        nid += 1;
                        nid
                    });
                    self.next_id = nid;
                    let Some(d) = decision else {
                        continue; // now unassigned; next round re-spawns it
                    };
                    self.pieces[idx] = Piece {
                        id: d.shrunken.id,
                        start: d.shrunken.start,
                        end: d.shrunken.end,
                        written: Arc::new(AtomicU64::new(d.shrunken.written)),
                        attempts: 0,
                    };
                    self.pieces.push(Piece {
                        id: d.new_piece.id,
                        start: d.new_piece.start,
                        end: d.new_piece.end,
                        written: Arc::new(AtomicU64::new(0)),
                        attempts: 0,
                    });
                    self.splits += 1;
                    self.spawn(d.shrunken.id);
                    self.spawn(d.new_piece.id);
                }
            }
        }
    }

    /// `cancelExcessWorkers`: drop the in-flight workers with the least progress.
    async fn cancel_excess(&mut self) {
        if self.inflight.len() <= self.cap {
            return;
        }
        let mut by_progress: Vec<(u64, u64)> = self
            .inflight
            .keys()
            .filter_map(|id| self.pieces.iter().find(|p| p.id == *id).map(|p| (p.written.load(Ordering::Acquire), *id)))
            .collect();
        by_progress.sort();
        let excess = self.inflight.len() - self.cap;
        for (_, id) in by_progress.into_iter().take(excess) {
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

fn partial_path(output: &Path) -> PathBuf {
    let name = output.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_else(|| "download".into());
    output.with_file_name(format!(".{name}.macget-partial"))
}

/// Downloads `opts.url` to `opts.output`.
pub async fn download(opts: Options) -> anyhow::Result<Report> {
    let target = Target::parse(&opts.url)?;
    let addrs = net::resolve(&target).await?;
    let threads = opts.connections.clamp(1, plan::MAX_THREADS);

    // Links: bonding only when >= 2 links fit at >= 2 slots each, else the default route.
    let mut links = Vec::new();
    for name in &opts.bond {
        links.push(Link::named(name)?);
    }
    let quotas = plan::link_quotas(links.len(), threads);
    let bonded = !quotas.is_empty();
    if !bonded {
        links = vec![Link::default_route()];
    } else {
        links.truncate(quotas.len());
    }
    let pools: Vec<Pool> = links.iter().map(|_| Pool::default()).collect();

    let pr = probe(&target, &addrs, &links[0], &pools[0], &opts.user_agent).await?;
    let total = pr.total.ok_or_else(|| anyhow!("server did not report a size (unbounded streams are out of POC scope)"))?;

    // ChunkPlanner.plan with the 8 MB target for range-capable downloads.
    let mut next_id = 0u64;
    let mut ids = || {
        next_id += 1;
        next_id
    };
    let spans = if pr.ranges {
        plan::plan(total, threads, Some(plan::TARGET_PIECE_BYTES), &mut ids)
    } else {
        plan::plan(total, 1, None, &mut ids)
    };

    // FileWriter: create the partial and size it (sparse on APFS).
    if let Some(dir) = opts.output.parent() {
        if !dir.as_os_str().is_empty() {
            std::fs::create_dir_all(dir)?;
        }
    }
    let partial = partial_path(&opts.output);
    let file = std::fs::OpenOptions::new().create(true).truncate(true).read(true).write(true).open(&partial).with_context(|| format!("open {}", partial.display()))?;
    file.set_len(total)?;

    let ctx = Arc::new(Ctx {
        target,
        addrs,
        link_bytes: links.iter().map(|_| AtomicU64::new(0)).collect(),
        links,
        pools,
        file,
        etag: pr.etag.clone(),
        ranged: pr.ranges,
        write_buf: opts.write_buf.max(16 * 1024),
        max_attempts: opts.max_attempts.max(1),
        user_agent: opts.user_agent.clone(),
        total_written: AtomicU64::new(0),
        retries: AtomicU64::new(0),
    });

    let (tx, mut rx) = mpsc::unbounded_channel();
    let pieces_planned = spans.len();
    let mut co = Coordinator {
        ctx: ctx.clone(),
        pieces: spans
            .into_iter()
            .map(|s| Piece { id: s.id, start: s.start, end: s.end, written: Arc::new(AtomicU64::new(0)), attempts: 0 })
            .collect(),
        inflight: HashMap::new(),
        tx,
        cap: if pr.ranges { threads } else { 1 },
        quotas,
        next_id,
        splits: 0,
    };

    let total_attempt_cap = opts.max_attempts.max(1) * MAX_CHUNK_ATTEMPTS_FACTOR;
    let mut staggering = true;
    let mut stagger = tokio::time::interval(opts.stagger.max(Duration::from_millis(1)));
    stagger.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut tick = tokio::time::interval(Duration::from_millis(250));
    let mut samples: VecDeque<(Instant, u64)> = VecDeque::new();
    let mut rapid_failures: VecDeque<Instant> = VecDeque::new();
    let mut last_progress = (Instant::now(), 0u64);
    let mut stall_restarts = 0u32;
    let mut ticks = 0u64;
    let mut parks = 0u32;

    let result: anyhow::Result<()> = loop {
        if total == 0 || co.all_complete() {
            break Ok(());
        }
        tokio::select! {
            // `fillWorkersUpToTarget`: one spawn per stagger tick.
            _ = stagger.tick(), if staggering => {
                let spans = co.spans();
                let next = spans.iter().find(|s| !s.is_complete() && !co.inflight.contains_key(&s.id)).map(|s| s.id);
                match next {
                    Some(id) if co.inflight.len() < co.cap => co.spawn(id),
                    _ => staggering = false,
                }
            }
            ev = rx.recv() => {
                let Some(ev) = ev else { break Err(anyhow!("event channel closed")) };
                match ev {
                    Ev::Done { id, outcome } => {
                        if co.inflight.remove(&id).is_none() {
                            continue; // a worker we already cancelled (split/demotion)
                        }
                        match outcome {
                            Outcome::Ok => {}
                            Outcome::Fatal(m) => break Err(anyhow!(m)),
                            Outcome::Exhausted { attempts, progressed } => {
                                if let Some(p) = co.pieces.iter_mut().find(|p| p.id == id) {
                                    p.attempts = if progressed { attempts } else { p.attempts + attempts };
                                    if p.attempts >= total_attempt_cap {
                                        break Err(anyhow!("piece {}-{} failed {} times", p.start, p.end, p.attempts));
                                    }
                                }
                            }
                        }
                        // `chunkFinished` → `fillIdleSlots` fills up to the cap,
                        // even mid-stagger (as in Swift).
                        co.fill_idle_slots().await;
                    }
                    Ev::NoProgress => {
                        // noteRapidFailure / DemotionPolicy
                        let now = Instant::now();
                        while rapid_failures.front().is_some_and(|t| now.duration_since(*t).as_secs_f64() > plan::DEMOTE_WINDOW_SECS) {
                            rapid_failures.pop_front();
                        }
                        rapid_failures.push_back(now);
                        let speed = speed_of(&samples);
                        if plan::should_demote(rapid_failures.len(), speed) && co.cap > 1 {
                            co.cap = (co.cap / 2).max(1);
                            debug(format_args!("demoted to {} workers", co.cap));
                            rapid_failures.clear();
                            co.cancel_excess().await;
                        }
                    }
                }
            }
            _ = tick.tick() => {
                let now = Instant::now();
                let bytes = ctx.total_written.load(Ordering::Relaxed);
                samples.push_back((now, bytes));
                ticks += 1;
                if ticks % 20 == 0 {
                    debug(format_args!("{:.0}s: {bytes} bytes, {} workers, cap {}", ticks as f64 / 4.0, co.inflight.len(), co.cap));
                }
                while samples.front().is_some_and(|(t, _)| now.duration_since(*t) > Duration::from_secs(3)) {
                    samples.pop_front();
                }
                // Stall watchdog.
                if bytes > last_progress.1 {
                    last_progress = (now, bytes);
                    stall_restarts = 0;
                } else if now.duration_since(last_progress.0) >= opts.stall_timeout && !co.inflight.is_empty() {
                    if stall_restarts >= 3 {
                        // Swift parks the download ("Waiting to retry — no data
                        // received") and DownloadEngine retries it after 30 s,
                        // 1 min, 2 min, then every 5 min. Mirror that in-process;
                        // give up after 6 parks so a dead host still ends.
                        parks += 1;
                        if parks > 6 {
                            break Err(anyhow!("stalled: no data received"));
                        }
                        let wait = [30u64, 60, 120, 300][(parks as usize - 1).min(3)];
                        debug(format_args!("stalled: parked, retrying in {wait}s"));
                        co.abort_all().await;
                        tokio::time::sleep(Duration::from_secs(wait)).await;
                        stall_restarts = 0;
                        last_progress.0 = Instant::now();
                        co.fill_idle_slots().await;
                        continue;
                    }
                    stall_restarts += 1;
                    debug(format_args!("stall restart {stall_restarts}: {} workers in flight", co.inflight.len()));
                    last_progress.0 = now;
                    co.abort_all().await;
                    co.fill_idle_slots().await;
                }
            }
        }
    };

    let final_workers = co.cap;
    co.abort_all().await;
    result?;

    // FileWriter.close(): synchronize() is fsync(2) (not F_FULLFSYNC).
    if unsafe { libc::fsync(ctx.file.as_raw_fd()) } != 0 {
        bail!("fsync: {}", std::io::Error::last_os_error());
    }
    std::fs::rename(&partial, &opts.output)?;

    Ok(Report {
        bytes: ctx.total_written.load(Ordering::Relaxed),
        supports_range: pr.ranges,
        pieces_planned,
        pieces_final: co.pieces.len(),
        splits: co.splits,
        retries: ctx.retries.load(Ordering::Relaxed),
        final_workers,
        link_bytes: ctx.links.iter().zip(&ctx.link_bytes).map(|(l, b)| (l.name.clone(), b.load(Ordering::Relaxed))).collect(),
        bonded,
    })
}

fn speed_of(samples: &VecDeque<(Instant, u64)>) -> f64 {
    match (samples.front(), samples.back()) {
        (Some((t0, b0)), Some((t1, b1))) if t1 > t0 => (b1 - b0) as f64 / t1.duration_since(*t0).as_secs_f64(),
        _ => 0.0,
    }
}
