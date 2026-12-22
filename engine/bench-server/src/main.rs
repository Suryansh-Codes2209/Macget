use std::sync::Arc;
use std::time::Duration;

use bench_server::{serve, serve_proxy, sha256_hex, OverLimit, ProxyConfig, ServerConfig};
use clap::{Parser, Subcommand};

/// Sizes and rates accept K/M/G suffixes (binary: 1M = 1048576).
fn parse_size(s: &str) -> Result<u64, String> {
    let s = s.trim();
    let (num, mul) = match s.chars().last() {
        Some('K' | 'k') => (&s[..s.len() - 1], 1u64 << 10),
        Some('M' | 'm') => (&s[..s.len() - 1], 1u64 << 20),
        Some('G' | 'g') => (&s[..s.len() - 1], 1u64 << 30),
        _ => (s, 1),
    };
    num.parse::<f64>().map(|n| (n * mul as f64) as u64).map_err(|e| e.to_string())
}

#[derive(Parser)]
#[command(about = "Range-capable benchmark HTTP server for MacGet engine comparisons")]
struct Cli {
    #[command(subcommand)]
    cmd: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    /// Serve generated files at /gen/<bytes>.bin
    Serve {
        #[arg(long, default_value = "127.0.0.1")]
        bind: String,
        /// 0 = pick a free port (printed on stdout)
        #[arg(long, default_value_t = 0)]
        port: u16,
        /// Per-connection rate limit, bytes/s (e.g. 5M)
        #[arg(long, value_parser = parse_size)]
        rate_per_conn: Option<u64>,
        /// Delay before every response, milliseconds
        #[arg(long, default_value_t = 0)]
        latency_ms: u64,
        /// 1-based index of the TCP connection to throttle to --slow-rate
        #[arg(long)]
        slow_conn: Option<usize>,
        #[arg(long, value_parser = parse_size, default_value = "256K")]
        slow_rate: u64,
        /// Answer HEAD with 405
        #[arg(long)]
        no_head: bool,
        /// Most connections open at once; extra ones get --over-limit
        #[arg(long)]
        max_conns: Option<usize>,
        /// What an extra connection gets: reject (429) or silent
        #[arg(long, default_value = "reject")]
        over_limit: String,
        /// Go silent after this many body bytes in total (e.g. 4M)
        #[arg(long, value_parser = parse_size)]
        stall_after: Option<u64>,
        /// Change the ETag after this many GET requests
        #[arg(long)]
        etag_change_after: Option<usize>,
        /// Ignore Range and send no Accept-Ranges
        #[arg(long)]
        no_ranges: bool,
        /// Cut every body after this many bytes (e.g. 1M)
        #[arg(long, value_parser = parse_size)]
        drop_after: Option<u64>,
        /// Send no Content-Length
        #[arg(long)]
        no_length: bool,
    },
    /// A plain HTTP or SOCKS 5 proxy on loopback, printing what each
    /// connection asks for
    Proxy {
        #[arg(long, default_value_t = 0)]
        port: u16,
        /// Speak SOCKS 5 instead of HTTP
        #[arg(long)]
        socks: bool,
    },
    /// Print the SHA-256 of the generated file of this size
    Sha256 {
        #[arg(value_parser = parse_size)]
        size: u64,
    },
}

fn main() -> anyhow::Result<()> {
    match Cli::parse().cmd {
        Cmd::Sha256 { size } => {
            println!("{}", sha256_hex(size));
            Ok(())
        }
        Cmd::Proxy { port, socks } => {
            let rt = tokio::runtime::Builder::new_multi_thread().enable_all().build()?;
            rt.block_on(async move {
                let listener = tokio::net::TcpListener::bind(("127.0.0.1", port)).await?;
                println!("listening {}", listener.local_addr()?);
                let cfg = ProxyConfig { socks, ..Default::default() };
                let heads = cfg.heads.clone();
                tokio::spawn(async move {
                    loop {
                        tokio::time::sleep(Duration::from_millis(100)).await;
                        for h in std::mem::take(&mut *heads.lock().unwrap()) {
                            println!("{}", h.lines().next().unwrap_or(""));
                        }
                    }
                });
                serve_proxy(listener, cfg).await
            })
        }
        Cmd::Serve { bind, port, rate_per_conn, latency_ms, slow_conn, slow_rate, no_head, max_conns, over_limit, stall_after, etag_change_after, no_ranges, drop_after, no_length } => {
            let over_limit = match over_limit.as_str() {
                "reject" => OverLimit::Reject,
                "silent" => OverLimit::Silent,
                other => anyhow::bail!("--over-limit must be reject or silent, not {other}"),
            };
            let rt = tokio::runtime::Builder::new_multi_thread().enable_all().build()?;
            rt.block_on(async move {
                let listener = tokio::net::TcpListener::bind((bind.as_str(), port)).await?;
                println!("listening {}", listener.local_addr()?);
                use std::io::Write;
                std::io::stdout().flush()?;
                let cfg = ServerConfig {
                    rate_per_conn,
                    latency: Duration::from_millis(latency_ms),
                    slow_conn,
                    slow_rate,
                    no_head,
                    max_conns,
                    over_limit,
                    stall_after,
                    etag_change_after,
                    no_ranges,
                    drop_after,
                    no_length,
                    ..Default::default()
                };
                serve(listener, Arc::new(cfg)).await
            })
        }
    }
}
