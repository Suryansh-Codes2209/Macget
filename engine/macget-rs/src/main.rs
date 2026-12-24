//! `macget-rs get <URL> -o <path> -c <conns> [--bond en0,en4] --json`
//!
//! Prints one JSON object. Field meanings (shared with the Swift benchmark test):
//! * `bytes`        — bytes written to the output file
//! * `wall_ms`      — probe start → file fsynced and renamed into place
//! * `mbps`         — megabits per second (`bytes * 8 / 1e6 / wall`)
//! * `cpu_user_ms`, `cpu_sys_ms` — whole-process CPU, measured *before* hashing
//! * `peak_rss_kb`  — whole-process peak resident set (`ru_maxrss`)
//! * `sha256`       — of the finished file (computed after the timing stops)

use std::io::Read;
use std::path::PathBuf;
use std::time::{Duration, Instant};

use clap::{Parser, Subcommand};
use macget_core::engine::{download, Options};
use sha2::{Digest, Sha256};

#[derive(Parser)]
#[command(about = "MacGet Rust engine proof of concept")]
struct Cli {
    #[command(subcommand)]
    cmd: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    /// Run one session over the wire protocol: the first stdin line is the
    /// spec, later lines are commands, stdout gets one event per line.
    /// Closing stdin cancels. (`--jsonl` is the only format.)
    Run {
        #[arg(long)]
        jsonl: bool,
    },
    /// Download a URL
    Get {
        url: String,
        #[arg(short, long)]
        output: PathBuf,
        /// Connections (1...16)
        #[arg(short = 'c', long, default_value_t = 8)]
        conns: usize,
        /// Interfaces to bond, comma-separated, preferred first (e.g. en0,en4)
        #[arg(long, value_delimiter = ',')]
        bond: Vec<String>,
        /// Delay between initial connection spawns (Swift: 100 ms)
        #[arg(long, default_value_t = 100)]
        stagger_ms: u64,
        /// Per-worker write buffer in KiB (Swift: 64)
        #[arg(long, default_value_t = 1024)]
        write_buf_kb: usize,
        /// HTTP versions to offer: auto (h2 + http/1.1 via ALPN) or 1.1
        #[arg(long, default_value = "auto")]
        http: String,
        /// Most HTTP/2 connections; workers become streams spread across them
        #[arg(long, default_value_t = 1)]
        h2_conns: usize,
        /// Open all connections at once instead of ramping 2 → 4 → 8 → 16
        #[arg(long)]
        no_ramp: bool,
        /// Print JSON (the only output format; accepted for CLI symmetry)
        #[arg(long)]
        json: bool,
    },
}

fn rusage() -> libc::rusage {
    unsafe {
        let mut r: libc::rusage = std::mem::zeroed();
        libc::getrusage(libc::RUSAGE_SELF, &mut r);
        r
    }
}

fn tv_ms(t: libc::timeval) -> f64 {
    t.tv_sec as f64 * 1000.0 + t.tv_usec as f64 / 1000.0
}

fn sha256_file(p: &std::path::Path) -> anyhow::Result<String> {
    let mut f = std::fs::File::open(p)?;
    let mut h = Sha256::new();
    let mut buf = vec![0u8; 4 << 20];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        h.update(&buf[..n]);
    }
    Ok(h.finalize().iter().map(|b| format!("{b:02x}")).collect())
}

