//! The JSON the app and the engine exchange (plan §4.2). One object per
//! message; `type` names it, everything else is snake_case. The same
//! messages cross the C ABI and `macget-rs run --jsonl`.
//!
//! Inbound: a start spec, then commands. Outbound: events. Unknown fields
//! are ignored, so either side can add one without breaking the other.

use std::time::Duration;

use macget_core::net::HttpMode;
use macget_core::session::{CapReason, Credential, Event, FailureKind, Headers, LimitedBy, LinkRef, LinkStatus, Login, PieceState, Proxy, ProxyKind, Resume, Spec};
use serde_json::{json, Map, Value};

/// A command for a running session.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WireCommand {
    Begin { partial_path: String, initial_cap: Option<usize>, resume: Option<Resume> },
    SetConnections(usize),
    SetLinks(Vec<LinkRef>),
    SetRoute { origin: String, proxies: Vec<Option<Proxy>> },
    Cancel,
}

pub(crate) fn str_field(o: &Map<String, Value>, k: &str) -> Result<Option<String>, String> {
    match o.get(k) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(s.clone())),
        Some(_) => Err(format!("`{k}` must be a string")),
    }
}

pub(crate) fn u64_field(o: &Map<String, Value>, k: &str) -> Result<Option<u64>, String> {
    match o.get(k) {
        None | Some(Value::Null) => Ok(None),
        Some(v) => v.as_u64().map(Some).ok_or_else(|| format!("`{k}` must be a non-negative integer")),
    }
}

pub(crate) fn bool_field(o: &Map<String, Value>, k: &str) -> Result<bool, String> {
    match o.get(k) {
        None | Some(Value::Null) => Ok(false),
        Some(Value::Bool(b)) => Ok(*b),
        Some(_) => Err(format!("`{k}` must be true or false")),
    }
}

/// `[{id, default?}]`, preferred first.
fn links_from_json(v: &Value) -> Result<Vec<LinkRef>, String> {
    let link = |v: &Value| {
        let o = v.as_object().ok_or("a link must be an object")?;
        Ok(LinkRef { id: str_field(o, "id")?.ok_or("link `id` is required")?, default: bool_field(o, "default")? })
    };
    v.as_array().ok_or("`links` must be an array")?.iter().map(link).collect()
}

/// `[{kind: "direct"} | {kind?: "http"|"socks5", host, port, credential?: {user,
/// password}}]`, in the order to try them. `None` is a direct connection.
fn proxies_from_json(v: &Value) -> Result<Vec<Option<Proxy>>, String> {
    let proxy = |v: &Value| {
        let p = v.as_object().ok_or("a proxy must be an object")?;
        let kind = match str_field(p, "kind")?.as_deref() {
            Some("direct") => return Ok(None),
            None | Some("http") => ProxyKind::Http,
            Some("socks5") => ProxyKind::Socks5,
            Some(k) => return Err(format!("unknown proxy kind {k}")),
        };
        let port = u64_field(p, "port")?.and_then(|n| u16::try_from(n).ok()).filter(|n| *n > 0);
        Ok(Some(Proxy {
            kind,
            host: str_field(p, "host")?.filter(|h| !h.is_empty()).ok_or("proxy `host` is required")?,
            port: port.ok_or("proxy `port` must be 1 to 65535")?,
            login: credential_field(p)?.map(Login::new),
        }))
    };
    v.as_array().ok_or("`proxies` must be an array")?.iter().map(proxy).collect()
}

/// `credential?: {user, password}`.
fn credential_field(o: &Map<String, Value>) -> Result<Option<Credential>, String> {
    let Some(c) = o.get("credential").filter(|c| !c.is_null()) else { return Ok(None) };
    let c = c.as_object().ok_or("`credential` must be an object")?;
    Ok(Some(Credential {
        user: str_field(c, "user")?.ok_or("`credential.user` is required")?,
        password: str_field(c, "password")?.unwrap_or_default(),
    }))
}

fn ms_field(o: &Map<String, Value>, k: &str) -> Result<Option<Duration>, String> {
    Ok(u64_field(o, k)?.map(Duration::from_millis))
}

