//! The C entry points, called as the app will call them.

use std::ffi::{c_char, c_void, CStr, CString};
use std::sync::mpsc;
use std::sync::Arc;
use std::time::Duration;

use bench_server::ServerConfig;
use macget_ffi::{mg_send, mg_start, mg_version, MG_BAD_JSON, MG_OK, MG_UNKNOWN_HANDLE};
use serde_json::Value;
use sha2::Digest;

type Events = mpsc::Sender<(u64, Value)>;

extern "C" fn on_event(user: *mut c_void, handle: u64, json: *const c_char) {
    // SAFETY: `user` is the `Events` each test keeps alive until the terminal event.
    let tx = unsafe { &*(user as *const Events) };
    let text = unsafe { CStr::from_ptr(json) }.to_str().unwrap();
    tx.send((handle, serde_json::from_str(text).unwrap())).unwrap();
}

fn start(spec: &Value) -> (u64, mpsc::Receiver<(u64, Value)>, Box<Events>) {
    let (tx, rx) = mpsc::channel();
    let tx = Box::new(tx);
    let spec = CString::new(spec.to_string()).unwrap();
    let h = unsafe { mg_start(spec.as_ptr(), on_event, &*tx as *const Events as *mut c_void) };
    (h, rx, tx)
}

fn send(h: u64, cmd: &Value) -> i32 {
    let c = CString::new(cmd.to_string()).unwrap();
    unsafe { mg_send(h, c.as_ptr()) }
}

fn next(rx: &mpsc::Receiver<(u64, Value)>, h: u64) -> Value {
    let (got, ev) = rx.recv_timeout(Duration::from_secs(60)).expect("an event within 60 s");
    assert_eq!(got, h);
    ev
}

fn bench() -> std::net::SocketAddr {
    let rt = tokio::runtime::Builder::new_multi_thread().enable_all().build().unwrap();
    let listener = rt.block_on(tokio::net::TcpListener::bind("127.0.0.1:0")).unwrap();
    let addr = listener.local_addr().unwrap();
    std::thread::spawn(move || rt.block_on(bench_server::serve(listener, Arc::new(ServerConfig::default()))));
    addr
}

#[test]
fn version_is_the_crate_version() {
    assert_eq!(unsafe { CStr::from_ptr(mg_version()) }.to_str().unwrap(), env!("CARGO_PKG_VERSION"));
}

#[test]
fn a_download_runs_end_to_end_through_the_c_abi() {
    let addr = bench();
    let size = 8 * 1024 * 1024 + 1;
    let dir = std::env::temp_dir().join(format!("macget-ffi-test-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let partial = dir.join(".f.bin.macget-partial");
    let (h, rx, _keep) = start(&serde_json::json!({"url": format!("http://{addr}/gen/{size}.bin"), "connections": 4, "headers": [["Referer", "https://example.com/"]]}));
    assert_ne!(h, 0);
    let probed = next(&rx, h);
    assert_eq!(probed["type"], "probed");
    assert_eq!(probed["total"], size);
    assert_eq!(send(h, &serde_json::json!({"type": "begin", "partial_path": partial.to_str().unwrap()})), MG_OK);
    let done = loop {
        let ev = next(&rx, h);
        match ev["type"].as_str().unwrap() {
            "progress" | "cap_learned" => continue,
            _ => break ev,
        }
    };
    assert_eq!(done["type"], "done", "{done}");
    assert_eq!(done["bytes"], size);
    let sha = sha2::Sha256::digest(std::fs::read(&partial).unwrap());
    assert_eq!(bench_server::hex(&sha), bench_server::sha256_hex(size));
    // Finished: the handle is gone.
    assert_eq!(send(h, &serde_json::json!({"type": "cancel"})), MG_UNKNOWN_HANDLE);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_panic_in_the_engine_is_a_failed_internal_event() {
    let (h, rx, _keep) = start(&serde_json::json!({"url": macget_core::engine::TEST_PANIC_URL}));
    assert_ne!(h, 0);
    let ev = next(&rx, h);
    assert_eq!(ev["type"], "failed");
    assert_eq!(ev["kind"], "internal");
    assert!(ev["message"].as_str().unwrap().contains("test panic"), "{ev}");
}

#[test]
fn bad_input_is_refused_without_a_session() {
    let (h, rx, _keep) = start(&serde_json::json!({"no_url": true}));
    assert_eq!(h, 0);
    assert!(rx.recv_timeout(Duration::from_millis(200)).is_err(), "no callback for a refused spec");
    let not_json = CString::new("{nope").unwrap();
    assert_eq!(unsafe { mg_send(1, not_json.as_ptr()) }, MG_BAD_JSON);
    assert_eq!(unsafe { mg_send(1, std::ptr::null()) }, MG_BAD_JSON);
    assert_eq!(send(u64::MAX, &serde_json::json!({"type": "set_connections", "n": 4})), MG_UNKNOWN_HANDLE);
}

#[test]
fn cancel_before_begin_stops() {
    let addr = bench();
    let (h, rx, _keep) = start(&serde_json::json!({"url": format!("http://{addr}/gen/1024.bin")}));
    assert_eq!(next(&rx, h)["type"], "probed");
    assert_eq!(send(h, &serde_json::json!({"type": "cancel"})), MG_OK);
    let ev = next(&rx, h);
    assert_eq!(ev["type"], "stopped");
    assert_eq!(ev["pieces"], serde_json::json!([]));
}
