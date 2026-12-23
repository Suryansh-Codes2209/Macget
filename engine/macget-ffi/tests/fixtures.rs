//! Golden wire messages, shared with the Swift side (which decodes the same
//! files). Regenerate with `UPDATE_FIXTURES=1 cargo test -p macget-ffi --test fixtures`
//! and review the diff: a change here is a protocol change.

use macget_core::session::{CapReason, Credential, Event, FailureKind, LimitedBy, LinkProgress, LinkRef, LinkStatus, Login, PieceState, Probed, Progress, Proxy, ProxyKind, Resume, Route, Stats};
use macget_ffi::wire::{command_from_json, event_to_json, spec_from_json, WireCommand};
use serde_json::Value;

fn piece(id: u64, start: u64, end: u64, written: u64, active: bool) -> PieceState {
    PieceState { id, start, end, written, active }
}

fn events() -> Vec<Event> {
    vec![
        Event::Probed(Probed {
            total: Some(1000),
            ranges: true,
            etag: Some("\"abc\"".into()),
            last_modified: Some("Mon, 07 Dec 2026 00:00:00 GMT".into()),
            content_disposition: Some("attachment; filename=\"f.bin\"".into()),
            content_type: Some("application/octet-stream".into()),
            protocol: "h2",
        }),
        Event::RouteNeeded { origin: "https://cdn.example.com:443".into() },
        Event::Progress(Progress {
            bytes: 600,
            total: Some(1000),
            pieces: vec![piece(1, 0, 499, 500, false), piece(2, 500, 999, 100, true)],
            workers: 1,
            cap: 4,
            limited_by: LimitedBy::LearnedHostCap,
            protocol: "http/1.1",
            links: vec![
                LinkProgress { id: "en0".into(), bytes: 500, connections: 1, status: LinkStatus::Active },
                LinkProgress { id: "en7".into(), bytes: 100, connections: 0, status: LinkStatus::Rejected },
            ],
        }),
        Event::Progress(Progress {
            bytes: 700,
            total: None,
            pieces: vec![],
            workers: 1,
            cap: 1,
            limited_by: LimitedBy::UserSetting,
            protocol: "h2",
            links: vec![],
        }),
        Event::CapLearned { cap: 2, reason: CapReason::Throttled },
        Event::Stalled,
        Event::Done {
            bytes: 1000,
            stats: Stats {
                supports_range: true,
                pieces_planned: 2,
                pieces_final: 3,
                splits: 1,
                retries: 0,
                final_workers: 4,
                link_bytes: vec![("default".into(), 1000)],
                bonded: false,
                protocol: "h2",
                throttled: 0,
            },
        },
        Event::Stopped { pieces: vec![piece(1, 0, 999, 10, false)] },
        Event::Failed { kind: FailureKind::ValidatorChanged, message: "the file changed".into(), http_status: Some(200), proxy: None, pieces: vec![] },
        Event::Failed {
            kind: FailureKind::AuthRequired,
            message: "the proxy asks for a password".into(),
            http_status: Some(407),
            proxy: Some(("proxy.local".into(), 8080)),
            pieces: vec![],
        },
    ]
}

fn check(name: &str, lines: Vec<Value>) {
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("fixtures").join(name);
    let text: String = lines.iter().map(|v| format!("{v}\n")).collect();
    if std::env::var_os("UPDATE_FIXTURES").is_some() {
        std::fs::write(&path, &text).unwrap();
    }
    let want = std::fs::read_to_string(&path).unwrap_or_else(|_| panic!("{} missing: run with UPDATE_FIXTURES=1", path.display()));
    assert_eq!(text, want, "{name} changed: this is a protocol change");
}

#[test]
fn events_match_the_fixture() {
    check("events.jsonl", events().iter().map(event_to_json).collect());
}

#[test]
fn commands_and_specs_in_the_fixture_parse() {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("fixtures");
    let cmds: Vec<WireCommand> = std::fs::read_to_string(dir.join("commands.jsonl"))
        .unwrap()
        .lines()
        .map(|l| command_from_json(&serde_json::from_str(l).unwrap()).unwrap())
        .collect();
    assert_eq!(
        cmds,
        vec![
            WireCommand::Begin { partial_path: "/tmp/.f.bin.macget-partial".into(), initial_cap: None, resume: None },
            WireCommand::Begin {
                partial_path: "/tmp/.f.bin.macget-partial".into(),
                initial_cap: Some(4),
                resume: Some(Resume { pieces: vec![piece(1, 0, 499, 500, false), piece(2, 500, 999, 0, false)], etag: Some("\"abc\"".into()), last_modified: None }),
            },
            WireCommand::SetConnections(8),
            WireCommand::SetLinks(vec![LinkRef { id: "en0".into(), default: true }, LinkRef { id: "en7".into(), default: false }]),
            WireCommand::SetRoute {
                origin: "https://cdn.example.com:443".into(),
                proxies: vec![Some(Proxy { kind: ProxyKind::Http, host: "proxy.local".into(), port: 8080, login: None }), None],
            },
            WireCommand::SetRoute { origin: "https://cdn.example.com:443".into(), proxies: vec![] },
            WireCommand::Cancel,
        ]
    );
    for l in std::fs::read_to_string(dir.join("specs.jsonl")).unwrap().lines() {
        spec_from_json(&serde_json::from_str(l).unwrap()).unwrap_or_else(|e| panic!("{l}: {e}"));
    }
    let specs = std::fs::read_to_string(dir.join("specs.jsonl")).unwrap();
    let route = |line: usize| spec_from_json(&serde_json::from_str(specs.lines().nth(line).unwrap()).unwrap()).unwrap().route;
    let proxy = |kind, port| Some(Proxy { kind, host: "proxy.local".into(), port, login: None });
    assert_eq!(route(2), Route { proxies: vec![proxy(ProxyKind::Http, 8080), proxy(ProxyKind::Socks5, 1080), None], per_origin: true });
    assert_eq!(route(3), Route { proxies: vec![proxy(ProxyKind::Socks5, 1080)], per_origin: false });
    let login = Some(Login::new(Credential { user: "u".into(), password: "p".into() }));
    let signed = |kind, port| Some(Proxy { kind, host: "proxy.local".into(), port, login: login.clone() });
    assert_eq!(route(4), Route { proxies: vec![signed(ProxyKind::Http, 8080), signed(ProxyKind::Socks5, 1080)], per_origin: false });
}

#[test]
fn malformed_commands_are_errors() {
    for bad in [r#"{}"#, r#"{"type":"begin"}"#, r#"{"type":"fly"}"#, r#"{"type":"set_route","origin":"https://a:1"}"#, r#"{"type":"set_connections","n":-1}"#, r#"[]"#] {
        assert!(command_from_json(&serde_json::from_str(bad).unwrap()).is_err(), "{bad}");
    }
    for bad in [r#"{}"#, r#"{"url":1}"#, r#"{"url":"x","http":"3"}"#, r#"{"url":"x","headers":[["a"]]}"#, r#"{"url":"x","proxies":[{"host":"p"}]}"#, r#"{"url":"x","proxies":[{"host":"p","port":70000}]}"#, r#"{"url":"x","proxies":[{"host":"p","port":1,"kind":"socks4"}]}"#, r#"{"url":"x","proxies":[{"host":"p","port":1,"credential":{"password":"p"}}]}"#] {
        assert!(spec_from_json(&serde_json::from_str(bad).unwrap()).is_err(), "{bad}");
    }
}