/// The start spec:
/// `{url, connections?, max_attempts?, user_agent?, headers?: [[name, value]],
///   credential?: {user, password}, links?: [{id, default?}],
///   proxies?: [{kind: "direct"} | {kind?: "http"|"socks5", host, port, credential?}], proxy_per_origin?: bool, http?: "auto"|"1.1",
///   stall_timeout_ms?, header_timeout_ms?, idle_timeout_ms?}`.
pub fn spec_from_json(v: &Value) -> Result<Spec, String> {
    let o = v.as_object().ok_or("the spec must be an object")?;
    let url = str_field(o, "url")?.ok_or("`url` is required")?;
    let mut s = Spec::new(url);
    if let Some(n) = u64_field(o, "connections")? {
        s.connections = n as usize;
    }
    if let Some(n) = u64_field(o, "max_attempts")? {
        s.max_attempts = n.clamp(1, 100) as u32;
    }
    if let Some(ua) = str_field(o, "user_agent")? {
        s.user_agent = ua;
    }
    if let Some(h) = o.get("headers").filter(|h| !h.is_null()) {
        let pairs = h.as_array().ok_or("`headers` must be an array of [name, value]")?;
        let mut list = Vec::new();
        for p in pairs {
            match p.as_array().map(|a| a.as_slice()) {
                Some([Value::String(n), Value::String(v)]) => list.push((n.clone(), v.clone())),
                _ => return Err("`headers` must be an array of [name, value]".into()),
            }
        }
        s.headers = Headers(list);
    }
    s.credential = credential_field(o)?;
    if let Some(l) = o.get("links").filter(|l| !l.is_null()) {
        s.links = links_from_json(l)?;
    }
    if let Some(p) = o.get("proxies").filter(|p| !p.is_null()) {
        s.route.proxies = proxies_from_json(p)?;
    }
    s.route.per_origin = bool_field(o, "proxy_per_origin")?;
    if let Some(h) = str_field(o, "http")? {
        s.http = match h.as_str() {
            "auto" => HttpMode::Auto,
            "1.1" => HttpMode::H1,
            other => return Err(format!("`http` must be \"auto\" or \"1.1\", not {other:?}")),
        };
    }
    if let Some(d) = ms_field(o, "stall_timeout_ms")? {
        s.stall_timeout = d;
    }
    if let Some(d) = ms_field(o, "header_timeout_ms")? {
        s.header_timeout = d;
    }
    if let Some(d) = ms_field(o, "idle_timeout_ms")? {
        s.idle_timeout = d;
    }
    Ok(s)
}

fn piece_from_json(v: &Value) -> Result<PieceState, String> {
    let o = v.as_object().ok_or("a piece must be an object")?;
    let get = |k: &str| u64_field(o, k)?.ok_or_else(|| format!("piece `{k}` is required"));
    Ok(PieceState { id: get("id")?, start: get("start")?, end: get("end")?, written: get("written")?, active: false })
}

/// `{type: "begin", partial_path, initial_cap?, resume?: {pieces, etag?, last_modified?}}`,
/// `{type: "set_connections", n}`, `{type: "set_links", links: [{id, default?}]}`,
/// `{type: "set_route", origin, proxies: [as in the spec]}` or `{type: "cancel"}`.
pub fn command_from_json(v: &Value) -> Result<WireCommand, String> {
    let o = v.as_object().ok_or("a command must be an object")?;
    match str_field(o, "type")?.as_deref() {
        Some("begin") => {
            let resume = match o.get("resume").filter(|r| !r.is_null()) {
                None => None,
                Some(r) => {
                    let r = r.as_object().ok_or("`resume` must be an object")?;
                    let pieces = r.get("pieces").and_then(Value::as_array).ok_or("`resume.pieces` is required")?;
                    Some(Resume {
                        pieces: pieces.iter().map(piece_from_json).collect::<Result<_, _>>()?,
                        etag: str_field(r, "etag")?,
                        last_modified: str_field(r, "last_modified")?,
                    })
                }
            };
            Ok(WireCommand::Begin {
                partial_path: str_field(o, "partial_path")?.ok_or("`partial_path` is required")?,
                initial_cap: u64_field(o, "initial_cap")?.map(|n| n as usize),
                resume,
            })
        }
        Some("set_connections") => Ok(WireCommand::SetConnections(u64_field(o, "n")?.ok_or("`n` is required")? as usize)),
        Some("set_links") => Ok(WireCommand::SetLinks(links_from_json(o.get("links").ok_or("`links` is required")?)?)),
        Some("set_route") => Ok(WireCommand::SetRoute {
            origin: str_field(o, "origin")?.ok_or("`origin` is required")?,
            proxies: proxies_from_json(o.get("proxies").ok_or("`proxies` is required")?)?,
        }),
        Some("cancel") => Ok(WireCommand::Cancel),
        Some(other) => Err(format!("unknown command {other:?}")),
        None => Err("`type` is required".into()),
    }
}

