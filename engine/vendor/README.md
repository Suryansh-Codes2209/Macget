# Vendored crates

`librqbit` is the BitTorrent library from <https://github.com/ikatson/rqbit> (Apache-2.0,
see `librqbit/LICENSE`), version 9.1.0 from crates.io. The workspace's `[patch.crates-io]`
uses it in place of the published one. Its web UI, examples, test data and build script
are left out, so its own unit tests don't build here.

MacGet's changes (compare with the commit that imported it):

- `src/mse.rs` and `SessionOptions::encryption`: encrypted peer connections, which upstream
  doesn't have (<https://github.com/ikatson/rqbit/issues/617>).
- `make_peer_rx`: a private torrent with a single tracker no longer gets the session's
  own trackers.
- `rust-tls` leaves the choice of TLS provider to the app, so only `ring` is built,
  and takes SHA-1 from macOS instead of `aws-lc`, a large C library.

To update: import the new version unchanged in one commit, then reapply these.
`macget-torrent`'s tests cover them.
