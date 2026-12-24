//! Combining network links. An extra link gets a server of its own through
//! `set_test_link`, so each test can say how "the phone" behaves; the default
//! link talks to the main server.

use std::path::PathBuf;
use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::time::{Duration, Instant};

use bench_server::{OverLimit, ServerConfig};
use macget_core::net::set_test_link;
use macget_core::session::{CapReason, Event, LinkProgress, LinkRef, LinkStatus, Session, Spec};

// Several pieces per connection, so links that join late get some.
const SIZE: u64 = 128 << 20;

async fn serve(cfg: ServerConfig) -> std::net::SocketAddr {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(bench_server::serve(listener, Arc::new(cfg)));
    addr
}

/// Slow enough that a download takes a second or two.
fn slow() -> ServerConfig {
    ServerConfig { rate_per_conn: Some(10 << 20), ..Default::default() }
}

/// A port nothing listens on.
async fn refused() -> std::net::SocketAddr {
    tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap().local_addr().unwrap()
}

/// `en0` as the default route, then the extra links.
fn with(extra: &[&str]) -> Vec<LinkRef> {
    let mut v = vec![LinkRef { id: "en0".into(), default: true }];
    v.extend(extra.iter().map(|id| LinkRef { id: id.to_string(), default: false }));
    v
}

fn spec(addr: std::net::SocketAddr, path: &str, links: Vec<LinkRef>) -> Spec {
    let mut s = Spec::new(format!("http://{addr}{path}/{SIZE}.bin"));
    s.stagger = Duration::from_millis(1);
    s.links = links;
    s
}

fn partial(name: &str) -> PathBuf {
    let dir = bench_server::test_dir(name);
    dir.join(".out.bin.macget-partial")
}

struct Run {
    /// The links of every progress event.
    links: Vec<Vec<LinkProgress>>,
    caps: Vec<(usize, CapReason)>,
    bonded: bool,
    link_bytes: Vec<(String, u64)>,
    took: Duration,
}

impl Run {
    fn saw(&self, id: &str, status: LinkStatus) -> bool {
        self.links.iter().flatten().any(|l| l.id == id && l.status == status)
    }

    fn bytes(&self, id: &str) -> u64 {
        self.link_bytes.iter().find(|(l, _)| l == id).map_or(0, |(_, b)| *b)
    }
}

