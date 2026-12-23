//! Redirects, request headers, Basic auth and cookies, checked against what
//! the bench server actually received.

use std::path::PathBuf;
use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::time::Duration;

use bench_server::{DigestAuth, Seen, ServerConfig};
use macget_core::session::{Credential, Event, FailureKind, Headers, Session, Spec};
use sha2::Digest;

async fn start(cfg: ServerConfig) -> (std::net::SocketAddr, Arc<std::sync::Mutex<Vec<Seen>>>) {
    let seen = cfg.seen.clone();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(bench_server::serve(listener, Arc::new(cfg)));
    (addr, seen)
}

fn partial(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("macget-redirect-test-{}-{}", std::process::id(), name));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir.join(".out.bin.macget-partial")
}

fn spec(url: String) -> Spec {
    let mut s = Spec::new(url);
    s.stagger = Duration::from_millis(1);
    s.connections = 4;
    s
}

async fn run(sp: Spec, path: &PathBuf) -> Event {
    let mut s = Session::start(sp);
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(60), s.next_event()).await.expect("event within 60 s").expect("terminal event");
        if let Event::Probed(_) = ev {
            s.begin(path, None, None);
        }
        if ev.is_terminal() {
            return ev;
        }
    }
}

fn assert_done(ev: Event, path: &PathBuf, size: u64) {
    let Event::Done { bytes, .. } = ev else { panic!("expected Done, got {ev:?}") };
    assert_eq!(bytes, size);
    assert_eq!(bench_server::hex(&sha2::Sha256::digest(std::fs::read(path).unwrap())), bench_server::sha256_hex(size));
}

const SIZE: u64 = 16 * 1024 * 1024 + 3;

#[tokio::test(flavor = "multi_thread")]
async fn follows_a_same_origin_redirect() {
    let (addr, seen) = start(ServerConfig::default()).await;
    let path = partial("same");
    assert_done(run(spec(format!("http://{addr}/r/gen/{SIZE}.bin")), &path).await, &path, SIZE);
    let seen = seen.lock().unwrap();
    // The probe resolves the redirect once; workers go straight to the target.
    assert_eq!(seen.iter().filter(|s| s.path.starts_with("/r/")).count(), 1);
    assert!(seen.iter().filter(|s| s.method == "GET").all(|s| s.path.starts_with("/gen/")));
}

