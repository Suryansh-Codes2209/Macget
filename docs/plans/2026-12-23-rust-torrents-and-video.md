# Torrents and video on Rust

Date: 2026-12-23. Status: torrents are done (T1 to T5); video is next.

## Decisions

- **Torrents:** librqbit 9.1.0 (Apache-2.0) replaces aria2, inside our Rust library. No Homebrew install, no separate process.
- **Video:** yt-dlp stays for finding a page's streams. The Rust engine downloads them, and ffmpeg joins them. No Rust library replaces yt-dlp: `yt-dlp` (GPL-3.0, MacGet is MIT) and `youtube_dl` run the same program, `rusty_ytdl` and `rustypipe` only do YouTube and have had no release since April 2025 or earlier. YouTube changes too often for a small project to keep up.

## What was tried

| Test | Result |
|---|---|
| 1 GiB from a local seeder | 3.4 s, checksum right |
| `kill -9` mid-download, then resume | Existing data re-checked in 0.8 s, finished, checksum right |
| Debian torrent, real network, no incoming connections | About 10 MB/s, 80 peers (stopped after 40 s, not completed) |
| Same torrent as a magnet link, DHT only | Details found in under 3 s |
| Seeder that only accepts encrypted connections | librqbit as published gets nothing; aria2 downloads it. **With our change it works**, in both directions with aria2 |
| Debian torrent, encrypted peers only | Same speed once running (about 10 MB/s), but up to 15 s slower to start |
| YouTube 1080p stream (282 MB, open licence), our engine | Same file as yt-dlp's, 24 s; yt-dlp took about the same without its look-up |
| yt-dlp 2026.06.09, the bundled version | **HTTP 403 on 3 of 3 YouTube videos**; 2026.12.12 works on all 3 |
| A download aria2 left half done (killed, preallocated files, 3 files) | 62 of 70 MB found by re-checking, the rest downloaded, all files right |
| Debian magnet through `macget-torrent`, 20 s, stop, resume | Details in 4 s, about 10 MB/s, stopped in 0.1 s, carried on at 125 MB at once |
| The same through the app's queue (`DownloadEngine`), 20 s, pause, resume | 101 MB, carried on, 134 MB after 8 s more |

There is no fair speed comparison with aria2 yet: it found no peers in the bare test set-up.

## What librqbit lacks

| Gap | Plan |
|---|---|
| Encrypted connections (upstream issue 617, open). MacGet has a setting to require them, and aria2 reaches encrypted-only peers even with it off | **Done** in our copy, `engine/vendor/librqbit` (see `engine/vendor/README.md`). Could be offered upstream |
| Seeding limits (ratio, time) | **Done:** the engine watches the upload count and stops the torrent |
| Private torrents use only their first tracker, even if it is down | **Done** in our copy: the others in turn. Never several at once: private trackers forbid it |
| Resumed data was reported to trackers as downloaded again, which counts against people on private trackers | **Fixed** in our copy |
| Session-wide trackers are added to a private torrent that has one tracker | **Fixed** in our copy, and MacGet sets none. Add public ones per torrent, only once it is known not to be private |
| Torrents over several links at once (one interface per session) | **Dropped** (`bondTorrents`). It was off by default and never verified on hardware |
| Web seeds | Not supported. Accept for now |
| NAT-PMP port mapping (it has UPnP only) | **Done:** `PortMapper` maps the port the engine listens on |

## Rules that carry over

- MacGet owns the queue: no librqbit session persistence.
- A magnet's details are not a finished download.
- Paused and failed torrents hold no slot; seeding ones don't count against the limit.
- Torrents stay off until the user turns them on and accepts the notice about uploading.

## Pull requests

1. **T1** `macget-torrent` crate: add, progress, pause, resume, remove, limits. Tests against a local seeder, no live network.
2. **T2** Messages through `macget-ffi`, with fixtures.
3. **T3** Encrypted connections (done first, with the start of the crate); fallback trackers for private torrents.
4. **T4 and T5**, together: `TorrentJob` runs on it. Existing aria2 downloads carry on by re-checking their data (tested, works). aria2 is gone: daemon, RPC, Homebrew installer, `nettop` attribution, bonding for torrents.
5. **V1** yt-dlp keeps itself up to date (official release, checksum verified, in Application Support, where `MediaToolLocator` already looks first). A bundled copy goes stale within months.
6. **V2** Plain https streams download through the Rust engine: real resume, speed limit, combined links. Addresses expire, so a resume asks yt-dlp again. Streams in fragments (HLS, DASH) stay with yt-dlp.

## To measure

- App size: torrents add 6.4 MB to a small program linking the library (stripped, arm64). The app itself is not measured.
- Build: our copy avoids `aws-lc-sys` (C code). Check that a clean Mac and CI can build the rest.
- Licences of all new dependencies.
- Speed against aria2 on the same real torrent.
