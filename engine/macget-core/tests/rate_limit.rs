//! The process-wide speed limit, shared by two sessions. Its own test binary:
//! the limit is global, so no other test may run beside it.

use std::sync::Arc;
use std::time::{Duration, Instant};

use bench_server::ServerConfig;
use macget_core::rate::set_rate_limit;
use macget_core::session::{Event, Session, Spec};

#[tokio::test(flavor = "multi_thread")]
async fn two_sessions_share_one_limit() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(bench_server::serve(listener, Arc::new(ServerConfig::default())));

    const LIMIT: u64 = 4 << 20;
    set_rate_limit(Some(LIMIT));
    let dir = std::env::temp_dir().join(format!("macget-rate-test-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();

    // Each session reports its own bytes; the sum is what the limit governs.
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<(usize, u64)>();
    for i in 0..2 {
        let tx = tx.clone();
        let path = dir.join(format!(".s{i}.macget-partial"));
        let mut sp = Spec::new(format!("http://{addr}/gen/{}.bin", 1u64 << 30));
        sp.stagger = Duration::from_millis(1);
        sp.connections = 4;
        tokio::spawn(async move {
            let mut s = Session::start(sp);
            while let Some(ev) = s.next_event().await {
                match ev {
                    Event::Probed(_) => s.begin(&path, None, None),
                    Event::Progress(p) => {
                        if tx.send((i, p.bytes)).is_err() {
                            s.cancel();
                        }
                    }
                    ev if ev.is_terminal() => break,
                    _ => {}
                }
            }
        });
    }
    drop(tx);

    // Skip the first 2 s (the bucket starts with one second of tokens), then
    // measure 10 s.
    let mut bytes = [0u64; 2];
    let t0 = Instant::now();
    let mut start_total = None;
    while let Some((i, b)) = rx.recv().await {
        bytes[i] = b;
        let total = bytes[0] + bytes[1];
        let el = t0.elapsed();
        if el >= Duration::from_secs(2) && start_total.is_none() {
            start_total = Some((total, el));
        }
        if el >= Duration::from_secs(12) {
            let (s0, e0) = start_total.unwrap();
            let rate = (total - s0) as f64 / (el - e0).as_secs_f64();
            let off = (rate - LIMIT as f64).abs() / LIMIT as f64;
            assert!(off < 0.10, "measured {:.2} MiB/s against a {} MiB/s limit", rate / (1 << 20) as f64, LIMIT >> 20);
            assert!(bytes[0] > 0 && bytes[1] > 0, "both sessions moved bytes: {bytes:?}");
            break;
        }
    }
    drop(rx); // sessions cancel on their next progress
    set_rate_limit(None);
    let _ = std::fs::remove_dir_all(&dir);
}
