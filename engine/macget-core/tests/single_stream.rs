//! Downloads that can't use Range: one stream, every retry from byte 0.
//! Against a scripted server, because each connection has to behave
//! differently.

use std::path::PathBuf;
use std::time::Duration;

use macget_core::session::{Event, FailureKind, Session, Spec};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

/// How the server answers one GET. HEAD never uses one up.
#[derive(Clone)]
struct Reply {
    body: Vec<u8>,
    /// Close the connection after this many bytes, in the middle of the body.
    cut: Option<usize>,
    /// Pause after each of this many equal parts.
    parts: usize,
    pause: Duration,
}

impl Reply {
    fn all(body: Vec<u8>) -> Self {
        Reply { body, cut: None, parts: 1, pause: Duration::ZERO }
    }
}

/// Answers the nth GET with the nth reply (the last one repeats). `length`:
/// send Content-Length, else a chunked body and a HEAD that gives no size.
async fn serve(replies: Vec<Reply>, length: bool) -> String {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let gets = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
    tokio::spawn(async move {
        loop {
            let (mut c, _) = listener.accept().await.unwrap();
            let (replies, gets) = (replies.clone(), gets.clone());
            tokio::spawn(async move {
                loop {
                    let mut head = Vec::new();
                    while !head.ends_with(b"\r\n\r\n") {
                        match c.read_u8().await {
                            Ok(b) => head.push(b),
                            Err(_) => return,
                        }
                    }
                    let last = replies.last().unwrap();
                    let is_head = head.starts_with(b"HEAD");
                    let r = if is_head { last } else {
                        replies.get(gets.fetch_add(1, std::sync::atomic::Ordering::SeqCst)).unwrap_or(last)
                    };
                    let framing = if length { format!("Content-Length: {}", r.body.len()) } else { "Transfer-Encoding: chunked".into() };
                    c.write_all(format!("HTTP/1.1 200 OK\r\n{framing}\r\n\r\n").as_bytes()).await.unwrap();
                    if is_head {
                        continue;
                    }
                    let sent = &r.body[..r.cut.unwrap_or(r.body.len())];
                    for part in sent.chunks(sent.len().div_ceil(r.parts).max(1)) {
                        if !length {
                            let _ = c.write_all(format!("{:x}\r\n", part.len()).as_bytes()).await;
                        }
                        if c.write_all(part).await.is_err() {
                            return;
                        }
                        if !length {
                            let _ = c.write_all(b"\r\n").await;
                        }
                        tokio::time::sleep(r.pause).await;
                    }
                    if r.cut.is_some() {
                        return;
                    }
                    if !length {
                        let _ = c.write_all(b"0\r\n\r\n").await;
                    }
                }
            });
        }
    });
    format!("http://{addr}/f.bin")
}

fn bytes(n: usize) -> Vec<u8> {
    // Every 4 bytes differ, so data at the wrong offset shows.
    (0..n as u32 / 4).flat_map(|i| i.wrapping_mul(2_654_435_761).to_le_bytes()).collect()
}

fn partial(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("macget-single-test-{}-{name}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    dir.join(".out.bin.macget-partial")
}

fn spec(url: String) -> Spec {
    let mut s = Spec::new(url);
    s.stagger = Duration::from_millis(1);
    s
}

/// Runs to the end; `on` sees every event.
async fn run(sp: Spec, path: &PathBuf, mut on: impl FnMut(&Event, &Session)) -> Event {
    let mut s = Session::start(sp);
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(30), s.next_event()).await.expect("event within 30 s").expect("a terminal event");
        if let Event::Probed(p) = &ev {
            assert!(!p.ranges);
            s.begin(path, None, None);
        }
        on(&ev, &s);
        if ev.is_terminal() {
            return ev;
        }
    }
}

/// The first connection goes quiet halfway. The watchdog starts a new one,
/// which sends the file from its beginning.
#[tokio::test(flavor = "multi_thread")]
async fn a_stall_restart_writes_from_the_beginning() {
    let body = bytes(2 << 20);
    let quiet = Reply { parts: 2, pause: Duration::from_secs(20), ..Reply::all(body.clone()) };
    let mut sp = spec(serve(vec![quiet, Reply::all(body.clone())], true).await);
    sp.stall_timeout = Duration::from_millis(600);
    sp.idle_timeout = Duration::from_secs(20); // the watchdog, not the worker, notices
    let path = partial("stall");
    let end = run(sp, &path, |_, _| {}).await;
    let Event::Done { bytes, .. } = end else { panic!("{end:?}") };
    assert_eq!(bytes, 2 << 20);
    assert!(std::fs::read(&path).unwrap() == body, "the file is damaged");
}

