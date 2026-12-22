//! A slow disk must not hold up the session's 250 ms tick. Its own test
//! binary: the write delay is process-wide.

use std::sync::Arc;
use std::time::{Duration, Instant};

use bench_server::ServerConfig;
use macget_core::engine::{download, set_test_write_delay, Options};
use macget_core::session::{Event, Session, Spec};
use sha2::{Digest, Sha256};

// Two runtime threads: blocking writes on them would starve everything else.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn progress_keeps_ticking_while_writes_are_slow() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(bench_server::serve(listener, Arc::new(ServerConfig { rate_per_conn: Some(4 << 20), ..Default::default() })));
    set_test_write_delay(Duration::from_millis(100));

    let dir = std::env::temp_dir().join(format!("macget-slowdisk-test-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let mut sp = Spec::new(format!("http://{addr}/gen/{}.bin", 1u64 << 30));
    sp.stagger = Duration::from_millis(1);
    sp.connections = 8;
    sp.write_buf = 64 * 1024; // many writes
    let mut s = Session::start(sp);

    let mut last: Option<Instant> = None;
    let mut worst = Duration::ZERO;
    let mut ticks = 0;
    let mut bytes = 0;
    while let Some(ev) = tokio::time::timeout(Duration::from_secs(30), s.next_event()).await.unwrap() {
        match ev {
            Event::Probed(_) => s.begin(dir.join(".big.macget-partial"), None, None),
            Event::Progress(p) => {
                let now = Instant::now();
                if let Some(l) = last {
                    // The first second includes the first slow writes, made
                    // before the switch to the blocking pool.
                    if ticks > 4 {
                        worst = worst.max(now - l);
                    }
                }
                last = Some(now);
                ticks += 1;
                bytes = p.bytes;
                if ticks == 20 {
                    s.cancel();
                }
            }
            ev if ev.is_terminal() => break,
            _ => {}
        }
    }

    // Splits stop workers in the middle of a write, and must still see how
    // much is left (this once made the session split forever).
    set_test_write_delay(Duration::from_millis(40));
    for i in 0..6 {
        let size = (12 << 20) + i;
        let mut o = Options::new(format!("http://{addr}/gen/{size}.bin"), dir.join("out.bin"));
        o.stagger = Duration::from_millis(1);
        o.connections = 5 + i as usize;
        let r = tokio::time::timeout(Duration::from_secs(20), download(o)).await.expect("the download hung").unwrap();
        assert_eq!(r.bytes, size);
        assert_eq!(bench_server::hex(&Sha256::digest(std::fs::read(dir.join("out.bin")).unwrap())), bench_server::sha256_hex(size));
    }
    set_test_write_delay(Duration::ZERO);
    let _ = std::fs::remove_dir_all(&dir);
    assert!(bytes > 0, "no bytes written");
    assert!(worst < Duration::from_millis(500), "a tick was {worst:?} late (expected ~250 ms apart)");
}