pub fn failure_kind_name(k: FailureKind) -> &'static str {
    match k {
        FailureKind::AuthRequired => "auth_required",
        FailureKind::HttpStatus => "http_status",
        FailureKind::WrongContentRange => "wrong_content_range",
        FailureKind::TlsCertificate => "tls_certificate",
        FailureKind::Truncated => "truncated",
        FailureKind::ValidatorChanged => "validator_changed",
        FailureKind::PartialMismatch => "partial_mismatch",
        FailureKind::BadUrl => "bad_url",
        FailureKind::Network => "network",
        FailureKind::Disk => "disk",
        FailureKind::AttemptsExhausted => "attempts_exhausted",
        FailureKind::Unsupported => "unsupported",
        FailureKind::Internal => "internal",
    }
}

fn limited_by_name(l: LimitedBy) -> &'static str {
    match l {
        LimitedBy::UserSetting => "user_setting",
        LimitedBy::LearnedHostCap => "learned_host_cap",
        LimitedBy::Demoted => "demoted",
        LimitedBy::Throttled => "throttled",
    }
}

fn pieces_json(p: &[PieceState]) -> Value {
    Value::Array(p.iter().map(|p| json!({"id": p.id, "start": p.start, "end": p.end, "written": p.written, "active": p.active})).collect())
}

/// One event as its wire object.
pub fn event_to_json(e: &Event) -> Value {
    match e {
        Event::Probed(p) => json!({
            "type": "probed", "total": p.total, "ranges": p.ranges, "etag": p.etag, "last_modified": p.last_modified,
            "content_disposition": p.content_disposition, "content_type": p.content_type, "protocol": p.protocol,
        }),
        Event::RouteNeeded { origin } => json!({"type": "route_needed", "origin": origin}),
        Event::Progress(p) => json!({
            "type": "progress", "bytes": p.bytes, "total": p.total, "pieces": pieces_json(&p.pieces), "workers": p.workers,
            "cap": p.cap, "limited_by": limited_by_name(p.limited_by), "protocol": p.protocol,
            "links": p.links.iter().map(|l| json!({
                "id": l.id, "bytes": l.bytes, "connections": l.connections,
                "status": match l.status { LinkStatus::Active => "active", LinkStatus::Rejected => "rejected", LinkStatus::Down => "down" },
            })).collect::<Vec<_>>(),
        }),
        Event::CapLearned { cap, reason } => json!({
            "type": "cap_learned", "cap": cap,
            "reason": match reason { CapReason::Demoted => "demoted", CapReason::Throttled => "throttled" },
        }),
        Event::Stalled => json!({"type": "stalled"}),
        Event::Done { bytes, stats } => json!({
            "type": "done", "bytes": bytes,
            "stats": {
                "supports_range": stats.supports_range, "pieces_planned": stats.pieces_planned, "pieces_final": stats.pieces_final,
                "splits": stats.splits, "retries": stats.retries, "final_workers": stats.final_workers, "bonded": stats.bonded,
                "protocol": stats.protocol, "throttled": stats.throttled,
                "link_bytes": stats.link_bytes.iter().map(|(l, b)| json!({"link": l, "bytes": b})).collect::<Vec<_>>(),
            },
        }),
        Event::Stopped { pieces } => json!({"type": "stopped", "pieces": pieces_json(pieces)}),
        Event::Failed { kind, message, http_status, proxy, pieces } => json!({
            "type": "failed", "kind": failure_kind_name(*kind), "message": message, "http_status": http_status,
            "proxy": proxy.as_ref().map(|(host, port)| json!({"host": host, "port": port})), "pieces": pieces_json(pieces),
        }),
    }
}
