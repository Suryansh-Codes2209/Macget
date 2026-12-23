//! The C ABI the app links: start a session from a JSON spec, send it JSON
//! commands, receive JSON events through a callback. Message shapes are in
//! [`wire`]; the header is `include/macget.h`.
//!
//! Threading: events arrive on an engine thread, one at a time per session,
//! terminal event last. After the terminal event the handle is gone and no
//! further callback comes for it. The JSON pointer is valid only during the
//! callback. No entry point unwinds into the caller.

pub mod wire;

use std::collections::HashMap;
use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

use macget_core::session::Session;
use tokio::sync::mpsc;
use wire::WireCommand;

/// Called with each event: `(user, handle, event_json)`.
pub type MgEventCallback = extern "C" fn(user: *mut c_void, handle: u64, event_json: *const c_char);
/// Called with each engine log line (never header values or credentials).
pub type MgLogCallback = extern "C" fn(line: *const c_char);

pub const MG_OK: c_int = 0;
pub const MG_UNKNOWN_HANDLE: c_int = -1;
pub const MG_BAD_JSON: c_int = -2;
pub const MG_INTERNAL: c_int = -3;

fn runtime() -> &'static tokio::runtime::Runtime {
    static RT: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
    RT.get_or_init(|| tokio::runtime::Builder::new_multi_thread().thread_name("macget-engine").enable_all().build().expect("tokio runtime"))
}

fn sessions() -> &'static Mutex<HashMap<u64, mpsc::UnboundedSender<WireCommand>>> {
    static S: OnceLock<Mutex<HashMap<u64, mpsc::UnboundedSender<WireCommand>>>> = OnceLock::new();
    S.get_or_init(Default::default)
}

static NEXT_HANDLE: AtomicU64 = AtomicU64::new(1);

/// The caller's context pointer, carried to the engine thread untouched.
struct User(*mut c_void);
// SAFETY: the engine never dereferences it; the caller promised (by passing
// it) that its callback may receive it on another thread.
unsafe impl Send for User {}

/// # Safety
/// `p` is null or a NUL-terminated string valid for this call.
unsafe fn json_arg(p: *const c_char) -> Option<serde_json::Value> {
    if p.is_null() {
        return None;
    }
    let s = CStr::from_ptr(p).to_str().ok()?;
    serde_json::from_str(s).ok()
}

/// Engine version, e.g. `"0.1.0"`. Static; do not free.
#[no_mangle]
pub extern "C" fn mg_version() -> *const c_char {
    static V: &CStr = match CStr::from_bytes_with_nul(concat!(env!("CARGO_PKG_VERSION"), "\0").as_bytes()) {
        Ok(v) => v,
        Err(_) => c"unknown",
    };
    V.as_ptr()
}

/// Starts a session. Returns its handle, or 0 if `spec_json` is not a valid
/// spec (nothing starts and no callback comes). Every other failure arrives
/// as a `failed` event.
///
/// # Safety
/// `spec_json` is a NUL-terminated UTF-8 string. `callback` stays callable,
/// and `user` valid for it, until the session's terminal event.
#[no_mangle]
pub unsafe extern "C" fn mg_start(spec_json: *const c_char, callback: MgEventCallback, user: *mut c_void) -> u64 {
    catch_unwind(AssertUnwindSafe(|| {
        let Some(spec) = json_arg(spec_json).and_then(|v| wire::spec_from_json(&v).ok()) else { return 0 };
        let handle = NEXT_HANDLE.fetch_add(1, Ordering::Relaxed);
        let (tx, mut rx) = mpsc::unbounded_channel();
        sessions().lock().unwrap().insert(handle, tx);
        let user = User(user);
        runtime().spawn(async move {
            let user = user;
            let mut session = Session::start(spec);
            let mut open = true;
            loop {
                tokio::select! {
                    ev = session.next_event() => {
                        let Some(ev) = ev else { break };
                        let terminal = ev.is_terminal();
                        if terminal {
                            // Commands sent from inside the callback below
                            // must find no session (MG_UNKNOWN_HANDLE).
                            sessions().lock().unwrap().remove(&handle);
                        }
                        let text = CString::new(wire::event_to_json(&ev).to_string()).expect("JSON has no NUL");
                        callback(user.0, handle, text.as_ptr());
                        if terminal {
                            break;
                        }
                    }
                    cmd = rx.recv(), if open => match cmd {
                        Some(WireCommand::Begin { partial_path, initial_cap, resume }) => session.begin(partial_path, initial_cap, resume),
                        Some(WireCommand::SetConnections(n)) => session.set_connections(n),
                        Some(WireCommand::SetLinks(l)) => session.set_links(l),
                        Some(WireCommand::SetRoute { origin, proxies }) => session.set_route(&origin, proxies),
                        Some(WireCommand::Cancel) => session.cancel(),
                        None => {
                            open = false;
                            session.cancel();
                        }
                    },
                }
            }
            sessions().lock().unwrap().remove(&handle);
        });
        handle
    }))
    .unwrap_or(0)
}

/// Sends a command (`begin`, `set_connections`, `set_links`, `set_route`, `cancel`) to a session.
///
/// # Safety
/// `command_json` is a NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn mg_send(handle: u64, command_json: *const c_char) -> c_int {
    catch_unwind(AssertUnwindSafe(|| {
        let Some(cmd) = json_arg(command_json).and_then(|v| wire::command_from_json(&v).ok()) else { return MG_BAD_JSON };
        match sessions().lock().unwrap().get(&handle) {
            Some(tx) if tx.send(cmd).is_ok() => MG_OK,
            _ => MG_UNKNOWN_HANDLE,
        }
    }))
    .unwrap_or(MG_INTERNAL)
}

/// The process-wide speed limit in bytes per second; 0 removes it.
#[no_mangle]
pub extern "C" fn mg_set_rate_limit(bytes_per_sec: u64) {
    let _ = catch_unwind(|| macget_core::rate::set_rate_limit(Some(bytes_per_sec).filter(|b| *b > 0)));
}

/// Routes engine log lines to `callback` (any thread); null restores stderr
/// (only with `MACGET_RS_DEBUG=1`).
#[no_mangle]
pub extern "C" fn mg_set_log(callback: Option<MgLogCallback>) {
    let _ = catch_unwind(|| {
        macget_core::engine::set_log_sink(callback.map(|cb| {
            Box::new(move |line: &str| {
                if let Ok(c) = CString::new(line) {
                    cb(c.as_ptr());
                }
            }) as Box<dyn Fn(&str) + Send + Sync>
        }))
    });
}