#[tokio::test(flavor = "multi_thread")]
async fn secrets_do_not_cross_to_another_origin() {
    let (b, seen_b) = start(ServerConfig::default()).await;
    let (a, seen_a) = start(ServerConfig { redirect_base: Some(format!("http://{b}")), ..Default::default() }).await;
    let path = partial("cross");
    let mut sp = spec(format!("http://{a}/r/gen/{SIZE}.bin"));
    sp.headers = Headers(vec![
        ("Cookie".into(), "sid=secret".into()),
        ("Authorization".into(), "Bearer token".into()),
        ("Referer".into(), "https://example.com/page".into()),
        ("User-Agent".into(), "Browser/1.0".into()),
    ]);
    sp.credential = Some(Credential { user: "user".into(), password: "pass".into() });
    assert_done(run(sp, &path).await, &path, SIZE);

    let a = seen_a.lock().unwrap();
    assert!(!a.is_empty());
    for s in a.iter() {
        assert_eq!(s.cookie.as_deref(), Some("sid=secret"), "home origin keeps its cookie");
        assert_eq!(s.authorization.as_deref(), Some("Bearer token"));
    }
    let b = seen_b.lock().unwrap();
    assert!(b.len() >= 2, "probe plus workers on the redirect target");
    for s in b.iter() {
        assert_eq!(s.cookie, None, "Cookie crossed origins: {s:?}");
        assert_eq!(s.authorization, None, "Authorization crossed origins: {s:?}");
        assert_eq!(s.referer.as_deref(), Some("https://example.com/page"));
        assert_eq!(s.user_agent.as_deref(), Some("Browser/1.0"));
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_cookie_set_on_the_redirect_is_sent_to_the_target() {
    let (addr, _) = start(ServerConfig {
        redirect_cookie: Some("gate=open; Path=/; HttpOnly".into()),
        require_cookie: Some("gate=open".into()),
        ..Default::default()
    })
    .await;
    let path = partial("cookie");
    assert_done(run(spec(format!("http://{addr}/r/gen/{SIZE}.bin")), &path).await, &path, SIZE);
}

#[tokio::test(flavor = "multi_thread")]
async fn basic_auth_answers_the_challenge_over_http() {
    let (addr, seen) = start(ServerConfig { basic_auth: Some("Basic dXNlcjpwYXNz".into()), ..Default::default() }).await;
    let path = partial("basic");
    let mut sp = spec(format!("http://{addr}/gen/{SIZE}.bin"));
    sp.credential = Some(Credential { user: "user".into(), password: "pass".into() });
    assert_done(run(sp, &path).await, &path, SIZE);
    // Over http the first request goes without credentials; only the
    // challenge unlocks them.
    assert_eq!(seen.lock().unwrap()[0].authorization, None);
}

#[tokio::test(flavor = "multi_thread")]
async fn missing_or_wrong_credentials_are_auth_required() {
    let (addr, _) = start(ServerConfig { basic_auth: Some("Basic dXNlcjpwYXNz".into()), ..Default::default() }).await;
    for cred in [None, Some(Credential { user: "user".into(), password: "wrong".into() })] {
        let mut sp = spec(format!("http://{addr}/gen/{SIZE}.bin"));
        sp.credential = cred.clone();
        let ev = run(sp, &partial("noauth")).await;
        assert!(matches!(ev, Event::Failed { kind: FailureKind::AuthRequired, http_status: Some(401), .. }), "{cred:?}: {ev:?}");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_scheme_the_engine_does_not_speak_is_unsupported() {
    let (addr, _) = start(ServerConfig { basic_auth: Some("Basic dXNlcjpwYXNz".into()), challenge: Some("NTLM".into()), ..Default::default() }).await;
    let mut sp = spec(format!("http://{addr}/gen/{SIZE}.bin"));
    sp.credential = Some(Credential { user: "user".into(), password: "pass".into() });
    let ev = run(sp, &partial("ntlm")).await;
    assert!(matches!(ev, Event::Failed { kind: FailureKind::Unsupported, .. }), "{ev:?}");
}

fn digest(uses: usize) -> DigestAuth {
    DigestAuth { user: "user".into(), password: "pass".into(), uses, ..Default::default() }
}

#[tokio::test(flavor = "multi_thread")]
async fn digest_signs_every_request() {
    let d = digest(0);
    let (addr, seen) = start(ServerConfig { digest: Some(d.clone()), ..Default::default() }).await;
    let path = partial("digest");
    let mut sp = spec(format!("http://{addr}/gen/{SIZE}.bin?a=1&b=%20"));
    sp.credential = Some(Credential { user: "user".into(), password: "pass".into() });
    assert_done(run(sp, &path).await, &path, SIZE);
    let seen = seen.lock().unwrap();
    assert_eq!(seen[0].authorization, None);
    assert!(seen.len() > 2 && seen[1..].iter().all(|s| s.authorization.is_some()));
    assert_eq!((d.nonces.lock().unwrap().len(), d.wrong.load(Ordering::SeqCst)), (1, 0));
}

/// Several workers find out at once that the nonce ran out. It must not look
/// like a server that refuses connections.
#[tokio::test(flavor = "multi_thread")]
async fn a_nonce_that_runs_out_is_replaced_without_waiting() {
    let d = digest(2);
    let (addr, _) = start(ServerConfig { digest: Some(d.clone()), ..Default::default() }).await;
    let path = partial("digest-stale");
    let mut sp = spec(format!("http://{addr}/gen/{SIZE}.bin"));
    sp.credential = Some(Credential { user: "user".into(), password: "pass".into() });
    let ev = run(sp, &path).await;
    assert!(matches!(&ev, Event::Done { stats, .. } if stats.retries == 0), "{ev:?}");
    assert_done(ev, &path, SIZE);
    assert!(d.nonces.lock().unwrap().len() > 2);
    assert_eq!(d.wrong.load(Ordering::SeqCst), 0);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_wrong_digest_password_is_tried_once() {
    for cred in [None, Some(Credential { user: "user".into(), password: "wrong".into() })] {
        let d = digest(0);
        let (addr, _) = start(ServerConfig { digest: Some(d.clone()), ..Default::default() }).await;
        let mut sp = spec(format!("http://{addr}/gen/{SIZE}.bin"));
        sp.credential = cred.clone();
        let ev = run(sp, &partial("digest-wrong")).await;
        assert!(matches!(ev, Event::Failed { kind: FailureKind::AuthRequired, http_status: Some(401), .. }), "{cred:?}: {ev:?}");
        assert_eq!(d.wrong.load(Ordering::SeqCst), usize::from(cred.is_some()));
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn an_expired_signed_url_is_resolved_again() {
    // Token 0 (from the probe's redirect) is good for one GET; the next
    // worker gets 403, the session re-resolves and gets token 1.
    let (addr, seen) = start(ServerConfig { token_uses: Some(1), ..Default::default() }).await;
    let path = partial("signed");
    assert_done(run(spec(format!("http://{addr}/r/gen/{SIZE}.bin")), &path).await, &path, SIZE);
    let seen = seen.lock().unwrap();
    assert_eq!(seen.iter().filter(|s| s.path.starts_with("/r/")).count(), 2, "exactly one re-resolve");
    assert!(seen.iter().any(|s| s.path.ends_with("?t=1")));
}
