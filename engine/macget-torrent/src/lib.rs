//! BitTorrent downloads, on librqbit (our copy: `engine/vendor/README.md`).
//!
//! One [`Torrents`] for the process holds the ports, the DHT and the speed
//! limits. [`Torrents::start`] runs one torrent and reports through events.
//! There is no pause: MacGet's queue is the only record of its torrents, so a
//! pause stops the torrent and a resume starts it again, carrying on from the
//! data on disk (`saved.rs` spares it reading all of that again).

mod run;
mod saved;

use std::{
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr},
    num::NonZeroU32,
    path::PathBuf,
    sync::{atomic::AtomicBool, atomic::Ordering, Arc},
    time::Duration,
};

pub use librqbit;
use librqbit::{
    dht::DhtPersistenceConfig, DhtSessionConfig, EncryptionMode, ListenerMode, ListenerOptions,
    Session, SessionOptions,
};
pub use run::{Command, Event, FailureKind, File, Metadata, Progress, Source, Spec, State, Torrent};
use tokio::sync::watch;

/// What the torrents share.
#[derive(Default, Clone, Debug, PartialEq)]
pub struct Options {
    /// Refuse peers that don't encrypt. Off: accept both, and try again with
    /// encryption when a peer hangs up on a plain connection.
    pub require_encryption: bool,
    /// Where to accept peers. When the port is taken, one of the next nine; when
    /// all are, none. Port 0: any. `None`: only connect out.
    pub listen: Option<SocketAddr>,
    /// Find peers without a tracker (never for private torrents).
    pub dht: bool,
    /// Where to keep the DHT's contacts, and what stopped torrents have on disk.
    pub folder: Option<PathBuf>,
    pub upload_limit: Option<u64>,
    pub download_limit: Option<u64>,
}

pub struct Torrents {
    pub(crate) session: Arc<Session>,
    pub(crate) options: Options,
    closing: AtomicBool,
    /// Running torrents: each task holds a receiver until it is done.
    pub(crate) close: watch::Sender<bool>,
}

/// Trackers over https use the same TLS library as the download engine.
/// Needed once before any session opens; `open` does it.
pub fn install_tls() {
    // An error only says that someone already chose one.
    let _ = rustls::crypto::ring::default_provider().install_default();
}

/// The first of ten ports that nothing on this Mac holds, for TCP (peers) and UDP (DHT).
fn free_port(at: SocketAddr) -> Option<SocketAddr> {
    if at.port() == 0 {
        return Some(at);
    }
    let free = |ip: IpAddr, port| {
        std::net::TcpListener::bind((ip, port)).is_ok()
            && std::net::UdpSocket::bind((ip, port)).is_ok()
    };
    (at.port()..=at.port().saturating_add(9))
        // Someone else's IPv4-only listener doesn't stop us binding IPv6, but it gets the calls.
        .find(|p| {
            free(at.ip(), *p)
                && (at.ip() != Ipv6Addr::UNSPECIFIED || free(Ipv4Addr::UNSPECIFIED.into(), *p))
        })
        .map(|p| SocketAddr::new(at.ip(), p))
}

impl Torrents {
    pub async fn open(options: Options) -> anyhow::Result<Arc<Self>> {
        install_tls();
        let listen = options.listen.and_then(free_port);
        let dht_file = options.folder.as_ref().map(|f| f.join("dht.json"));
        let session = Session::new_with_opts(
            // Every torrent brings its own folder.
            std::env::temp_dir(),
            SessionOptions {
                encryption: if options.require_encryption {
                    EncryptionMode::Require
                } else {
                    EncryptionMode::Allow
                },
                listen: listen.map(|listen_addr| ListenerOptions {
                    mode: ListenerMode::TcpOnly,
                    listen_addr,
                    ..Default::default()
                }),
                dht: options.dht.then(|| DhtSessionConfig {
                    port: listen.map(|l| l.port()).filter(|p| *p != 0),
                    persistence: dht_file.map(|f| DhtPersistenceConfig {
                        config_filename: Some(f),
                        dump_interval: None,
                    }),
                    bootstrap_addrs: None,
                }),
                persistence: None,
                // Multicast on the local network: macOS would ask the user about it.
                disable_local_service_discovery: true,
                ..Default::default()
            },
        )
        .await?;
        let t = Arc::new(Self {
            session,
            closing: AtomicBool::new(false),
            close: watch::channel(false).0,
            options,
        });
        t.set_limits(t.options.upload_limit, t.options.download_limit);
        Ok(t)
    }

    /// For tests that need the library itself.
    #[doc(hidden)]
    pub fn session(&self) -> Arc<Session> {
        self.session.clone()
    }

    /// The port peers can reach us on.
    pub fn port(&self) -> Option<u16> {
        self.session.listen_addr().map(|a| a.port())
    }

    /// Bytes per second for all torrents together; `None` or 0: no limit.
    pub fn set_limits(&self, upload: Option<u64>, download: Option<u64>) {
        // Data moves in blocks of 16 KiB. librqbit drops a peer when a block is
        // more than one second's worth.
        let limit = |l: Option<u64>| {
            l.filter(|l| *l > 0).and_then(|l| {
                NonZeroU32::new(u32::try_from(l).unwrap_or(u32::MAX).max(16 * 1024))
            })
        };
        self.session.ratelimits.set_upload_bps(limit(upload));
        self.session.ratelimits.set_download_bps(limit(download));
    }

    /// Runs a torrent. Everything that goes wrong arrives as `Event::Failed`.
    pub fn start(self: &Arc<Self>, spec: Spec) -> Torrent {
        run::start(self.clone(), spec)
    }

    /// Stops all torrents, waits until their data is safe, and gives up the ports.
    pub async fn close(&self) {
        if self.closing.swap(true, Ordering::SeqCst) {
            return;
        }
        self.close.send_replace(true);
        // Ends when every torrent has dropped its receiver.
        let _ = tokio::time::timeout(Duration::from_secs(10), self.close.closed()).await;
        self.session.stop().await;
    }
}
