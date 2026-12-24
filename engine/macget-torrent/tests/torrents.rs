//! Whole torrents between engines on this Mac. Nothing here uses the internet.

use std::{
    collections::HashMap,
    net::SocketAddr,
    path::Path,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use librqbit::{create_torrent, spawn_utils::BlockingSpawner, CreateTorrentOptions};
use macget_torrent::{
    librqbit, Command, Event, FailureKind, Metadata, Options, Progress, Source, Spec, State,
    Torrent, Torrents,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
};

const MIB: usize = 1024 * 1024;

fn data(size: usize, seed: u64) -> Vec<u8> {
    (0..size as u64)
        .map(|i| ((i + seed).wrapping_mul(0x9E37_79B9_7F4A_7C15) >> 56) as u8)
        .collect()
}

async fn engine(state: Option<&Path>) -> Arc<Torrents> {
    Torrents::open(Options {
        listen: Some("127.0.0.1:0".parse().unwrap()),
        folder: state.map(Into::into),
        ..Default::default()
    })
    .await
    .unwrap()
}

/// The `info` part of a new torrent, for `private` and tracker lists of our own.
async fn torrent(path: &Path, private: bool, trackers: &[&str]) -> Vec<u8> {
    let options = CreateTorrentOptions { piece_length: Some(65536), ..Default::default() };
    let t = create_torrent(path, options, &BlockingSpawner::new(1)).await.unwrap();
    let all = t.as_bytes().unwrap();
    let at = all.windows(6).position(|w| w == b"4:info").unwrap() + 6;
    let mut info = all[at..all.len() - 1].to_vec();
    if private {
        info.pop();
        info.extend(b"7:privatei1ee");
    }
    let mut out = b"d13:announce-listl".to_vec();
    for t in trackers {
        out.extend(format!("l{}:{t}e", t.len()).into_bytes());
    }
    out.extend(b"e4:info");
    out.extend(info);
    out.push(b'e');
    out
}

struct Seeder {
    engine: Arc<Torrents>,
    _run: Torrent,
    addr: SocketAddr,
}

/// Seeds `folder`, which already holds everything.
async fn seed(folder: &Path, torrent: &[u8]) -> Seeder {
    let engine = engine(None).await;
    let mut spec = Spec::new(Source::File(torrent.to_vec()), folder.into());
    spec.resume = true;
    let mut run = engine.start(spec);
    until(&mut run, |e| matches!(e, Event::Progress(p) if p.state == State::Seeding)).await;
    let addr = SocketAddr::from(([127, 0, 0, 1], engine.port().unwrap()));
    Seeder { engine, _run: run, addr }
}

/// All events up to the first that fits, which is the last.
async fn until(t: &mut Torrent, fits: impl Fn(&Event) -> bool) -> Vec<Event> {
    let mut seen = vec![];
    let end = Instant::now() + Duration::from_secs(40);
    loop {
        let e = tokio::time::timeout(end - Instant::now(), t.next_event()).await;
        let e = e.unwrap_or_else(|_| panic!("too slow, last: {:?}", seen.last()));
        let e = e.unwrap_or_else(|| panic!("ended early, last: {:?}", seen.last()));
        let done = fits(&e);
        assert!(done || !e.is_terminal(), "unexpected end: {e:?}");
        seen.push(e);
        if done {
            return seen;
        }
    }
}

async fn end(t: &mut Torrent) -> Event {
    until(t, Event::is_terminal).await.pop().unwrap()
}

fn metadata(events: &[Event]) -> Metadata {
    let mut m = events.iter().filter_map(|e| match e {
        Event::Metadata(m) => Some(m.clone()),
        _ => None,
    });
    let one = m.next().expect("metadata");
    assert!(m.next().is_none(), "metadata came twice");
    one
}

fn last_progress(events: &[Event]) -> Progress {
    let p = events.iter().rev().find_map(|e| match e {
        Event::Progress(p) => Some(p.clone()),
        _ => None,
    });
    p.expect("progress")
}

fn once() -> Option<Duration> {
    Some(Duration::ZERO)
}

/// Answers every announce with `peers`, and keeps what it was asked.
async fn tracker(peers: Vec<SocketAddr>) -> (String, Arc<Mutex<Vec<HashMap<String, String>>>>) {
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/announce", l.local_addr().unwrap());
    let asked = Arc::new(Mutex::new(vec![]));
    let log = asked.clone();
    tokio::spawn(async move {
        while let Ok((mut s, _)) = l.accept().await {
            let (mut req, mut buf) = (vec![], [0; 4096]);
            while !req.windows(4).any(|w| w == b"\r\n\r\n") {
                match s.read(&mut buf).await {
                    Ok(n @ 1..) => req.extend(&buf[..n]),
                    _ => break,
                }
            }
            let line = String::from_utf8_lossy(&req).lines().next().unwrap_or("").to_string();
            let query = line.split(['?', ' ']).nth(2).unwrap_or("").to_string();
            let pairs = query.split('&').filter_map(|p| p.split_once('='));
            log.lock().unwrap().push(pairs.map(|(k, v)| (k.into(), v.into())).collect());
            let mut body = format!("d8:intervali1800e5:peers{}:", peers.len() * 6).into_bytes();
            for p in &peers {
                let std::net::IpAddr::V4(ip) = p.ip() else { unreachable!() };
                body.extend(ip.octets());
                body.extend(p.port().to_be_bytes());
            }
            body.push(b'e');
            let head = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len());
            let _ = s.write_all(&[head.as_bytes(), &body].concat()).await;
        }
    });
    (url, asked)
}

