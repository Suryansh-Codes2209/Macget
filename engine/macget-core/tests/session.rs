//! The session API against the in-process bench server: event order,
//! cancel, stall, typed failures and the initial cap.

use std::os::unix::fs::FileExt;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use bench_server::ServerConfig;
use macget_core::session::{Event, FailureKind, PieceState, Session, Spec};

async fn start(cfg: ServerConfig) -> std::net::SocketAddr {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(bench_server::serve(listener, Arc::new(cfg)));
    addr
}

fn partial(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("macget-session-test-{}-{}", std::process::id(), name));
    std::fs::create_dir_all(&dir).unwrap();
    dir.join(".out.bin.macget-partial")
}

fn spec(url: String) -> Spec {
    let mut s = Spec::new(url);
    s.stagger = Duration::from_millis(1);
    s
}

/// Every event until the terminal one, which is returned separately. Fails
/// the test if anything arrives after it.
async fn drain(mut s: Session, mut on: impl FnMut(&Event, &Session)) -> (Vec<Event>, Event) {
    let mut seen = Vec::new();
    let terminal = loop {
        let ev = tokio::time::timeout(Duration::from_secs(60), s.next_event()).await.expect("event within 60 s").expect("a terminal event");
        on(&ev, &s);
        if ev.is_terminal() {
            break ev;
        }
        seen.push(ev);
    };
    assert!(s.next_event().await.is_none(), "nothing may follow the terminal event");
    (seen, terminal)
}

/// The partial holds the right bytes for every byte a piece claims.
fn assert_pieces_on_disk(path: &PathBuf, pieces: &[PieceState]) {
    let f = std::fs::File::open(path).unwrap();
    for p in pieces {
        let mut off = p.start;
        let end = p.start + p.written;
        while off < end {
            let n = ((end - off) as usize).min(64 * 1024);
            let mut buf = vec![0u8; n];
            f.read_exact_at(&mut buf, off).unwrap();
            assert_eq!(buf, bench_server::slice(off, n), "piece {} bytes at {off} differ", p.id);
            off += n as u64;
        }
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn events_run_probed_progress_done_and_the_partial_is_left_in_place() {
    let addr = start(ServerConfig { rate_per_conn: Some(8 << 20), ..Default::default() }).await;
    let size = 16 * 1024 * 1024 + 5;
    let path = partial("order");
    let s = Session::start(spec(format!("http://{addr}/gen/{size}.bin")));
    let p = path.clone();
    let (seen, terminal) = drain(s, move |ev, s| {
        if let Event::Probed(_) = ev {
            s.begin(&p, None, None);
        }
    })
    .await;
    let Event::Probed(probed) = &seen[0] else { panic!("first event must be Probed, got {:?}", seen[0]) };
    assert_eq!(probed.total, Some(size));
    assert!(probed.ranges);
    assert!(seen.iter().any(|e| matches!(e, Event::Progress(_))), "expected progress events");
    let Event::Done { bytes, stats } = terminal else { panic!("expected Done, got {terminal:?}") };
    assert_eq!(bytes, size);
    assert!(stats.supports_range);
    // The session never renames: the caller does.
    assert_eq!(bench_server::hex(&<sha2::Sha256 as sha2::Digest>::digest(std::fs::read(&path).unwrap())), bench_server::sha256_hex(size));
}

#[tokio::test(flavor = "multi_thread")]
async fn cancel_mid_download_stops_with_pieces_that_match_the_file() {
    // 4 x 1 MiB/s for 32 MiB: about 8 s, so a cancel at 25% lands mid-transfer.
    let addr = start(ServerConfig { rate_per_conn: Some(1 << 20), ..Default::default() }).await;
    let size = 32 * 1024 * 1024;
    let path = partial("cancel");
    let mut sp = spec(format!("http://{addr}/gen/{size}.bin"));
    sp.connections = 4;
    let s = Session::start(sp);
    let p = path.clone();
    let mut cancelled = false;
    let (_, terminal) = drain(s, move |ev, s| match ev {
        Event::Probed(_) => s.begin(&p, None, None),
        Event::Progress(pr) if !cancelled && pr.bytes >= size / 4 => {
            cancelled = true;
            s.cancel();
        }
        _ => {}
    })
    .await;
    let Event::Stopped { pieces } = terminal else { panic!("expected Stopped, got {terminal:?}") };
    let kept: u64 = pieces.iter().map(|p| p.written).sum();
    assert!(kept >= size / 4 && kept < size, "kept {kept} of {size}");
    assert!(pieces.iter().all(|p| !p.active), "no piece may be active after Stopped");
    // Pieces tile the file without gaps or overlap.
    let mut next = 0;
    for p in &pieces {
        assert_eq!(p.start, next, "pieces must tile the file");
        next = p.end + 1;
    }
    assert_eq!(next, size);
    assert_pieces_on_disk(&path, &pieces);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_silent_host_ends_in_stalled_then_stopped() {
    let addr = start(ServerConfig { stall_after: Some(3 << 20), ..Default::default() }).await;
    let size = 16 * 1024 * 1024;
    let path = partial("stall");
    let mut sp = spec(format!("http://{addr}/gen/{size}.bin"));
    sp.stall_timeout = Duration::from_millis(400);
    sp.idle_timeout = Duration::from_secs(30); // let the watchdog, not the worker, notice
    let s = Session::start(sp);
    let p = path.clone();
    let (seen, terminal) = drain(s, move |ev, s| {
        if let Event::Probed(_) = ev {
            s.begin(&p, None, None);
        }
    })
    .await;
    assert!(matches!(seen.last(), Some(Event::Stalled)), "Stalled must come right before the terminal event");
    let Event::Stopped { pieces } = terminal else { panic!("expected Stopped, got {terminal:?}") };
    let kept: u64 = pieces.iter().map(|p| p.written).sum();
    assert!(kept > 0 && kept <= 3 << 20, "kept {kept}");
    assert_pieces_on_disk(&path, &pieces);
}

#[tokio::test(flavor = "multi_thread")]
async fn missing_file_fails_with_its_http_status() {
    let addr = start(ServerConfig::default()).await;
    let s = Session::start(spec(format!("http://{addr}/nope.bin")));
    let (seen, terminal) = drain(s, |_, _| {}).await;
    assert!(seen.is_empty(), "no Probed for a failed probe");
    let Event::Failed { kind, http_status, .. } = terminal else { panic!("expected Failed, got {terminal:?}") };
    assert_eq!(kind, FailureKind::HttpStatus);
    assert_eq!(http_status, Some(404));
}

/// A full server answers the probe with 429. That is "come back in a second",
/// not an answer about the file, so the session waits and asks again.
#[tokio::test(flavor = "multi_thread")]
async fn a_probe_refused_by_a_full_server_is_retried() {
    let size = 3_000_000u64;
    let addr = start(ServerConfig { max_conns: Some(4), ..Default::default() }).await;
    let mut others = Vec::new();
    for _ in 0..4 {
        others.push(tokio::net::TcpStream::connect(addr).await.unwrap());
    }
    tokio::time::sleep(Duration::from_millis(100)).await;
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(1200)).await;
        drop(others);
    });
    let path = partial("busy-probe");
    let s = Session::start(spec(format!("http://{addr}/gen/{size}.bin")));
    let (_, terminal) = drain(s, |ev, s| {
        if matches!(ev, Event::Probed(_)) {
            s.begin(&path, None, None);
        }
    })
    .await;
    assert!(matches!(terminal, Event::Done { bytes, .. } if bytes == size), "{terminal:?}");
}