/// Runs to the end, checks the file, and hands every progress event to `on`.
async fn run(name: &str, spec: Spec, mut on: impl FnMut(&Session, &[LinkProgress], u64)) -> Run {
    let path = partial(name);
    let began = Instant::now();
    let mut s = Session::start(spec);
    let (mut links, mut caps) = (Vec::new(), Vec::new());
    loop {
        match tokio::time::timeout(Duration::from_secs(40), s.next_event()).await.expect("an event within 40 s").expect("an event") {
            Event::Probed(_) => s.begin(&path, None, None),
            Event::Progress(p) => {
                on(&s, &p.links, p.bytes);
                links.push(p.links);
            }
            Event::CapLearned { cap, reason } => caps.push((cap, reason)),
            Event::Done { stats, .. } => {
                let file = std::fs::read(&path).unwrap();
                assert_eq!(file.len() as u64, SIZE);
                for (i, part) in file.chunks(64 * 1024).enumerate() {
                    assert!(part == bench_server::slice(i as u64 * 64 * 1024, part.len()), "wrong bytes in block {i}");
                }
                let _ = std::fs::remove_dir_all(path.parent().unwrap());
                return Run { links, caps, bonded: stats.bonded, link_bytes: stats.link_bytes, took: began.elapsed() };
            }
            ev => panic!("{ev:?}"),
        }
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn both_links_carry_the_file() {
    set_test_link("both1", serve(slow()).await);
    let r = run("both", spec(serve(slow()).await, "/gen", with(&["both1"])), |_, _, _| {}).await;
    assert!(r.bonded);
    assert!(r.bytes("en0") > SIZE / 5 && r.bytes("both1") > SIZE / 5, "{:?}", r.link_bytes);
    assert_eq!(r.bytes("en0") + r.bytes("both1"), SIZE);
    let busiest = r.links.iter().max_by_key(|l| l.iter().map(|x| x.connections).sum::<usize>()).unwrap();
    assert_eq!(busiest.iter().map(|l| (l.id.as_str(), l.connections)).collect::<Vec<_>>(), [("en0", 4), ("both1", 4)]);
}

/// The real thing: sockets bound to an interface.
#[tokio::test(flavor = "multi_thread")]
async fn a_pinned_interface_carries_bytes() {
    let r = run("lo0", spec(serve(slow()).await, "/gen", with(&["lo0"])), |_, _, _| {}).await;
    assert!(r.bytes("lo0") > 0, "{:?}", r.link_bytes);
}

#[tokio::test(flavor = "multi_thread")]
async fn one_link_is_an_ordinary_download() {
    for (name, links) in [("one", with(&[])), ("none", vec![]), ("missing", with(&["nosuchif9"]))] {
        let r = run(name, spec(serve(ServerConfig::default()).await, "/gen", links), |_, _, _| {}).await;
        assert!(!r.bonded);
        assert!(r.links.iter().all(Vec::is_empty), "nothing to split");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_link_the_server_refuses_is_dropped() {
    let cfg = ServerConfig { require_cookie: Some("never".into()), ..Default::default() };
    let seen = cfg.seen.clone();
    set_test_link("ref1", serve(cfg).await);
    let r = run("refused", spec(serve(slow()).await, "/gen", with(&["ref1"])), |_, _, _| {}).await;
    assert!(r.saw("ref1", LinkStatus::Rejected));
    assert!(r.caps.is_empty());
    assert!(seen.lock().unwrap().len() <= 4, "later workers must not try it again");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_link_without_range_is_dropped() {
    set_test_link("range1", serve(ServerConfig { no_ranges: true, ..Default::default() }).await);
    let r = run("range", spec(serve(slow()).await, "/gen", with(&["range1"])), |_, _, _| {}).await;
    assert!(r.saw("range1", LinkStatus::Rejected));
}

#[tokio::test(flavor = "multi_thread")]
async fn a_dead_link_is_dropped_and_teaches_nothing_about_the_host() {
    set_test_link("dead1", refused().await);
    let r = run("dead", spec(serve(slow()).await, "/gen", with(&["dead1"])), |_, _, _| {}).await;
    assert!(r.saw("dead1", LinkStatus::Down));
    assert!(r.caps.is_empty(), "{:?}", r.caps);
    assert_eq!(r.bytes("en0"), SIZE);
}

/// Unplugging must not wait for a timeout.
#[tokio::test(flavor = "multi_thread")]
async fn a_link_that_goes_away_gives_its_pieces_back_now() {
    set_test_link("gone1", serve(ServerConfig { max_conns: Some(0), over_limit: OverLimit::Silent, ..Default::default() }).await);
    let mut sent = false;
    let r = run("gone", spec(serve(slow()).await, "/gen", with(&["gone1"])), |s, links, _| {
        if !sent && links.iter().any(|l| l.id == "gone1" && l.connections > 0) {
            sent = true;
            s.set_links(with(&[]));
        }
    })
    .await;
    assert!(sent && r.saw("gone1", LinkStatus::Down));
    assert!(r.took < Duration::from_secs(12), "took {:?}", r.took);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_link_that_returns_is_used_again_unless_refused() {
    set_test_link("back1", refused().await);
    set_test_link("back2", serve(ServerConfig { require_cookie: Some("never".into()), ..Default::default() }).await);
    let good = serve(slow()).await;
    let mut step = 0;
    let r = run("back", spec(serve(ServerConfig { rate_per_conn: Some(5 << 20), ..Default::default() }).await, "/gen", with(&["back1", "back2"])), |s, links, _| {
        let is = |id: &str, st| links.iter().any(|l| l.id == id && l.status == st);
        if step == 0 && is("back1", LinkStatus::Down) && is("back2", LinkStatus::Rejected) {
            step = 1;
            s.set_links(with(&[]));
            set_test_link("back1", good);
            set_test_link("back2", good);
            s.set_links(with(&["back1", "back2"]));
        }
    })
    .await;
    assert_eq!(step, 1);
    assert!(r.bytes("back1") > 0, "{:?}", r.link_bytes);
    assert_eq!(r.bytes("back2"), 0, "a refusal is for the whole session");
}

#[tokio::test(flavor = "multi_thread")]
async fn links_can_be_switched_on_and_off_while_running() {
    set_test_link("onoff1", serve(slow()).await);
    let mut step = 0;
    let mut after_off = Vec::new();
    let r = run("onoff", spec(serve(ServerConfig { rate_per_conn: Some(5 << 20), ..Default::default() }).await, "/gen", vec![]), |s, links, bytes| {
        let (on, moved) = links.iter().find(|l| l.id == "onoff1").map_or((0, 0), |l| (l.connections, l.bytes));
        match step {
            0 if bytes > 0 => {
                assert!(links.is_empty());
                s.set_links(with(&["onoff1"]));
                step = 1;
            }
            // A connection counts from the moment it is planned, so wait for
            // its first bytes.
            1 if on > 0 && moved > 0 => {
                s.set_links(vec![]);
                step = 2;
            }
            // One event may already have been on its way.
            2 => step = 3,
            3 => after_off.push(on),
            _ => {}
        }
    })
    .await;
    assert_eq!(step, 3);
    assert!(r.bytes("onoff1") > 0);
    assert!(!after_off.is_empty() && after_off.iter().all(|n| *n == 0), "{after_off:?}");
}

/// The phone's healthy speed must not make a dead default link look like a
/// host that refuses connections.
#[tokio::test(flavor = "multi_thread")]
async fn a_dead_default_link_beside_a_healthy_one_is_not_the_hosts_fault() {
    set_test_link("alive1", serve(ServerConfig { rate_per_conn: Some(30 << 20), ..Default::default() }).await);
    let main = serve(ServerConfig { drop_after: Some(0), ..Default::default() }).await;
    let mut sp = spec(main, "/gen", with(&["alive1"]));
    sp.max_attempts = 2;
    let r = run("deaddefault", sp, |_, _, _| {}).await;
    assert_eq!(r.bytes("alive1"), SIZE);
    assert!(r.caps.is_empty(), "{:?}", r.caps);
}

/// A redirect to a URL tied to the address (here, to a cookie) that asked.
#[tokio::test(flavor = "multi_thread")]
async fn an_extra_link_follows_redirects_itself() {
    let signed = |who: &str| ServerConfig {
        rate_per_conn: Some(10 << 20),
        redirect_cookie: Some(format!("sid={who}")),
        require_cookie: Some(format!("sid={who}")),
        ..Default::default()
    };
    set_test_link("redir1", serve(signed("phone")).await);
    let r = run("redirect", spec(serve(signed("wifi")).await, "/r/gen", with(&["redir1"])), |_, _, _| {}).await;
    assert!(!r.saw("redir1", LinkStatus::Rejected));
    assert!(r.bytes("redir1") > SIZE / 5 && r.bytes("en0") > SIZE / 5, "{:?}", r.link_bytes);
}

#[tokio::test(flavor = "multi_thread")]
async fn an_expired_url_on_an_extra_link_is_fetched_again() {
    let cfg = ServerConfig { rate_per_conn: Some(10 << 20), token_uses: Some(3), ..Default::default() };
    let issued = cfg.tokens_issued.clone();
    set_test_link("expire1", serve(cfg).await);
    let r = run("expired", spec(serve(slow()).await, "/r/gen", with(&["expire1"])), |_, _, _| {}).await;
    assert_eq!(issued.load(Ordering::SeqCst), 2);
    assert!(!r.saw("expire1", LinkStatus::Rejected));
    assert!(r.bytes("expire1") > SIZE / 10, "{:?}", r.link_bytes);
}

/// Wi-Fi drops and the phone becomes the default route.
#[tokio::test(flavor = "multi_thread")]
async fn the_default_route_can_move_to_the_other_link() {
    set_test_link("moved1", serve(slow()).await);
    let mut sent = false;
    let r = run("moved", spec(serve(slow()).await, "/gen", with(&["moved1"])), |s, _, bytes| {
        if !sent && bytes > SIZE / 6 {
            sent = true;
            s.set_links(vec![LinkRef { id: "moved1".into(), default: true }]);
        }
    })
    .await;
    assert!(sent);
    assert!(r.bytes("moved1") > r.bytes("en0"), "{:?}", r.link_bytes);
    assert_eq!(r.links.last().unwrap().iter().find(|l| l.id == "en0").map_or(0, |l| l.connections), 0);
}

/// A host that allows two connections per address keeps the extra link's.
#[tokio::test(flavor = "multi_thread")]
async fn a_throttled_default_link_leaves_the_extra_link_alone() {
    let two = ServerConfig { rate_per_conn: Some(10 << 20), max_conns: Some(2), ..Default::default() };
    set_test_link("thr1", serve(slow()).await);
    let r = run("throttled", spec(serve(two).await, "/gen", with(&["thr1"])), |_, _, _| {}).await;
    assert!(r.caps.iter().all(|(cap, why)| *cap <= 2 && *why == CapReason::Throttled), "{:?}", r.caps);
    // Its exact share depends on how busy the machine is.
    assert!(r.bytes("thr1") > SIZE / 10, "{:?}", r.link_bytes);
}