/// A folder `set` with `a.bin`, `sub/b.bin` and `c.bin`.
fn three_files(folder: &Path) -> [(&'static str, Vec<u8>); 3] {
    let files = [("a.bin", data(MIB, 1)), ("sub/b.bin", data(MIB + 5, 2)), ("c.bin", data(MIB, 3))];
    std::fs::create_dir_all(folder.join("set/sub")).unwrap();
    for (n, d) in &files {
        std::fs::write(folder.join("set").join(n), d).unwrap();
    }
    files
}

#[tokio::test(flavor = "multi_thread")]
async fn several_files_arrive_in_a_folder_of_their_own() {
    let (from, to) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let files = three_files(from.path());
    let t = torrent(&from.path().join("set"), false, &[]).await;
    let s = seed(from.path(), &t).await;

    let e = engine(None).await;
    let mut spec = Spec::new(Source::File(t.clone()), to.path().into());
    spec.peers = vec![s.addr];
    spec.seed_time = once();
    let mut run = e.start(spec);
    let events = until(&mut run, |e| matches!(e, Event::Done { .. })).await;
    let m = metadata(&events);
    assert_eq!((m.name.as_str(), m.private, m.total), ("set", false, 3 * MIB as u64 + 5));
    assert_eq!(m.files.len(), 3);
    assert_eq!(m.files[0].index, 1);
    assert!(m.files.iter().all(|f| f.selected && f.path.is_file()));
    let p = last_progress(&events);
    assert_eq!((p.state, p.bytes, p.total), (State::Seeding, m.total, m.total));
    for (n, d) in &files {
        assert!(std::fs::read(to.path().join("set").join(n)).unwrap() == *d, "{n}");
    }
    assert!(run.next_event().await.is_none());
}

#[tokio::test(flavor = "multi_thread")]
async fn only_the_chosen_files_are_downloaded() {
    let (from, to) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let files = three_files(from.path());
    let t = torrent(&from.path().join("set"), false, &[]).await;
    let s = seed(from.path(), &t).await;
    let e = engine(None).await;
    let mut spec = Spec::new(Source::File(t.clone()), to.path().into());
    let m = metadata(&until(&mut e.start(spec.clone()), |e| matches!(e, Event::Metadata(_))).await);
    let index = |n: &str| m.files.iter().find(|f| f.path.ends_with(n)).unwrap().index;
    std::fs::remove_dir_all(to.path().join("set")).ok();
    tokio::time::sleep(Duration::from_millis(500)).await;
    std::fs::remove_dir_all(to.path().join("set")).ok();

    let first = m.files[0].clone();
    spec.peers = vec![s.addr];
    spec.files = Some(vec![first.index]);
    let mut run = e.start(spec);
    let events = until(&mut run, |e| matches!(e, Event::Progress(p) if p.state == State::Seeding)).await;
    let m = metadata(&events);
    assert_eq!(m.files.iter().filter(|f| f.selected).count(), 1);
    assert!(last_progress(&events).total < 2 * MIB as u64);
    // One more, while it runs.
    let last = m.files[2].clone();
    run.send(Command::SetFiles(vec![first.index, last.index]));
    until(&mut run, |e| matches!(e, Event::Progress(p) if p.state == State::Seeding && p.total > 2 * MIB as u64 - 1)).await;
    run.stop();
    assert!(matches!(end(&mut run).await, Event::Stopped { .. }));
    for (n, d) in &files {
        let i = index(n);
        if i == first.index || i == last.index {
            assert!(std::fs::read(to.path().join("set").join(n)).unwrap() == *d, "{n}");
        }
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_stop_and_a_resume_carry_on_from_the_same_place() {
    let (from, to, state) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let d = data(8 * MIB, 7);
    std::fs::write(from.path().join("f.bin"), &d).unwrap();
    let t = torrent(&from.path().join("f.bin"), false, &[]).await;
    let s = seed(from.path(), &t).await;
    let e = engine(Some(state.path())).await;
    let mut spec = Spec::new(Source::File(t), to.path().into());
    spec.peers = vec![s.addr];
    spec.seed_time = once();

    let mut before = 0;
    for round in 0..3 {
        e.set_limits(None, Some(2 * MIB as u64));
        let mut run = e.start(spec.clone());
        let events = until(&mut run, |e| matches!(e, Event::Progress(p) if p.state == State::Downloading && p.bytes > before + MIB as u64)).await;
        // What was there counts from the start.
        let first = events.iter().find_map(|e| match e {
            Event::Progress(p) if p.state == State::Downloading => Some(p.bytes),
            _ => None,
        });
        assert!(first.unwrap() >= before, "round {round}: {first:?} after {before}");
        before = last_progress(&events).bytes;
        assert!(before < d.len() as u64, "too fast to test");
        run.stop();
        assert!(matches!(end(&mut run).await, Event::Stopped { .. }));
        let saved = std::fs::read_dir(state.path()).unwrap().filter(|f| f.as_ref().unwrap().file_name().to_string_lossy().ends_with(".pieces.json")).count();
        assert_eq!(saved, 1);
        spec.resume = true;
        if round == 1 {
            // Damaged behind our back: it is checked again in full, and repaired.
            use std::os::unix::fs::FileExt;
            let f = std::fs::File::options().write(true).open(to.path().join("f.bin")).unwrap();
            let bad = data(8 * MIB, 99);
            f.write_all_at(&bad, 0).unwrap();
            before = 0;
        }
    }
    e.set_limits(None, None);
    let mut run = e.start(spec);
    assert!(matches!(end(&mut run).await, Event::Done { .. }));
    assert!(std::fs::read(to.path().join("f.bin")).unwrap() == d);
    assert_eq!(std::fs::read_dir(state.path()).unwrap().count(), 0, "nothing to resume");
}

#[tokio::test(flavor = "multi_thread")]
async fn the_speed_limit_holds_and_can_be_lifted() {
    let (from, to) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    std::fs::write(from.path().join("f.bin"), data(6 * MIB, 7)).unwrap();
    let t = torrent(&from.path().join("f.bin"), false, &[]).await;
    let s = seed(from.path(), &t).await;
    let e = engine(None).await;
    e.set_limits(None, Some(MIB as u64));
    let mut spec = Spec::new(Source::File(t), to.path().into());
    spec.peers = vec![s.addr];
    let mut run = e.start(spec);
    let started = Instant::now();
    until(&mut run, |e| matches!(e, Event::Progress(p) if p.bytes >= 3 * MIB as u64)).await;
    // One second's worth may come at once.
    assert!(started.elapsed() >= Duration::from_millis(1500), "{:?}", started.elapsed());
    e.set_limits(None, None);
    until(&mut run, |e| matches!(e, Event::Progress(p) if p.state == State::Seeding)).await;
    // Less than one block per second still moves.
    s.engine.set_limits(Some(1), Some(1));
}

#[tokio::test(flavor = "multi_thread")]
async fn a_very_low_limit_is_slow_but_works() {
    let (from, to) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let d = data(65536, 7);
    std::fs::write(from.path().join("f.bin"), &d).unwrap();
    let t = torrent(&from.path().join("f.bin"), false, &[]).await;
    let s = seed(from.path(), &t).await;
    let e = engine(None).await;
    e.set_limits(Some(100), Some(100));
    s.engine.set_limits(Some(100), None);
    let mut spec = Spec::new(Source::File(t), to.path().into());
    spec.peers = vec![s.addr];
    spec.seed_time = once();
    assert!(matches!(end(&mut e.start(spec)).await, Event::Done { .. }));
    assert!(std::fs::read(to.path().join("f.bin")).unwrap() == d);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_magnet_link_becomes_a_torrent_with_its_own_trackers_only() {
    let (from, to) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let d = data(2 * MIB, 7);
    std::fs::write(from.path().join("f.bin"), &d).unwrap();
    let t = torrent(&from.path().join("f.bin"), false, &[]).await;
    let s = seed(from.path(), &t).await;
    let (own, _) = tracker(vec![]).await;
    let (public, asked) = tracker(vec![s.addr]).await;
    let hash = librqbit::torrent_from_bytes(&t).unwrap().info_hash.as_string();
    let e = engine(None).await;
    let mut spec = Spec::new(Source::Magnet(format!("magnet:?xt=urn:btih:{hash}&dn=x&tr={own}")), to.path().into());
    spec.public_trackers = vec![public.clone()];
    spec.seed_time = once();
    let mut run = e.start(spec);
    let events = until(&mut run, |e| matches!(e, Event::Done { .. })).await;
    assert_eq!(events[0], Event::Resolving);
    let m = metadata(&events);
    assert_eq!((m.name.as_str(), m.info_hash), ("f.bin", hash.clone()));
    let text = String::from_utf8_lossy(&m.torrent).into_owned();
    assert!(text.contains(&own) && !text.contains(&public));
    assert!(std::fs::read(to.path().join("f.bin")).unwrap() == d);
    // Asked for the details as someone who needs them, not as a seeder.
    assert_ne!(asked.lock().unwrap()[0]["left"], "0");
    // Good for the next start.
    assert_eq!(librqbit::torrent_from_bytes(&m.torrent).unwrap().info_hash.as_string(), hash);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_private_torrent_uses_its_own_trackers_one_at_a_time() {
    let (from, to, state) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    std::fs::write(from.path().join("f.bin"), data(4 * MIB, 7)).unwrap();
    let plain = torrent(&from.path().join("f.bin"), true, &[]).await;
    let s = seed(from.path(), &plain).await;
    let (second, asked) = tracker(vec![s.addr]).await;
    let (third, never) = tracker(vec![s.addr]).await;
    let (public, never_public) = tracker(vec![s.addr]).await;
    // The first is down: nobody listens on port 1.
    let t = torrent(&from.path().join("f.bin"), true, &["http://127.0.0.1:1/announce", &second, &third]).await;

    let e = engine(Some(state.path())).await;
    e.set_limits(None, Some(MIB as u64));
    let mut spec = Spec::new(Source::File(t), to.path().into());
    spec.public_trackers = vec![public];
    let mut run = e.start(spec.clone());
    let events = until(&mut run, |e| matches!(e, Event::Progress(p) if p.bytes > MIB as u64)).await;
    assert!(metadata(&events).private);
    run.stop();
    end(&mut run).await;

    // The rest, with nothing reported twice.
    e.set_limits(None, None);
    spec.resume = true;
    let mut run = e.start(spec);
    until(&mut run, |e| matches!(e, Event::Progress(p) if p.state == State::Seeding)).await;
    tokio::time::sleep(Duration::from_millis(2500)).await;
    run.stop();
    end(&mut run).await;
    tokio::time::sleep(Duration::from_millis(500)).await;

    let asked = asked.lock().unwrap().clone();
    let events: Vec<_> = asked.iter().map(|a| a["event"].as_str()).collect();
    assert_eq!(events, ["started", "stopped", "started", "completed", "stopped"]);
    let n = |i: usize, k: &str| asked[i][k].parse::<usize>().unwrap();
    assert_eq!((n(0, "downloaded"), n(0, "left")), (0, 4 * MIB));
    // "stopped" carries the numbers of the run that ended, at most a second old.
    let left = n(2, "left");
    assert!(left > 0 && left < 4 * MIB, "{left}");
    assert_eq!(n(2, "downloaded"), 0, "what was on disk is not a new download");
    assert_eq!((n(3, "downloaded"), n(3, "left")), (left, 0));
    assert_eq!((n(4, "downloaded"), n(4, "left")), (left, 0));
    assert!(never.lock().unwrap().is_empty(), "two trackers at once");
    assert!(never_public.lock().unwrap().is_empty(), "a private torrent was shown to a public tracker");
}

#[tokio::test(flavor = "multi_thread")]
async fn seeding_ends_at_the_ratio() {
    let (from, to) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    std::fs::write(from.path().join("f.bin"), data(2 * MIB, 7)).unwrap();
    let t = torrent(&from.path().join("f.bin"), false, &[]).await;
    let a = engine(None).await;
    let mut spec = Spec::new(Source::File(t.clone()), from.path().into());
    spec.resume = true;
    // Half was uploaded before, so half of the size is enough.
    spec.uploaded = MIB as u64;
    spec.seed_ratio = Some(1.0);
    let mut seeder = a.start(spec);
    until(&mut seeder, |e| matches!(e, Event::Progress(p) if p.state == State::Seeding)).await;
    let b = engine(None).await;
    let mut spec = Spec::new(Source::File(t), to.path().into());
    spec.peers = vec![SocketAddr::from(([127, 0, 0, 1], a.port().unwrap()))];
    let _downloader = b.start(spec);
    match end(&mut seeder).await {
        Event::Done { uploaded } => assert!(uploaded >= 2 * MIB as u64, "{uploaded}"),
        e => panic!("{e:?}"),
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn what_cannot_work_says_why() {
    let (from, to) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    std::fs::write(from.path().join("f.bin"), data(MIB, 7)).unwrap();
    let t = torrent(&from.path().join("f.bin"), false, &[]).await;
    let e = engine(None).await;
    let run = |spec: Spec| {
        let e = e.clone();
        async move {
            match end(&mut e.start(spec)).await {
                Event::Failed { kind, .. } => kind,
                e => panic!("{e:?}"),
            }
        }
    };
    let file = |b: &[u8]| Spec::new(Source::File(b.to_vec()), to.path().into());
    assert_eq!(run(file(b"<html>")).await, FailureKind::BadTorrent);
    let link = |l: &str| Spec::new(Source::Magnet(l.into()), to.path().into());
    assert_eq!(run(link("magnet:?dn=x")).await, FailureKind::BadTorrent);
    let hash = "08ada5a7a6183aae1e09d831df6748d566095a10";
    assert_eq!(run(link(&format!("magnet:?xt=urn:btih:{hash}"))).await, FailureKind::NoSources);
    let mut none = file(&t);
    none.files = Some(vec![2]);
    assert_eq!(run(none).await, FailureKind::BadTorrent);

    // Someone else's file stays as it is.
    std::fs::write(to.path().join("f.bin"), "mine").unwrap();
    assert_eq!(run(file(&t)).await, FailureKind::FileExists);
    assert_eq!(std::fs::read(to.path().join("f.bin")).unwrap(), b"mine");
    std::fs::remove_file(to.path().join("f.bin")).unwrap();

    // The same torrent twice: the first keeps running.
    let mut first = e.start(file(&t));
    until(&mut first, |e| matches!(e, Event::Progress(_))).await;
    let mut again = file(&t);
    again.resume = true;
    assert_eq!(run(again).await, FailureKind::Duplicate);
    until(&mut first, |e| matches!(e, Event::Progress(p) if p.state == State::Downloading)).await;

    // Closing ends everything, a link that is still being looked up too.
    let mut waiting = link(&format!("magnet:?xt=urn:btih:{hash}"));
    waiting.peers = vec!["127.0.0.1:1".parse().unwrap()];
    let mut waiting = e.start(waiting);
    until(&mut waiting, |e| *e == Event::Resolving).await;
    e.close().await;
    assert!(matches!(end(&mut first).await, Event::Stopped { .. }));
    assert!(matches!(end(&mut waiting).await, Event::Stopped { .. }));
}

#[tokio::test(flavor = "multi_thread")]
async fn a_folder_that_cannot_be_written_is_a_disk_problem() {
    let from = tempfile::tempdir().unwrap();
    std::fs::write(from.path().join("f.bin"), data(MIB, 7)).unwrap();
    let t = torrent(&from.path().join("f.bin"), false, &[]).await;
    let e = engine(None).await;
    // A file where the folder should be.
    let spec = Spec::new(Source::File(t), from.path().join("f.bin"));
    match end(&mut e.start(spec)).await {
        Event::Failed { kind, .. } => assert_eq!(kind, FailureKind::Disk),
        e => panic!("{e:?}"),
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_taken_port_means_the_next_one() {
    let taken = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let at = taken.local_addr().unwrap();
    let e = Torrents::open(Options { listen: Some(at), ..Default::default() }).await.unwrap();
    let port = e.port().expect("a port");
    assert!(port > at.port() && port <= at.port().saturating_add(9), "{port}");
    e.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_resume_trusts_the_saved_record_unless_told_to_verify() {
    let (from, state) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    std::fs::write(from.path().join("f.bin"), data(4 * MIB, 7)).unwrap();
    let t = torrent(&from.path().join("f.bin"), false, &[]).await;
    let e = engine(Some(state.path())).await;
    let mut spec = Spec::new(Source::File(t.clone()), from.path().into());
    spec.resume = true;
    let bytes = |spec: Spec| {
        let e = e.clone();
        async move {
            let mut run = e.start(spec);
            let live = |e: &Event| matches!(e, Event::Progress(p) if p.state != State::Checking);
            let bytes = last_progress(&until(&mut run, live).await).bytes;
            run.stop();
            end(&mut run).await;
            bytes
        }
    };
    let all = 4 * MIB as u64;
    assert_eq!(bytes(spec.clone()).await, all);
    // A record that says "nothing here" shows whether it is read at all.
    let hash = librqbit::torrent_from_bytes(&t).unwrap().info_hash.as_string();
    let record = state.path().join(format!("{hash}.pieces.json"));
    let text = std::fs::read_to_string(&record).unwrap();
    let empty = text.replace("ff", "00");
    assert_ne!(text, empty);
    std::fs::write(&record, &empty).unwrap();
    assert_eq!(bytes(spec.clone()).await, 0);
    spec.verify = true;
    assert_eq!(bytes(spec).await, all);
}