/// A retry starts at zero again. It is slow, but it isn't a stall, even while
/// it has less than the first try had.
#[tokio::test(flavor = "multi_thread")]
async fn a_retry_below_the_old_mark_is_not_a_stall() {
    let body = bytes(4 << 20);
    let first = Reply { cut: Some(3 << 20), pause: Duration::from_millis(600), ..Reply::all(body.clone()) };
    let slow = Reply { parts: 12, pause: Duration::from_millis(200), ..Reply::all(body.clone()) };
    let mut sp = spec(serve(vec![first, slow], true).await);
    sp.stall_timeout = Duration::from_millis(900);
    let path = partial("slow-retry");
    let end = run(sp, &path, |_, _| {}).await;
    let Event::Done { stats, .. } = end else { panic!("{end:?}") };
    assert_eq!(stats.retries, 1);
    assert!(std::fs::read(&path).unwrap() == body, "the file is damaged");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_file_of_unknown_size_ends_where_the_server_ends_it() {
    let body = bytes(3 << 20);
    let slow = Reply { parts: 6, pause: Duration::from_millis(100), ..Reply::all(body.clone()) };
    let path = partial("open");
    let mut progress = 0;
    let end = run(spec(serve(vec![slow], false).await), &path, |ev, s| match ev {
        Event::Probed(p) => assert_eq!(p.total, None),
        Event::Progress(p) => {
            progress += 1;
            assert_eq!((p.total, p.pieces.len(), p.workers <= 1), (None, 0, true));
            s.set_connections(8); // must not split it
        }
        _ => {}
    })
    .await;
    let Event::Done { bytes, stats } = end else { panic!("{end:?}") };
    assert_eq!((bytes, stats.supports_range, stats.pieces_final), (3 << 20, false, 1));
    assert!(progress > 0);
    assert!(std::fs::read(&path).unwrap() == body, "the file is damaged");
}

/// The connection breaks, and the file is shorter the second time (a page
/// made for each request). Nothing of the first try may be left behind it.
#[tokio::test(flavor = "multi_thread")]
async fn a_shorter_retry_leaves_no_old_tail() {
    let short = bytes(1 << 20);
    let first = Reply { cut: Some(2 << 20), ..Reply::all(bytes(3 << 20)) };
    let path = partial("tail");
    let end = run(spec(serve(vec![first, Reply::all(short.clone())], false).await), &path, |_, _| {}).await;
    let Event::Done { bytes, stats } = end else { panic!("{end:?}") };
    assert_eq!((bytes, stats.retries), (1 << 20, 1));
    assert!(std::fs::read(&path).unwrap() == short, "the file is damaged");
}

#[tokio::test(flavor = "multi_thread")]
async fn an_empty_file_of_unknown_size_is_done() {
    let path = partial("empty");
    let end = run(spec(serve(vec![Reply::all(Vec::new())], false).await), &path, |_, _| {}).await;
    assert!(matches!(end, Event::Done { bytes: 0, .. }), "{end:?}");
    assert_eq!(std::fs::metadata(&path).unwrap().len(), 0);
}

#[tokio::test(flavor = "multi_thread")]
async fn an_unknown_size_that_keeps_breaking_is_truncated() {
    let cut = Reply { cut: Some(1 << 20), ..Reply::all(bytes(2 << 20)) };
    let mut sp = spec(serve(vec![cut], false).await);
    sp.max_attempts = 2;
    let end = run(sp, &partial("cut"), |_, _| {}).await;
    assert!(matches!(end, Event::Failed { kind: FailureKind::Truncated, .. }), "{end:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn stopping_an_unknown_size_reports_no_pieces() {
    let slow = Reply { parts: 20, pause: Duration::from_millis(200), ..Reply::all(bytes(2 << 20)) };
    let end = run(spec(serve(vec![slow], false).await), &partial("stop"), |ev, s| {
        if matches!(ev, Event::Progress(p) if p.bytes > 0) {
            s.cancel();
        }
    })
    .await;
    assert!(matches!(&end, Event::Stopped { pieces } if pieces.is_empty()), "{end:?}");
}
