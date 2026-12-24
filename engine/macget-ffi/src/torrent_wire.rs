//! The JSON for torrents, with the same rules as [`crate::wire`].

use std::time::Duration;

use base64::{engine::general_purpose::STANDARD, Engine};
use macget_torrent::{Command, Event, FailureKind, Options, Source, Spec, State};
use serde_json::{json, Value};

use crate::wire::{bool_field, str_field, u64_field};

fn list<T>(v: Option<&Value>, what: &str, one: impl Fn(&Value) -> Option<T>) -> Result<Option<Vec<T>>, String> {
    let Some(v) = v.filter(|v| !v.is_null()) else { return Ok(None) };
    let items = v.as_array().and_then(|a| a.iter().map(one).collect::<Option<Vec<T>>>());
    items.map(Some).ok_or_else(|| format!("`{what}` is not a list of the right kind"))
}

fn files(v: Option<&Value>) -> Result<Option<Vec<usize>>, String> {
    list(v, "files", |v| v.as_u64().filter(|n| *n > 0).map(|n| n as usize))
}

fn number(v: Option<&Value>, what: &str) -> Result<Option<f64>, String> {
    match v.filter(|v| !v.is_null()) {
        None => Ok(None),
        Some(v) => v.as_f64().filter(|n| *n >= 0.0).map(Some).ok_or_else(|| format!("`{what}` must be a number from 0")),
    }
}

/// `{port?, dht?, require_encryption?, folder?, upload_limit?, download_limit?}`.
/// `port` 0 is any; without it, no peer can connect to us. `folder` holds the
/// DHT's contacts and the records of stopped torrents (`<info hash>.pieces.json`).
pub fn options_from_json(v: &Value) -> Result<Options, String> {
    let o = v.as_object().ok_or("the options must be an object")?;
    let listen = match u64_field(o, "port")? {
        None => None,
        Some(p) => Some((std::net::Ipv6Addr::UNSPECIFIED, u16::try_from(p).map_err(|_| "`port` must be up to 65535")?).into()),
    };
    Ok(Options {
        require_encryption: bool_field(o, "require_encryption")?,
        listen,
        dht: bool_field(o, "dht")?,
        folder: str_field(o, "folder")?.map(Into::into),
        upload_limit: u64_field(o, "upload_limit")?,
        download_limit: u64_field(o, "download_limit")?,
    })
}

/// `{magnet | torrent (base64), folder, files?: [number from 1], resume?, verify?,
///   public_trackers?: [url], max_peers?, seed_ratio?, seed_minutes?, uploaded?, peers?: ["ip:port"]}`.
/// Leave a seeding limit out for none; the first one reached ends the torrent.
pub fn spec_from_json(v: &Value) -> Result<Spec, String> {
    let o = v.as_object().ok_or("the spec must be an object")?;
    let source = match (str_field(o, "magnet")?, str_field(o, "torrent")?) {
        (Some(m), None) => Source::Magnet(m),
        (None, Some(t)) => Source::File(STANDARD.decode(t).map_err(|_| "`torrent` must be base64")?),
        _ => return Err("either `magnet` or `torrent` is required".into()),
    };
    let folder = str_field(o, "folder")?.filter(|f| !f.is_empty()).ok_or("`folder` is required")?;
    let mut s = Spec::new(source, folder.into());
    s.files = files(o.get("files"))?;
    s.resume = bool_field(o, "resume")?;
    s.verify = bool_field(o, "verify")?;
    s.public_trackers = list(o.get("public_trackers"), "public_trackers", |v| v.as_str().map(Into::into))?.unwrap_or_default();
    s.max_peers = u64_field(o, "max_peers")?.map(|n| n.max(1) as usize);
    s.seed_ratio = number(o.get("seed_ratio"), "seed_ratio")?;
    s.seed_time = match number(o.get("seed_minutes"), "seed_minutes")? {
        None => None,
        Some(m) => Some(Duration::try_from_secs_f64(m * 60.0).map_err(|_| "`seed_minutes` is too large")?),
    };
    s.uploaded = u64_field(o, "uploaded")?.unwrap_or(0);
    s.peers = list(o.get("peers"), "peers", |v| v.as_str()?.parse().ok())?.unwrap_or_default();
    Ok(s)
}

/// `{type: "set_files", files: [number from 1]}` or `{type: "cancel"}`.
pub fn command_from_json(v: &Value) -> Result<Command, String> {
    let o = v.as_object().ok_or("a command must be an object")?;
    match str_field(o, "type")?.as_deref() {
        Some("set_files") => Ok(Command::SetFiles(files(o.get("files"))?.ok_or("`files` is required")?)),
        Some("cancel") => Ok(Command::Stop),
        Some(other) => Err(format!("unknown torrent command {other:?}")),
        None => Err("`type` is required".into()),
    }
}

pub fn failure_kind_name(k: FailureKind) -> &'static str {
    match k {
        FailureKind::BadTorrent => "bad_torrent",
        FailureKind::NoSources => "no_sources",
        FailureKind::Duplicate => "duplicate",
        FailureKind::FileExists => "file_exists",
        FailureKind::Disk => "disk",
        FailureKind::Internal => "internal",
    }
}

/// One event as its wire object.
pub fn event_to_json(e: &Event) -> Value {
    match e {
        Event::Resolving => json!({"type": "resolving"}),
        Event::Metadata(m) => json!({
            "type": "metadata", "name": m.name, "info_hash": m.info_hash, "total": m.total, "private": m.private,
            "files": m.files.iter().map(|f| json!({
                "index": f.index, "path": f.path.to_string_lossy(), "length": f.length, "selected": f.selected,
            })).collect::<Vec<_>>(),
            "torrent": STANDARD.encode(&m.torrent),
        }),
        Event::Progress(p) => json!({
            "type": "progress",
            "state": match p.state { State::Checking => "checking", State::Downloading => "downloading", State::Seeding => "seeding" },
            "bytes": p.bytes, "total": p.total, "uploaded": p.uploaded, "download_speed": p.download_speed,
            "upload_speed": p.upload_speed, "peers": p.peers, "seeders": p.seeders,
        }),
        Event::Done { uploaded } => json!({"type": "done", "uploaded": uploaded}),
        Event::Stopped { uploaded } => json!({"type": "stopped", "uploaded": uploaded}),
        Event::Failed { kind, message } => json!({"type": "failed", "kind": failure_kind_name(*kind), "message": message}),
    }
}
