//! Downloads through an HTTP or SOCKS proxy, checked against what the proxy saw.

use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use bench_server::{ProxyConfig, ServerConfig};
use macget_core::session::{Credential, Event, FailureKind, Headers, LinkRef, Proxy, ProxyKind, Route, Session, Spec};
use sha2::Digest;

const SIZE: u64 = 16 * 1024 * 1024 + 3;
/// `.invalid` never resolves (RFC 2606), so reaching it proves the proxy did
/// the lookup.
const NAME: &str = "files.invalid";

async fn listen() -> (tokio::net::TcpListener, SocketAddr) {
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let a = l.local_addr().unwrap();
    (l, a)
}

async fn server(cfg: ServerConfig) -> SocketAddr {
    let (l, a) = listen().await;
    tokio::spawn(bench_server::serve(l, Arc::new(cfg)));
    a
}

async fn proxy(upstream: SocketAddr, wants_password: bool) -> (Proxy, Arc<Mutex<Vec<String>>>) {
    let (l, a) = listen().await;
    let cfg = ProxyConfig { upstream: Some(upstream), wants_password, ..Default::default() };
    let heads = cfg.heads.clone();
    tokio::spawn(bench_server::serve_proxy(l, cfg));
    (Proxy { kind: ProxyKind::Http, host: a.ip().to_string(), port: a.port() }, heads)
}

async fn socks(upstream: Option<SocketAddr>, wants_password: bool) -> (Proxy, Arc<Mutex<Vec<String>>>) {
    let (l, a) = listen().await;
    let cfg = ProxyConfig { upstream, wants_password, socks: true, ..Default::default() };
    let heads = cfg.heads.clone();
    tokio::spawn(bench_server::serve_proxy(l, cfg));
    (Proxy { kind: ProxyKind::Socks5, host: a.ip().to_string(), port: a.port() }, heads)
}

fn spec(url: String, proxy: Proxy) -> Spec {
    let mut s = Spec::new(url);
    s.stagger = Duration::from_millis(1);
    s.connections = 4;
    s.max_attempts = 2;
    s.route = Route { proxies: vec![Some(proxy)], per_origin: false };
    s
}

