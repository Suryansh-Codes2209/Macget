//! Resume: continuing from a piece table, and refusing to when the file or
//! the partial doesn't match.

use std::path::PathBuf;
use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::time::Duration;

use bench_server::ServerConfig;
use macget_core::session::{Event, FailureKind, PieceState, Resume, Session, Spec};
use sha2::Digest;

async fn start(cfg: ServerConfig) -> std::net::SocketAddr {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(bench_server::serve(listener, Arc::new(cfg)));
    addr
}

fn partial(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("macget-resume-test-{}-{}", std::process::id(), name));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir.join(".out.bin.macget-partial")
}

fn spec(url: String) -> Spec {
    let mut s = Spec::new(url);
    s.stagger = Duration::from_millis(1);
    s
}

/// Runs a session to its terminal event, calling `begin` with `resume` on Probed.
async fn run(sp: Spec, path: &PathBuf, resume: Option<Resume>, cancel_at: Option<u64>) -> (Option<macget_core::session::Probed>, Event) {
    let mut s = Session::start(sp);
    let mut probed = None;
    let mut resume = resume;
    let mut cancelled = false;
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(60), s.next_event()).await.expect("event within 60 s").expect("terminal event");
        match &ev {
            Event::Probed(p) => {
                probed = Some(p.clone());
                s.begin(path, None, resume.take());
            }
            Event::Progress(p) if !cancelled && cancel_at.is_some_and(|at| p.bytes >= at) => {
                cancelled = true;
                s.cancel();
            }
            _ => {}
        }
        if ev.is_terminal() {
            return (probed, ev);
        }
    }
}

fn sha(path: &PathBuf) -> String {
    bench_server::hex(&sha2::Sha256::digest(std::fs::read(path).unwrap()))
}

#[tokio::test(flavor = "multi_thread")]
async fn resume_after_cancel_finishes_without_refetching_kept_bytes() {
    let size = 32 * 1024 * 1024;
    let path = partial("continue");
    let first = start(ServerConfig { rate_per_conn: Some(1 << 20), ..Default::default() }).await;
    let mut sp = spec(format!("http://{first}/gen/{size}.bin"));
    sp.connections = 4;
    let (probed, ev) = run(sp, &path, None, Some(size / 4)).await;
    let Event::Stopped { pieces } = ev else { panic!("expected Stopped, got {ev:?}") };
    let probed = probed.unwrap();
    let kept: u64 = pieces.iter().map(|p| p.written).sum();
    assert!(kept >= size / 4);

    // Throttled so the server generates bytes about as fast as they are
    // delivered: unthrottled on loopback it runs megabytes ahead into socket
    // buffers, and those are counted even when a split cancels the connection.
    let cfg = ServerConfig { rate_per_conn: Some(8 << 20), ..Default::default() };
    let served = cfg.served_bytes.clone();
    let second = start(cfg).await;
    let resume = Resume { pieces, etag: probed.etag, last_modified: probed.last_modified };
    let mut sp = spec(format!("http://{second}/gen/{size}.bin"));
    sp.connections = 4;
    let (_, ev) = run(sp, &path, Some(resume), None).await;
    let Event::Done { bytes, .. } = ev else { panic!("expected Done, got {ev:?}") };
    assert_eq!(bytes, size);
    assert_eq!(sha(&path), bench_server::sha256_hex(size));
    let refetched = served.load(Ordering::SeqCst);
    // Only the missing bytes should come over the wire. Connections cut at
    // endgame splits add a little; refetching kept pieces would add at
    // least `kept` (>= 8 MiB).
    let missing = size - kept;
    assert!(refetched >= missing && refetched < missing + (2 << 20), "served {refetched}, missing {missing}");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_changed_etag_refuses_the_resume() {
    let size = 1024 * 1024;
    let path = partial("etag");
    std::fs::File::create(&path).unwrap().set_len(size).unwrap();
    let addr = start(ServerConfig::default()).await;
    let pieces = vec![PieceState { id: 1, start: 0, end: size - 1, written: 1000, active: false }];
    let resume = Resume { pieces, etag: Some("\"something-else\"".into()), last_modified: None };
    let (_, ev) = run(spec(format!("http://{addr}/gen/{size}.bin")), &path, Some(resume), None).await;
    assert!(matches!(ev, Event::Failed { kind: FailureKind::ValidatorChanged, .. }), "got {ev:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_changed_size_refuses_the_resume() {
    let size = 1024 * 1024;
    let path = partial("size");
    std::fs::File::create(&path).unwrap().set_len(size / 2).unwrap();
    let addr = start(ServerConfig::default()).await;
    let pieces = vec![PieceState { id: 1, start: 0, end: size / 2 - 1, written: 10, active: false }];
    let resume = Resume { pieces, etag: Some(format!("\"gen-{size}\"")), last_modified: None };
    let (_, ev) = run(spec(format!("http://{addr}/gen/{size}.bin")), &path, Some(resume), None).await;
    assert!(matches!(ev, Event::Failed { kind: FailureKind::ValidatorChanged, .. }), "got {ev:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_partial_of_the_wrong_size_is_a_mismatch() {
    let size = 1024 * 1024;
    let path = partial("short");
    std::fs::File::create(&path).unwrap().set_len(100).unwrap();
    let addr = start(ServerConfig::default()).await;
    let pieces = vec![PieceState { id: 1, start: 0, end: size - 1, written: 10, active: false }];
    let resume = Resume { pieces, etag: Some(format!("\"gen-{size}\"")), last_modified: None };
    let (_, ev) = run(spec(format!("http://{addr}/gen/{size}.bin")), &path, Some(resume), None).await;
    assert!(matches!(ev, Event::Failed { kind: FailureKind::PartialMismatch, .. }), "got {ev:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_piece_table_with_a_gap_is_a_mismatch() {
    let size = 1024 * 1024;
    let path = partial("gap");
    std::fs::File::create(&path).unwrap().set_len(size).unwrap();
    let addr = start(ServerConfig::default()).await;
    let pieces = vec![
        PieceState { id: 1, start: 0, end: 999, written: 0, active: false },
        PieceState { id: 2, start: 2000, end: size - 1, written: 0, active: false },
    ];
    let resume = Resume { pieces, etag: Some(format!("\"gen-{size}\"")), last_modified: None };
    let (_, ev) = run(spec(format!("http://{addr}/gen/{size}.bin")), &path, Some(resume), None).await;
    assert!(matches!(ev, Event::Failed { kind: FailureKind::PartialMismatch, .. }), "got {ev:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_file_replaced_mid_download_fails_fast_via_if_range() {
    // HEAD and the first two GETs see the old ETag; later GETs carry the old
    // one in If-Range and get a full 200 back.
    let size = 32 * 1024 * 1024;
    let path = partial("ifrange");
    let addr = start(ServerConfig { etag_change_after: Some(2), rate_per_conn: Some(4 << 20), ..Default::default() }).await;
    let mut sp = spec(format!("http://{addr}/gen/{size}.bin"));
    sp.connections = 4;
    let (_, ev) = run(sp, &path, None, None).await;
    assert!(matches!(ev, Event::Failed { kind: FailureKind::ValidatorChanged, http_status: Some(200), .. }), "got {ev:?}");
}