/// Always full: the session gives up with the status, so the app can decide
/// what to do. It doesn't sleep through a wait longer than `stall_timeout`.
#[tokio::test(flavor = "multi_thread")]
async fn a_probe_refused_every_time_fails_with_the_status() {
    let addr = start(ServerConfig { max_conns: Some(0), ..Default::default() }).await;
    for (attempts, patience, at_least, at_most) in [(2, 30_000, 900, 5_000), (5, 300, 0, 900)] {
        let mut sp = spec(format!("http://{addr}/gen/1000.bin"));
        sp.max_attempts = attempts;
        sp.stall_timeout = Duration::from_millis(patience);
        let began = std::time::Instant::now();
        let (_, terminal) = drain(Session::start(sp), |_, _| {}).await;
        let took = began.elapsed().as_millis();
        assert!(matches!(terminal, Event::Failed { kind: FailureKind::HttpStatus, http_status: Some(429), .. }), "{terminal:?}");
        assert!((at_least..at_most).contains(&took), "took {took} ms");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn cancel_works_while_waiting_for_a_full_server() {
    let addr = start(ServerConfig { max_conns: Some(0), ..Default::default() }).await;
    let s = Session::start(spec(format!("http://{addr}/gen/1000.bin")));
    tokio::time::sleep(Duration::from_millis(300)).await;
    let began = std::time::Instant::now();
    s.cancel();
    let (_, terminal) = drain(s, |_, _| {}).await;
    assert!(matches!(terminal, Event::Stopped { .. }), "{terminal:?}");
    assert!(began.elapsed() < Duration::from_millis(500), "cancel waited {:?}", began.elapsed());
}

#[tokio::test(flavor = "multi_thread")]
async fn bad_url_fails_as_bad_url() {
    let s = Session::start(spec("ftp://example.invalid/x".into()));
    let (_, terminal) = drain(s, |_, _| {}).await;
    assert!(matches!(terminal, Event::Failed { kind: FailureKind::BadUrl, .. }), "got {terminal:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn cancel_before_begin_stops_without_touching_disk() {
    let addr = start(ServerConfig::default()).await;
    let path = partial("early");
    let _ = std::fs::remove_file(&path);
    let s = Session::start(spec(format!("http://{addr}/gen/1024.bin")));
    let (_, terminal) = drain(s, |ev, s| {
        if let Event::Probed(_) = ev {
            s.cancel();
        }
    })
    .await;
    assert_eq!(terminal, Event::Stopped { pieces: Vec::new() });
    assert!(!path.exists());
}

#[tokio::test(flavor = "multi_thread")]
async fn initial_cap_limits_workers_from_the_start() {
    let addr = start(ServerConfig { rate_per_conn: Some(4 << 20), ..Default::default() }).await;
    let size = 32 * 1024 * 1024;
    let path = partial("cap");
    let mut sp = spec(format!("http://{addr}/gen/{size}.bin"));
    sp.connections = 16;
    let s = Session::start(sp);
    let p = path.clone();
    let mut most = 0;
    let (_, terminal) = drain(s, |ev, s| match ev {
        Event::Probed(_) => s.begin(&p, Some(2), None),
        Event::Progress(pr) => {
            assert!(pr.workers <= 2 && pr.cap <= 2, "cap 2 exceeded: {} workers, cap {}", pr.workers, pr.cap);
            most = most.max(pr.workers);
        }
        _ => {}
    })
    .await;
    assert!(matches!(terminal, Event::Done { .. }), "got {terminal:?}");
    assert_eq!(most, 2);
}
