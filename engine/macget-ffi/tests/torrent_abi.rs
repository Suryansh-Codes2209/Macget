//! A torrent through the C entry points, as the app runs one.

use std::ffi::{c_char, c_void, CStr, CString};
use std::sync::mpsc;
use std::time::Duration;

use macget_ffi::{mg_send, mg_torrent_start, mg_torrents_close, mg_torrents_open, mg_torrents_set_limits, MG_BAD_JSON, MG_OK, MG_UNKNOWN_HANDLE};
use macget_torrent::librqbit::{create_torrent, spawn_utils::BlockingSpawner};
use macget_torrent::{Event, Options, Source, Spec, State, Torrents};
use serde_json::{json, Value};

type Events = mpsc::Sender<Value>;

extern "C" fn on_event(user: *mut c_void, _handle: u64, json: *const c_char) {
    // SAFETY: `user` is the `Events` the test keeps alive until the end.
    let tx = unsafe { &*(user as *const Events) };
    let text = unsafe { CStr::from_ptr(json) }.to_str().unwrap();
    tx.send(serde_json::from_str(text).unwrap()).unwrap();
}

fn c(v: &Value) -> CString {
    CString::new(v.to_string()).unwrap()
}

/// One test: the open torrents are shared by the whole process.
#[test]
fn a_torrent_runs_end_to_end_through_the_c_abi() {
    let (from, to) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let data: Vec<u8> = (0..4_000_000u64).map(|i| (i.wrapping_mul(0x9E37_79B9_7F4A_7C15) >> 56) as u8).collect();
    std::fs::write(from.path().join("f.bin"), &data).unwrap();
    let rt = tokio::runtime::Builder::new_multi_thread().enable_all().build().unwrap();
    let (torrent, _seeder, port) = rt.block_on(async {
        let t = create_torrent(&from.path().join("f.bin"), Default::default(), &BlockingSpawner::new(1)).await.unwrap();
        let t = t.as_bytes().unwrap().to_vec();
        let e = Torrents::open(Options { listen: Some("127.0.0.1:0".parse().unwrap()), ..Default::default() }).await.unwrap();
        let mut spec = Spec::new(Source::File(t.clone()), from.path().into());
        spec.resume = true;
        let mut run = e.start(spec);
        while !matches!(run.next_event().await.unwrap(), Event::Progress(p) if p.state == State::Seeding) {}
        let port = e.port().unwrap();
        (t, (e, run), port)
    });

    let (tx, rx) = mpsc::channel();
    let tx: Box<Events> = Box::new(tx);
    let user = &*tx as *const Events as *mut c_void;
    let next = || rx.recv_timeout(Duration::from_secs(40)).expect("an event within 40 s");
    use base64::Engine;
    let torrent = base64::engine::general_purpose::STANDARD.encode(torrent);
    let mut spec = json!({"torrent": torrent, "folder": to.path().to_str().unwrap(), "peers": [format!("127.0.0.1:{port}")]});
    let start = |spec: &Value| unsafe { mg_torrent_start(c(spec).as_ptr(), on_event, user) };

    assert_eq!(start(&spec), 0, "not open yet");
    assert_eq!(unsafe { mg_torrents_open(c(&json!({"port": -1})).as_ptr()) }, MG_BAD_JSON);
    // Without a port, so that no firewall asks the user about a test.
    assert_eq!(unsafe { mg_torrents_open(c(&json!({"download_limit": 1_000_000})).as_ptr()) }, 0);
    assert_eq!(start(&json!({"folder": "/tmp"})), 0, "invalid spec");

    let h = start(&spec);
    assert_ne!(h, 0);
    assert_eq!(next()["type"], "metadata");
    while next()["state"] != "downloading" {}
    assert_eq!(unsafe { mg_send(h, c(&json!({"type": "begin", "partial_path": "/x"})).as_ptr()) }, MG_BAD_JSON, "not a torrent command");
    assert_eq!(unsafe { mg_send(h, c(&json!({"type": "cancel"})).as_ptr()) }, MG_OK);
    let stopped = std::iter::repeat_with(next).find(|e| e["type"] != "progress").unwrap();
    assert_eq!(stopped["type"], "stopped");
    assert_eq!(unsafe { mg_send(h, c(&json!({"type": "cancel"})).as_ptr()) }, MG_UNKNOWN_HANDLE);

    mg_torrents_set_limits(0, 0);
    spec["resume"] = true.into();
    spec["seed_minutes"] = 0.into();
    assert_ne!(start(&spec), 0);
    let done = std::iter::repeat_with(next).find(|e| e["type"] != "progress" && e["type"] != "metadata").unwrap();
    assert_eq!(done["type"], "done", "{done}");
    assert!(std::fs::read(to.path().join("f.bin")).unwrap() == data);

    // Closing ends the ones that still run, then nothing starts.
    spec["seed_minutes"] = Value::Null;
    assert_ne!(start(&spec), 0);
    while next()["state"] != "seeding" {}
    mg_torrents_close();
    let end = std::iter::repeat_with(next).find(|e| e["type"] != "progress").unwrap();
    assert_eq!(end["type"], "stopped");
    assert_eq!(start(&spec), 0);
    mg_torrents_close();
}