/// `run --jsonl`: the same messages as the C ABI, over stdin/stdout.
fn run_jsonl() -> anyhow::Result<()> {
    use std::io::{BufRead, Write};
    let rt = tokio::runtime::Builder::new_multi_thread().enable_all().build()?;
    let (tx, mut lines) = tokio::sync::mpsc::unbounded_channel::<String>();
    std::thread::spawn(move || {
        for line in std::io::stdin().lock().lines() {
            let Ok(line) = line else { break };
            if !line.trim().is_empty() && tx.send(line).is_err() {
                break;
            }
        }
    });
    rt.block_on(async {
        let first = lines.recv().await.ok_or_else(|| anyhow::anyhow!("stdin closed before the spec"))?;
        let spec = macget_ffi::wire::spec_from_json(&serde_json::from_str(&first)?).map_err(|e| anyhow::anyhow!("spec: {e}"))?;
        let mut session = macget_core::session::Session::start(spec);
        let mut open = true;
        let mut out = std::io::stdout().lock();
        loop {
            tokio::select! {
                ev = session.next_event() => {
                    let Some(ev) = ev else { break };
                    writeln!(out, "{}", macget_ffi::wire::event_to_json(&ev))?;
                    out.flush()?;
                    if ev.is_terminal() {
                        break;
                    }
                }
                line = lines.recv(), if open => match line {
                    None => {
                        open = false;
                        session.cancel();
                    }
                    Some(l) => match serde_json::from_str(&l).map_err(|e| e.to_string()).and_then(|v| macget_ffi::wire::command_from_json(&v)) {
                        Ok(macget_ffi::wire::WireCommand::Begin { partial_path, initial_cap, resume }) => session.begin(partial_path, initial_cap, resume),
                        Ok(macget_ffi::wire::WireCommand::SetConnections(n)) => session.set_connections(n),
                        Ok(macget_ffi::wire::WireCommand::SetLinks(l)) => session.set_links(l),
                        Ok(macget_ffi::wire::WireCommand::SetRoute { origin, proxies }) => session.set_route(&origin, proxies),
                        Ok(macget_ffi::wire::WireCommand::Cancel) => session.cancel(),
                        Err(e) => eprintln!("ignored command: {e}"),
                    },
                },
            }
        }
        Ok(())
    })
}

fn main() -> anyhow::Result<()> {
    let (url, output, conns, bond, stagger_ms, write_buf_kb, http, h2_conns, no_ramp) = match Cli::parse().cmd {
        Cmd::Run { jsonl: _ } => return run_jsonl(),
        Cmd::Get { url, output, conns, bond, stagger_ms, write_buf_kb, http, h2_conns, no_ramp, json: _ } => {
            (url, output, conns, bond, stagger_ms, write_buf_kb, http, h2_conns, no_ramp)
        }
    };
    let rt = tokio::runtime::Builder::new_multi_thread().enable_all().build()?;

    let mut opts = Options::new(url, &output);
    opts.connections = conns;
    opts.bond = bond;
    opts.stagger = Duration::from_millis(stagger_ms);
    opts.write_buf = write_buf_kb * 1024;
    opts.http = match http.as_str() {
        "auto" | "2" | "h2" => macget_core::net::HttpMode::Auto,
        "1.1" | "1" | "h1" => macget_core::net::HttpMode::H1,
        other => anyhow::bail!("--http must be auto or 1.1, not {other}"),
    };
    opts.h2_conns = h2_conns;
    opts.ramp = !no_ramp;

    let started = Instant::now();
    let report = rt.block_on(download(opts))?;
    let wall = started.elapsed();
    let ru = rusage();
    let wall_ms = wall.as_secs_f64() * 1000.0;

    let sha = sha256_file(&output)?;
    let out = serde_json::json!({
        "engine": "rust",
        "bytes": report.bytes,
        "wall_ms": (wall_ms * 10.0).round() / 10.0,
        "mbps": ((report.bytes as f64 * 8.0 / 1e6 / wall.as_secs_f64()) * 100.0).round() / 100.0,
        "cpu_user_ms": tv_ms(ru.ru_utime).round(),
        "cpu_sys_ms": tv_ms(ru.ru_stime).round(),
        "peak_rss_kb": ru.ru_maxrss / 1024, // bytes on macOS
        "sha256": sha,
        "connections": conns.clamp(1, 16),
        "final_workers": report.final_workers,
        "supports_range": report.supports_range,
        "pieces_planned": report.pieces_planned,
        "pieces_final": report.pieces_final,
        "splits": report.splits,
        "retries": report.retries,
        "bonded": report.bonded,
        "protocol": report.protocol,
        "h2_conns": h2_conns,
        "throttled": report.throttled,
        "link_bytes": report.link_bytes.iter().map(|(n, b)| serde_json::json!({"link": n, "bytes": b})).collect::<Vec<_>>(),
    });
    println!("{out}");
    Ok(())
}
