//! BitTorrent downloads, on librqbit (our copy: `engine/vendor/README.md`).

use std::{path::PathBuf, sync::Arc};

pub use librqbit;
use librqbit::{EncryptionMode, ListenerOptions, Session, SessionOptions};

/// What a session needs to start.
#[derive(Default)]
pub struct Options {
    /// Refuse peers that don't encrypt. Off: accept both, and try again with
    /// encryption when a peer hangs up on a plain connection.
    pub require_encryption: bool,
    /// Where to accept peers. `None`: only connect out.
    pub listen: Option<ListenerOptions>,
}

/// Trackers over https use the same TLS library as the download engine.
/// Needed once before any session opens; `open` does it.
pub fn install_tls() {
    // An error only says that someone already chose one.
    let _ = rustls::crypto::ring::default_provider().install_default();
}

/// Opens a session. MacGet's queue is the only record of its torrents, so the
/// session saves nothing. It has no trackers of its own: public ones are added
/// per torrent, never to a private one.
pub async fn open(folder: PathBuf, options: Options) -> anyhow::Result<Arc<Session>> {
    install_tls();
    Session::new_with_opts(
        folder,
        SessionOptions {
            encryption: if options.require_encryption {
                EncryptionMode::Require
            } else {
                EncryptionMode::Allow
            },
            listen: options.listen,
            dht: None,
            persistence: None,
            disable_local_service_discovery: true,
            ..Default::default()
        },
    )
    .await
}
