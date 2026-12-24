# Vendored crates

`librqbit` is the BitTorrent library from <https://github.com/ikatson/rqbit> (Apache-2.0,
see `librqbit/LICENSE`), and `librqbit-tracker-comms` the part of it that talks to trackers,
both version 9.1.0 from crates.io. The workspace's `[patch.crates-io]` uses them in place of
the published ones. The library's web UI, examples, test data and build script
are left out, so its own unit tests don't build here.

MacGet's changes (compare with the commit that imported it):

- `src/mse.rs` and `SessionOptions::encryption`: encrypted peer connections, which upstream
  doesn't have (<https://github.com/ikatson/rqbit/issues/617>).
- `make_peer_rx`: a private torrent with a single tracker no longer gets the session's
  own trackers.
- Private torrents (`TrackerComms::start_in_turn`): their trackers in the torrent's own order,
  one at a time, the next only when one fails. Upstream uses one, picked by hash order. They are
  also told when the download completes and when it stops.
- Trackers get as `downloaded` what this run received, not what was on disk already, and a
  magnet whose size isn't known no longer reports 0 bytes left, which makes it look like a seeder.
- `AddTorrentOptions::have_pieces` and `ManagedTorrent::have_pieces`: a resume without reading
  all the data again, without upstream's session file.
- `rust-tls` leaves the choice of TLS provider to the app, so only `ring` is built,
  and takes SHA-1 from macOS instead of `aws-lc`, a large C library.

To update: import the new version unchanged in one commit, then reapply these.
`macget-torrent`'s tests cover them.
