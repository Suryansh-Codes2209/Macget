//! Encrypted peer connections, between two sessions on this Mac.

use std::{net::SocketAddr, path::Path, sync::Arc, time::Duration};

use librqbit::{
    create_torrent, AddTorrent, AddTorrentOptions, CreateTorrentOptions, EncryptionMode,
    ListenerMode, ListenerOptions, ManagedTorrent, Session, SessionOptions,
};
use macget_torrent::librqbit;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
};
use EncryptionMode::{Allow, Disabled, Require};

const SIZE: usize = 3 * 1024 * 1024 + 123;

async fn session(folder: &Path, encryption: EncryptionMode, listen: bool) -> Arc<Session> {
    let at: SocketAddr = "127.0.0.1:0".parse().unwrap();
    if encryption != Disabled {
        let options = macget_torrent::Options {
            require_encryption: encryption == Require,
            listen: listen.then_some(at),
            ..Default::default()
        };
        let t = macget_torrent::Torrents::open(options).await.unwrap();
        return t.session();
    }
    // What a client without encryption does. MacGet itself never asks for this.
    macget_torrent::install_tls();
    let plain = SessionOptions {
        listen: listen.then(|| ListenerOptions {
            mode: ListenerMode::TcpOnly,
            listen_addr: at,
            ..Default::default()
        }),
        dht: None,
        persistence: None,
        disable_local_service_discovery: true,
        ..Default::default()
    };
    Session::new_with_opts(folder.into(), plain).await.unwrap()
}

async fn add(
    s: &Arc<Session>,
    torrent: &[u8],
    folder: &Path,
    peer: Option<SocketAddr>,
) -> Arc<ManagedTorrent> {
    let options = AddTorrentOptions {
        overwrite: true,
        output_folder: Some(folder.to_str().unwrap().into()),
        initial_peers: peer.map(|p| vec![p]),
        ..Default::default()
    };
    s.add_torrent(AddTorrent::from_bytes(torrent.to_vec()), Some(options))
        .await
        .unwrap()
        .into_handle()
        .unwrap()
}

/// Passes everything on to `to`, and notes whether any of it was readable BitTorrent.
async fn relay(to: SocketAddr) -> (SocketAddr, Arc<std::sync::Mutex<Vec<Vec<u8>>>>) {
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap();
    let seen = Arc::new(std::sync::Mutex::new(Vec::new()));
    let log = seen.clone();
    tokio::spawn(async move {
        while let Ok((client, _)) = l.accept().await {
            let Ok(server) = TcpStream::connect(to).await else {
                return;
            };
            let ((cr, cw), (sr, sw)) = (client.into_split(), server.into_split());
            for (mut r, mut w) in [(cr, sw), (sr, cw)] {
                let log = log.clone();
                tokio::spawn(async move {
                    let (mut buf, mut all) = (vec![0; 16384], Vec::new());
                    while let Ok(n @ 1..) = r.read(&mut buf).await {
                        all.extend_from_slice(&buf[..n]);
                        if all.len() < 100_000 {
                            log.lock().unwrap().push(all.clone());
                        }
                        // A few bytes at a time at first: nothing may rely on whole messages.
                        for part in buf[..n].chunks(if all.len() < 3000 { 7 } else { 16384 }) {
                            if w.write_all(part).await.is_err() {
                                return;
                            }
                        }
                    }
                });
            }
        }
    });
    (addr, seen)
}

/// Downloads from a seeder. Returns whether it finished, and whether plain BitTorrent was seen.
async fn download(seeder: EncryptionMode, leecher: EncryptionMode, wait: Duration) -> (bool, bool) {
    let (from, to) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let data: Vec<u8> = (0..SIZE as u64)
        .map(|i| (i.wrapping_mul(0x9E37_79B9_7F4A_7C15) >> 56) as u8)
        .collect();
    std::fs::write(from.path().join("file.bin"), &data).unwrap();

    let a = session(from.path(), seeder, true).await;
    let torrent = create_torrent(
        &from.path().join("file.bin"),
        CreateTorrentOptions {
            piece_length: Some(65536),
            ..Default::default()
        },
        &librqbit::spawn_utils::BlockingSpawner::new(1),
    )
    .await
    .unwrap()
    .as_bytes()
    .unwrap();
    add(&a, &torrent, from.path(), None)
        .await
        .wait_until_completed()
        .await
        .unwrap();

    let (addr, seen) = relay(a.listen_addr().unwrap()).await;
    let b = session(to.path(), leecher, false).await;
    let t = add(&b, &torrent, to.path(), Some(addr)).await;
    let done = tokio::time::timeout(wait, t.wait_until_completed())
        .await
        .is_ok();
    if done {
        assert!(std::fs::read(to.path().join("file.bin")).unwrap() == data);
    }
    let seen = std::mem::take(&mut *seen.lock().unwrap());
    assert!(!seen.is_empty(), "the relay saw no connection");
    let needle = b"BitTorrent protocol";
    let plain = seen
        .iter()
        .any(|s| s.windows(needle.len()).any(|w| w == needle));
    b.stop().await;
    a.stop().await;
    (done, plain)
}

const LONG: Duration = Duration::from_secs(20);
const SHORT: Duration = Duration::from_secs(3);

#[tokio::test(flavor = "multi_thread")]
async fn required_on_both_sides_shows_nothing_readable() {
    assert_eq!(download(Require, Require, LONG).await, (true, false));
}

#[tokio::test(flavor = "multi_thread")]
async fn a_peer_that_requires_it_is_reached_on_the_second_try() {
    assert_eq!(download(Require, Allow, LONG).await, (true, true));
}

#[tokio::test(flavor = "multi_thread")]
async fn it_is_accepted_when_only_the_other_side_requires_it() {
    assert_eq!(download(Allow, Require, LONG).await, (true, false));
}

#[tokio::test(flavor = "multi_thread")]
async fn plain_peers_still_work_when_it_is_optional() {
    assert_eq!(download(Disabled, Allow, LONG).await, (true, true));
    assert_eq!(download(Allow, Disabled, LONG).await, (true, true));
}

#[tokio::test(flavor = "multi_thread")]
async fn plain_peers_are_refused_when_it_is_required() {
    let (a, b) = tokio::join!(
        download(Disabled, Require, SHORT),
        download(Require, Disabled, SHORT)
    );
    assert_eq!((a, b), ((false, false), (false, true)));
}