fn partial(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("macget-proxy-test-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir.join(".out.bin.macget-partial")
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

fn assert_done(ev: Event, path: &PathBuf) {
    assert!(matches!(ev, Event::Done { bytes: SIZE, .. }), "{ev:?}");
    assert_eq!(bench_server::hex(&sha2::Sha256::digest(std::fs::read(path).unwrap())), bench_server::sha256_hex(SIZE));
}

#[tokio::test(flavor = "multi_thread")]
async fn http_goes_through_the_proxy_and_the_proxy_does_the_lookup() {
    let (p, heads) = proxy(server(ServerConfig::default()).await, false).await;
    let path = partial("http");
    assert_done(run(spec(format!("http://{NAME}/gen/{SIZE}.bin"), p), &path).await, &path);
    let heads = heads.lock().unwrap();
    assert!(heads.len() >= 2, "several connections: {heads:?}");
    for h in heads.iter() {
        assert!(h.contains(&format!(" http://{NAME}/gen/{SIZE}.bin HTTP/1.1")), "{h}");
        assert!(h.to_lowercase().contains(&format!("host: {NAME}")), "{h}");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_redirect_to_another_server_stays_on_the_proxy() {
    let backend = server(ServerConfig { redirect_base: Some("http://other.invalid".into()), ..Default::default() }).await;
    let (p, heads) = proxy(backend, false).await;
    let path = partial("redirect");
    assert_done(run(spec(format!("http://{NAME}/r/gen/{SIZE}.bin"), p), &path).await, &path);
    assert!(heads.lock().unwrap().iter().any(|h| h.contains(" http://other.invalid/gen/")));
}

/// Runs to the end, answering every `RouteNeeded` with `answer`. Also returns
/// what was asked.
async fn run_answering(sp: Spec, path: &PathBuf, answer: Vec<Option<Proxy>>) -> (Event, Vec<String>) {
    let mut s = Session::start(sp);
    let mut asked = Vec::new();
    loop {
        let ev = tokio::time::timeout(Duration::from_secs(60), s.next_event()).await.expect("event within 60 s").expect("terminal event");
        match &ev {
            Event::Probed(_) => s.begin(path, None, None),
            Event::RouteNeeded { origin } => {
                asked.push(origin.clone());
                s.set_route(origin, answer.clone());
            }
            _ => {}
        }
        if ev.is_terminal() {
            return (ev, asked);
        }
    }
}

/// The system settings may name another proxy for the second server.
#[tokio::test(flavor = "multi_thread")]
async fn a_redirect_to_another_server_asks_for_its_route() {
    let backend = server(ServerConfig { redirect_base: Some("http://other.invalid:8081".into()), ..Default::default() }).await;
    let (first, first_saw) = proxy(backend, false).await;
    let (second, second_saw) = proxy(backend, false).await;
    let mut sp = spec(format!("http://{NAME}/r/gen/{SIZE}.bin"), first.clone());
    sp.route.per_origin = true;
    let path = partial("per-origin");
    let (ev, asked) = run_answering(sp.clone(), &path, vec![Some(second)]).await;
    assert_done(ev, &path);
    assert_eq!(asked, ["http://other.invalid:8081"]);
    assert!(first_saw.lock().unwrap().iter().all(|h| !h.contains("other.invalid")));
    assert!(second_saw.lock().unwrap().iter().all(|h| h.contains("other.invalid")));

    // The caller doesn't know: nothing is sent to the second server.
    let (ev, _) = run_answering(sp, &partial("per-origin-unknown"), vec![]).await;
    assert!(matches!(ev, Event::Failed { kind: FailureKind::Unsupported, .. }), "{ev:?}");
    assert!(first_saw.lock().unwrap().iter().all(|h| !h.contains("other.invalid")));

    // No proxy for the first server, one for the second.
    let mut sp = Spec::new(format!("http://{backend}/r/gen/{SIZE}.bin"));
    sp.route.per_origin = true;
    let path = partial("per-origin-direct");
    let (ev, asked) = run_answering(sp, &path, vec![Some(first)]).await;
    assert_done(ev, &path);
    assert_eq!(asked.len(), 1);
    assert!(first_saw.lock().unwrap().iter().any(|h| h.contains(" http://other.invalid:8081/gen/")));
}

/// The second server needs a proxy, which an extra link would go around.
#[tokio::test(flavor = "multi_thread")]
async fn extra_links_stay_out_once_a_redirect_needs_a_proxy() {
    let cfg = ServerConfig::default();
    let seen = cfg.seen.clone();
    macget_core::net::set_test_link("proxyredirect", server(cfg).await);
    let backend = server(ServerConfig { redirect_base: Some("http://other.invalid".into()), ..Default::default() }).await;
    let (p, _) = proxy(backend, false).await;
    let mut sp = Spec::new(format!("http://{backend}/r/gen/{SIZE}.bin"));
    sp.connections = 4;
    sp.route.per_origin = true;
    sp.links = vec![LinkRef { id: "en0".into(), default: true }, LinkRef { id: "proxyredirect".into(), default: false }];
    let path = partial("links-redirect");
    let (ev, _) = run_answering(sp, &path, vec![Some(p)]).await;
    assert_done(ev, &path);
    assert!(seen.lock().unwrap().is_empty());
}

async fn dead_port() -> u16 {
    listen().await.1.port()
}

#[tokio::test(flavor = "multi_thread")]
async fn the_next_proxy_is_used_when_one_cannot_be_reached() {
    let dead = |port| Some(Proxy { kind: ProxyKind::Http, host: "127.0.0.1".into(), port });
    let nameless = Some(Proxy { kind: ProxyKind::Http, host: "proxy.invalid".into(), port: 1 });
    let (live, heads) = proxy(server(ServerConfig::default()).await, false).await;
    let mut sp = spec(format!("http://{NAME}/gen/{SIZE}.bin"), live.clone());
    sp.route.proxies = vec![dead(dead_port().await), nameless, Some(live.clone())];
    let path = partial("next");
    assert_done(run(sp.clone(), &path).await, &path);
    assert!(!heads.lock().unwrap().is_empty());

    // Directly, but only because the list says so.
    let backend = server(ServerConfig::default()).await;
    sp.url = format!("http://{backend}/gen/{SIZE}.bin");
    sp.route.proxies = vec![dead(dead_port().await), None];
    let path = partial("next-direct");
    assert_done(run(sp.clone(), &path).await, &path);

    // The first one works, so the second is left alone.
    let before = heads.lock().unwrap().len();
    sp.route.proxies = vec![None, Some(live)];
    let path = partial("next-first");
    assert_done(run(sp, &path).await, &path);
    assert_eq!(heads.lock().unwrap().len(), before);
}

/// An answer, even an unwelcome one, settles which proxy it is.
#[tokio::test(flavor = "multi_thread")]
async fn a_proxy_that_answers_is_not_skipped() {
    let backend = server(ServerConfig::default()).await;
    let (wants_password, _) = proxy(backend, true).await;
    let (other, heads) = proxy(backend, false).await;
    let mut sp = spec(format!("http://{NAME}/gen/{SIZE}.bin"), wants_password.clone());
    sp.route.proxies = vec![Some(wants_password), Some(other)];
    let ev = run(sp, &partial("no-skip")).await;
    assert!(matches!(ev, Event::Failed { kind: FailureKind::Unsupported, http_status: Some(407), .. }), "{ev:?}");
    assert!(heads.lock().unwrap().is_empty());
}

#[tokio::test(flavor = "multi_thread")]
async fn a_route_for_one_server_allows_redirects_within_it() {
    let (p, _) = proxy(server(ServerConfig::default()).await, false).await;
    let mut sp = spec(format!("http://{NAME}/r/gen/{SIZE}.bin"), p);
    sp.route.per_origin = true;
    let path = partial("same-origin");
    assert_done(run(sp, &path).await, &path);
}

/// https asks for a tunnel, and tells the proxy nothing but the address. The
/// server here doesn't speak TLS, so the download itself fails.
#[tokio::test(flavor = "multi_thread")]
async fn https_asks_for_a_tunnel_and_keeps_secrets_out_of_it() {
    let (p, heads) = proxy(server(ServerConfig::default()).await, false).await;
    let mut sp = spec(format!("https://{NAME}/gen/{SIZE}.bin?token=SECRET"), p);
    sp.headers = Headers(vec![("Cookie".into(), "sid=SECRET".into())]);
    sp.credential = Some(Credential { user: "u".into(), password: "SECRET".into() });
    let ev = run(sp, &partial("tunnel")).await;
    assert!(matches!(ev, Event::Failed { kind: FailureKind::Network, .. }), "{ev:?}");
    let heads = heads.lock().unwrap();
    assert!(!heads.is_empty());
    for h in heads.iter() {
        assert_eq!(h, &format!("CONNECT {NAME}:443 HTTP/1.1\r\nHost: {NAME}:443\r\n\r\n"));
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_proxy_that_wants_a_password_is_unsupported() {
    for scheme in ["http", "https"] {
        let (p, _) = proxy(server(ServerConfig::default()).await, true).await;
        let ev = run(spec(format!("{scheme}://{NAME}/gen/{SIZE}.bin"), p), &partial(&format!("407-{scheme}"))).await;
        assert!(matches!(ev, Event::Failed { kind: FailureKind::Unsupported, http_status: Some(407), .. }), "{scheme}: {ev:?}");
    }
}

/// An extra link would go around the proxy.
#[tokio::test(flavor = "multi_thread")]
async fn extra_links_are_not_used_with_a_proxy() {
    let cfg = ServerConfig::default();
    let seen = cfg.seen.clone();
    macget_core::net::set_test_link("proxytest", server(cfg).await);
    let (p, _) = proxy(server(ServerConfig::default()).await, false).await;
    let mut sp = spec(format!("http://{NAME}/gen/{SIZE}.bin"), p);
    sp.links = vec![LinkRef { id: "en0".into(), default: true }, LinkRef { id: "proxytest".into(), default: false }];
    let ev = run(sp, &partial("links")).await;
    assert!(matches!(ev, Event::Done { .. }), "{ev:?}");
    assert!(seen.lock().unwrap().is_empty());
}

/// A proxy that is down must never mean connecting without it.
#[tokio::test(flavor = "multi_thread")]
async fn a_dead_proxy_fails_instead_of_connecting_directly() {
    let cfg = ServerConfig::default();
    let seen = cfg.seen.clone();
    let backend = server(cfg).await;
    let (l, dead) = listen().await;
    drop(l);
    let ev = run(spec(format!("http://{backend}/gen/{SIZE}.bin"), Proxy { kind: ProxyKind::Http, host: "127.0.0.1".into(), port: dead.port() }), &partial("dead")).await;
    assert!(matches!(ev, Event::Failed { kind: FailureKind::Network, .. }), "{ev:?}");
    assert!(seen.lock().unwrap().is_empty());
}

/// A redirect to another server goes through the proxy as well, and the
/// requests inside the tunnel are ordinary ones.
#[tokio::test(flavor = "multi_thread")]
async fn socks_carries_everything_and_does_the_lookup() {
    let cfg = ServerConfig { redirect_base: Some("http://other.invalid:8081".into()), ..Default::default() };
    let (p, asked) = socks(Some(server(cfg).await), false).await;
    let path = partial("socks");
    assert_done(run(spec(format!("http://{NAME}/r/gen/{SIZE}.bin"), p), &path).await, &path);
    let asked = asked.lock().unwrap();
    assert_eq!(asked[0], format!("{NAME}:80"));
    assert!(asked.iter().skip(1).all(|a| a == "other.invalid:8081") && asked.len() > 2, "{asked:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn socks_takes_addresses_as_well_as_names() {
    let backend = server(ServerConfig::default()).await;
    let (p, asked) = socks(None, false).await;
    let path = partial("socks-ip");
    assert_done(run(spec(format!("http://{backend}/gen/{SIZE}.bin"), p), &path).await, &path);
    assert_eq!(asked.lock().unwrap()[0], backend.to_string());
    let (p, asked) = socks(Some(backend), false).await;
    let path = partial("socks-ip6");
    assert_done(run(spec(format!("http://[2001:db8::1]:99/gen/{SIZE}.bin"), p), &path).await, &path);
    assert_eq!(asked.lock().unwrap()[0], "[2001:db8::1]:99");
}

#[tokio::test(flavor = "multi_thread")]
async fn socks_that_wants_a_password_or_is_not_version_5_is_unsupported() {
    let (p, _) = socks(None, true).await;
    let ev = run(spec(format!("http://{NAME}/gen/{SIZE}.bin"), p), &partial("socks-auth")).await;
    assert!(matches!(ev, Event::Failed { kind: FailureKind::Unsupported, http_status: Some(407), .. }), "{ev:?}");

    // A web server answers the greeting with something else entirely.
    let backend = server(ServerConfig::default()).await;
    let p = Proxy { kind: ProxyKind::Socks5, host: "127.0.0.1".into(), port: backend.port() };
    let ev = run(spec(format!("https://{NAME}/gen/{SIZE}.bin"), p), &partial("socks-not")).await;
    assert!(matches!(ev, Event::Failed { kind: FailureKind::Unsupported | FailureKind::Network, .. }), "{ev:?}");
}

/// Nothing listens where the proxy is sent: the download fails, and is not
/// tried without the proxy.
#[tokio::test(flavor = "multi_thread")]
async fn socks_that_cannot_reach_the_server_fails() {
    let (l, closed) = listen().await;
    drop(l);
    let (p, asked) = socks(Some(closed), false).await;
    let cfg = ServerConfig::default();
    let seen = cfg.seen.clone();
    let backend = server(cfg).await;
    let ev = run(spec(format!("http://{backend}/gen/{SIZE}.bin"), p), &partial("socks-refused")).await;
    assert!(matches!(ev, Event::Failed { kind: FailureKind::Network, .. }), "{ev:?}");
    assert!(!asked.lock().unwrap().is_empty() && seen.lock().unwrap().is_empty());
}
