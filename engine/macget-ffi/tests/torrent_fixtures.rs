//! Golden messages for torrents; see `fixtures.rs`.

use std::time::Duration;

use macget_ffi::torrent_wire::{command_from_json, event_to_json, options_from_json, spec_from_json};
use macget_torrent::{Command, Event, FailureKind, File, Metadata, Options, Progress, Source, Spec, State};
use serde_json::Value;

fn path(name: &str) -> std::path::PathBuf {
    std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("fixtures").join(name)
}

fn lines(name: &str) -> Vec<Value> {
    std::fs::read_to_string(path(name)).unwrap().lines().map(|l| serde_json::from_str(l).unwrap()).collect()
}

#[test]
fn events_match_the_fixture() {
    let progress = |state| {
        Event::Progress(Progress { state, bytes: 600, total: 1000, uploaded: 50, download_speed: 100, upload_speed: 20, peers: 5, seeders: 3 })
    };
    let failed = |kind| Event::Failed { kind, message: "why".into() };
    let events = [
        Event::Resolving,
        Event::Metadata(Metadata {
            name: "set".into(),
            info_hash: "08ada5a7a6183aae1e09d831df6748d566095a10".into(),
            total: 1000,
            private: true,
            files: vec![
                File { index: 1, path: "/tmp/downloads/set/a.bin".into(), length: 400, selected: true },
                File { index: 3, path: "/tmp/downloads/set/sub/b.bin".into(), length: 600, selected: false },
            ],
            torrent: b"de".to_vec(),
        }),
        progress(State::Checking),
        progress(State::Downloading),
        progress(State::Seeding),
        Event::Done { uploaded: 1000 },
        Event::Stopped { uploaded: 50 },
        failed(FailureKind::BadTorrent),
        failed(FailureKind::NoSources),
        failed(FailureKind::Duplicate),
        failed(FailureKind::FileExists),
        failed(FailureKind::Disk),
        failed(FailureKind::Internal),
    ];
    let text: String = events.iter().map(|e| format!("{}\n", event_to_json(e))).collect();
    if std::env::var_os("UPDATE_FIXTURES").is_some() {
        std::fs::write(path("torrent_events.jsonl"), &text).unwrap();
    }
    let want = std::fs::read_to_string(path("torrent_events.jsonl")).expect("run with UPDATE_FIXTURES=1");
    assert_eq!(text, want, "this is a protocol change");
}

#[test]
fn what_the_app_sends_parses() {
    let specs: Vec<Spec> = lines("torrent_specs.jsonl").iter().map(|v| spec_from_json(v).unwrap()).collect();
    let mut magnet = Spec::new(
        Source::Magnet("magnet:?xt=urn:btih:08ada5a7a6183aae1e09d831df6748d566095a10".into()),
        "/tmp/downloads".into(),
    );
    magnet.public_trackers = vec!["udp://tracker.example.com:1337/announce".into()];
    let file = Spec {
        files: Some(vec![1, 3]),
        resume: true,
        verify: true,
        max_peers: Some(200),
        seed_ratio: Some(1.5),
        seed_time: Some(Duration::from_secs(3600)),
        uploaded: 1000,
        peers: vec!["127.0.0.1:6881".parse().unwrap()],
        ..Spec::new(Source::File(b"de".to_vec()), "/tmp/downloads".into())
    };
    assert_eq!(specs, [magnet, file]);

    let options: Vec<Options> = lines("torrent_options.jsonl").iter().map(|v| options_from_json(v).unwrap()).collect();
    let all = Options {
        require_encryption: true,
        listen: Some("[::]:6881".parse().unwrap()),
        dht: true,
        folder: Some("/tmp/state".into()),
        upload_limit: Some(1_000_000),
        download_limit: Some(2_000_000),
    };
    assert_eq!(options, [Options::default(), all]);

    let commands: Vec<Command> = lines("torrent_commands.jsonl").iter().map(|v| command_from_json(v).unwrap()).collect();
    assert_eq!(commands, [Command::SetFiles(vec![1, 3]), Command::Stop]);
}

#[test]
fn malformed_messages_are_errors() {
    let json = |s: &str| serde_json::from_str::<Value>(s).unwrap();
    for bad in [
        r#"{"folder":"/tmp"}"#,
        r#"{"magnet":"m"}"#,
        r#"{"magnet":"m","torrent":"ZGU=","folder":"/tmp"}"#,
        r#"{"torrent":"%","folder":"/tmp"}"#,
        r#"{"magnet":"m","folder":"/tmp","files":[0]}"#,
        r#"{"magnet":"m","folder":"/tmp","seed_ratio":-1}"#,
        r#"{"magnet":"m","folder":"/tmp","seed_minutes":1e300}"#,
        r#"{"magnet":"m","folder":"/tmp","peers":["example.com"]}"#,
    ] {
        assert!(spec_from_json(&json(bad)).is_err(), "{bad}");
    }
    for bad in [r#"{"type":"set_files"}"#, r#"{"type":"begin"}"#, r#"{}"#] {
        assert!(command_from_json(&json(bad)).is_err(), "{bad}");
    }
    assert!(options_from_json(&json(r#"{"port":70000}"#)).is_err());
}
