#!/usr/bin/env python3
"""MacGet engine benchmark orchestrator. Run through ./run.sh, which builds first.

Every scenario x engine x run downloads a file, checks its SHA-256 against the
source, and records one JSON object per run. Results go to
results/<date>.md (median table) and results/<date>.json (raw runs).
"""
import argparse
import datetime as dt
import hashlib
import json
import os
import platform
import re
import shutil
import signal
import statistics
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", ".."))
RUST_BIN = os.path.join(REPO, "poc", "rust-engine", "target", "release")
GiB = 1 << 30
MiB = 1 << 20

# Internet files: the first list is the brief's ~1 GB target; FALLBACK is used
# when a pre-flight speed check says the full set would blow the time budget.
INTERNET_URLS = [
    "https://proof.ovh.net/files/1Gb.dat",
    "https://ash-speed.hetzner.com/1GB.bin",
]
INTERNET_FALLBACK_URLS = [
    "https://proof.ovh.net/files/1Mb.dat",
]


def log(*a):
    print(*a, file=sys.stderr, flush=True)


# ---------------------------------------------------------------- measuring

def run_measured(cmd, timeout, env=None, stdout=None):
    """Runs cmd, returning (returncode, wall_ms, user_ms, sys_ms, maxrss_kb).

    Wall time is spawn → reap. Resource usage comes from wait4() for this
    child alone (ru_maxrss is bytes on macOS)."""
    t0 = time.perf_counter()
    p = subprocess.Popen(cmd, env=env, stdout=stdout, stderr=subprocess.PIPE)
    deadline = t0 + timeout
    while True:
        pid, status, ru = os.wait4(p.pid, os.WNOHANG)
        if pid != 0:
            break
        if time.perf_counter() > deadline:
            p.kill()
            pid, status, ru = os.wait4(p.pid, 0)
            p.returncode = -9
            return -9, None, None, None, None, p.stderr.read().decode(errors="replace")
        time.sleep(0.002)
    wall = (time.perf_counter() - t0) * 1000
    p.returncode = os.waitstatus_to_exitcode(status)
    err = p.stderr.read().decode(errors="replace")
    return p.returncode, wall, ru.ru_utime * 1000, ru.ru_stime * 1000, ru.ru_maxrss // 1024, err


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(8 * MiB)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


def settle():
    """Flush dirty pages from the previous run so it doesn't bill the next one."""
    subprocess.run(["sync"])
    time.sleep(2)


# ---------------------------------------------------------------- engines

def run_rust(url, out, conns, bond, timeout):
    cmd = [os.path.join(RUST_BIN, "macget-rs"), "get", url, "-o", out, "-c", str(conns), "--json"]
    if bond:
        cmd += ["--bond", ",".join(bond)]
    p = subprocess.run(cmd, capture_output=True, timeout=timeout)
    if p.returncode != 0:
        return {"error": p.stderr.decode(errors="replace").strip()[-500:]}
    return json.loads(p.stdout)


def run_swift(url, out, conns, bond, timeout, derived):
    out_json = out + ".json"
    env = dict(os.environ)
    env.update({
        "DEVELOPER_DIR": env.get("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer"),
        "TEST_RUNNER_MACGET_BENCH_URL": url,
        "TEST_RUNNER_MACGET_BENCH_CONNS": str(conns),
        "TEST_RUNNER_MACGET_BENCH_OUT": out_json,
        "TEST_RUNNER_MACGET_BENCH_DIR": os.path.dirname(out),
        "TEST_RUNNER_MACGET_BENCH_BOND": ",".join(bond or []),
    })
    if os.path.exists(out_json):
        os.remove(out_json)
    cmd = ["xcodebuild", "test-without-building", "-project", os.path.join(REPO, "Macget.xcodeproj"),
           "-scheme", "Macget", "-destination", "platform=macOS", "-derivedDataPath", derived,
           "-only-testing:MacgetTests/EngineBenchmarkTests"]
    p = subprocess.run(cmd, capture_output=True, timeout=timeout, env=env, cwd=REPO)
    if not os.path.exists(out_json):
        tail = (p.stdout + p.stderr).decode(errors="replace")
        errs = [l for l in tail.splitlines() if "error" in l.lower() or "failed" in l.lower()]
        return {"error": " | ".join(errs[-5:]) or tail[-500:]}
    with open(out_json) as f:
        r = json.load(f)
    os.remove(out_json)
    return r


def run_external(engine, url, out, conns, timeout):
    if engine == "curl":
        cmd = ["/usr/bin/curl", "-sS", "-f", "-o", out, url]
    else:  # aria2c -x16 -s16, sparse allocation like the other engines
        cmd = ["aria2c", "-x16", "-s16", "--file-allocation=trunc", "--allow-overwrite=true",
               "--auto-file-renaming=false", "--console-log-level=warn", "--summary-interval=0",
               "--download-result=hide", "-d", os.path.dirname(out), "-o", os.path.basename(out), url]
    rc, wall, user, sys_, rss, err = run_measured(cmd, timeout, stdout=subprocess.DEVNULL)
    if rc != 0:
        return {"error": f"exit {rc}: {err.strip()[-400:]}"}
    size = os.path.getsize(out)
    return {
        "engine": engine, "bytes": size, "wall_ms": round(wall, 1),
        "mbps": round(size * 8 / 1e6 / (wall / 1000), 2),
        "cpu_user_ms": round(user), "cpu_sys_ms": round(sys_), "peak_rss_kb": rss,
        "sha256": sha256_file(out),
        "connections": 1 if engine == "curl" else 16,
    }


# ---------------------------------------------------------------- server

class BenchServer:
    def __init__(self, args):
        self.args = args
        self.proc = None
        self.port = None

    def __enter__(self):
        cmd = [os.path.join(RUST_BIN, "bench-server"), "serve", "--port", "0"] + self.args
        self.proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        line = self.proc.stdout.readline()
        m = re.search(r":(\d+)$", line.strip())
        if not m:
            raise RuntimeError(f"bench-server did not start: {line!r}")
        self.port = int(m.group(1))
        return self

    def __exit__(self, *exc):
        self.proc.send_signal(signal.SIGTERM)
        self.proc.wait(timeout=5)


def server_sha(size):
    return subprocess.run([os.path.join(RUST_BIN, "bench-server"), "sha256", str(size)],
                          capture_output=True, text=True, check=True).stdout.strip()


# ---------------------------------------------------------------- scenarios

def active_interfaces():
    """Interfaces that are `status: active` and have an IPv4 address (lo0 excluded)."""
    out = subprocess.run(["ifconfig"], capture_output=True, text=True).stdout
    ifaces, cur = {}, None
    for line in out.splitlines():
        if line and not line[0].isspace():
            cur = line.split(":")[0]
            ifaces[cur] = {"active": False, "ipv4": False}
        elif cur:
            s = line.strip()
            if s.startswith("status: active"):
                ifaces[cur]["active"] = True
            if s.startswith("inet ") and not s.startswith("inet 127."):
                ifaces[cur]["ipv4"] = True
    return [n for n, v in ifaces.items() if v["active"] and v["ipv4"]]


def measure_link_speed(url, seconds=10):
    p = subprocess.run(["/usr/bin/curl", "-s", "-o", "/dev/null", "-m", str(seconds), "-w", "%{speed_download}", url],
                       capture_output=True, text=True)
    try:
        return float(p.stdout.strip() or 0)
    except ValueError:
        return 0.0


def head_size(url):
    p = subprocess.run(["/usr/bin/curl", "-sS", "-m", "20", "-r", "0-0", "-D", "-", "-o", "/dev/null", url],
                       capture_output=True, text=True)
    m = re.search(r"(?im)^content-range:\s*bytes 0-0/(\d+)", p.stdout)
    return int(m.group(1)) if m else None


def loopback_scenarios(scale):
    s = lambda n: max(MiB, int(n * scale))
    return [
        {"id": "a", "name": "Loopback, unthrottled, 4 GiB", "size": s(4 * GiB), "conns": 16,
         "server": [], "timeout": 900},
        {"id": "b", "name": "Loopback, 5 MiB/s per connection, 16 connections, 1 GiB", "size": s(GiB), "conns": 16,
         "server": ["--rate-per-conn", "5M"], "timeout": 1800},
        {"id": "c", "name": "Loopback, 40 ms latency, connection #2 at 256 KiB/s, 1 GiB", "size": s(GiB),
         "conns": 16, "server": ["--latency-ms", "40", "--slow-conn", "2", "--slow-rate", "256K"], "timeout": 1800},
    ]


def run_engine(engine, url, out, conns, bond, timeout, derived):
    try:
        if engine == "rust":
            r = run_rust(url, out, conns, bond, timeout)
        elif engine == "swift":
            r = run_swift(url, out, conns, bond, timeout, derived)
        else:
            r = run_external(engine, url, out, conns, timeout)
    except subprocess.TimeoutExpired:
        r = {"error": f"timeout after {timeout}s"}
    r.setdefault("engine", engine)
    for leftover in (out, out + ".aria2"):
        if os.path.exists(leftover):
            os.remove(leftover)
    return r


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--scenarios", default="a,b,c,d,e")
    ap.add_argument("--engines", default="swift,rust,curl,aria2")
    ap.add_argument("--scale", type=float, default=1.0, help="shrink loopback sizes (smoke tests)")
    ap.add_argument("--internet-budget-min", type=float, default=45,
                    help="max minutes for scenario d before falling back to smaller files")
    ap.add_argument("--work", required=True)
    ap.add_argument("--derived", required=True)
    ap.add_argument("--results", default=os.path.join(HERE, "results"))
    args = ap.parse_args()

    scenarios = set(args.scenarios.split(","))
    engines = args.engines.split(",")
    dl = os.path.join(args.work, "dl")
    os.makedirs(dl, exist_ok=True)
    runs, notes, skipped = [], [], {}

    def record(scn, engine, run_idx, r, expected_sha, verify):
        r.update({"scenario": scn, "run": run_idx})
        if "error" not in r:
            r["sha_ok"] = (r.get("sha256") == expected_sha) if expected_sha else None
            r["verify"] = verify
        runs.append(r)
        status = r.get("error") or f"{r['bytes'] / r['wall_ms'] * 1000 / 1e6:.1f} MB/s sha_ok={r['sha_ok']}"
        log(f"  [{scn}] run {run_idx} {engine:6s} {status}")

    # Loopback a/b/c: a fresh server per download so connection numbering
    # (the slow connection) restarts every time. Engines interleave per run.
    for sc in loopback_scenarios(args.scale):
        if sc["id"] not in scenarios:
            continue
        expected = server_sha(sc["size"])
        log(f"Scenario {sc['id']}: {sc['name']} (sha {expected[:12]}…)")
        for i in range(1, args.runs + 1):
            for eng in engines:
                with BenchServer(sc["server"]) as srv:
                    url = f"http://127.0.0.1:{srv.port}/gen/{sc['size']}.bin"
                    r = run_engine(eng, url, os.path.join(dl, f"{eng}.bin"), sc["conns"], None, sc["timeout"], args.derived)
                record(sc["id"], eng, i, r, expected, "source")
                settle()

    # d: real internet over HTTPS.
    if "d" in scenarios:
        urls = INTERNET_URLS
        speed = measure_link_speed(INTERNET_FALLBACK_URLS[0].replace("1Mb.dat", "10Mb.dat"))
        sizes = [head_size(u) or GiB for u in urls]
        # Optimistic estimate: every engine at the measured single-stream speed x4.
        est_min = sum(sizes) * len(engines) * args.runs / max(speed * 4, 1) / 60
        notes.append(f"Internet pre-flight: single-stream {speed / 1e3:.1f} kB/s; full ~1 GB set estimated "
                     f"at {est_min:.0f} min (budget {args.internet_budget_min:.0f} min).")
        if est_min > args.internet_budget_min:
            urls = INTERNET_FALLBACK_URLS
            sizes = [head_size(u) or MiB for u in urls]
            est_min = sum(sizes) * len(engines) * args.runs / max(speed, 1) / 60
            notes.append(f"Fell back to {', '.join(urls)} (estimated {est_min:.0f} min).")
        for n, url in enumerate(urls, 1):
            scn = f"d{n}"
            log(f"Scenario {scn}: {url}")
            reference = None
            for i in range(1, args.runs + 1):
                for eng in engines:
                    r = run_engine(eng, url, os.path.join(dl, f"{eng}.bin"), 16, None, 3 * 3600, args.derived)
                    # No published digest: the first completed download (any engine)
                    # becomes the reference and every other run must match it.
                    if reference is None and "error" not in r:
                        reference = r.get("sha256")
                    record(scn, eng, i, r, reference, "cross-engine")
                    settle()

    # e: bonding.
    if "e" in scenarios:
        up = active_interfaces()
        if len(up) < 2:
            skipped["e"] = f"skipped: {len(up)} interface{'s' if len(up) != 1 else ''} up ({', '.join(up) or 'none'})"
            log(f"Scenario e: {skipped['e']}")
        else:
            url = INTERNET_URLS[0]
            reference = None
            for i in range(1, args.runs + 1):
                for eng in [e for e in engines if e in ("swift", "rust")]:
                    r = run_engine(eng, url, os.path.join(dl, f"{eng}.bin"), 16, up, 3 * 3600, args.derived)
                    if reference is None and "error" not in r:
                        reference = r.get("sha256")
                    record("e", eng, i, r, reference, "cross-engine")
                    settle()

    write_report(args, runs, notes, skipped, engines)


# ---------------------------------------------------------------- report

def median(vals):
    vals = [v for v in vals if v is not None]
    return statistics.median(vals) if vals else None


def tool_versions():
    def first(cmd):
        try:
            return subprocess.run(cmd, capture_output=True, text=True).stdout.splitlines()[0].strip()
        except Exception:
            return "?"
    rustc = os.path.expanduser("~/.rustup/toolchains/stable-aarch64-apple-darwin/bin/rustc")
    return {
        "machine": first(["sysctl", "-n", "machdep.cpu.brand_string"]) + f", {os.cpu_count()} cores",
        "macOS": platform.mac_ver()[0],
        "xcode": first(["xcodebuild", "-version"]),
        "rustc": first([rustc, "--version"]),
        "curl": first(["/usr/bin/curl", "--version"]),
        "aria2c": first(["aria2c", "--version"]),
    }


def write_report(args, runs, notes, skipped, engines):
    os.makedirs(args.results, exist_ok=True)
    stamp = dt.date.today().isoformat()
    md_path = os.path.join(args.results, f"{stamp}.md")
    json_path = os.path.join(args.results, f"{stamp}.json")
    env = tool_versions()
    with open(json_path, "w") as f:
        json.dump({"environment": env, "notes": notes, "skipped": skipped, "runs": runs}, f, indent=1)

    names = {sc["id"]: sc["name"] for sc in loopback_scenarios(args.scale)}
    lines = [f"# Engine benchmark — {stamp}", "",
             "Generated by `poc/bench/run.sh`. Medians of the successful runs; "
             "MB/s is 10^6 bytes per second (`bytes / wall`). CPU is user+sys of the engine "
             "process (Swift: a delta inside the hosted test process). See the README for caveats.", ""]
    lines += ["| | |", "|---|---|"] + [f"| {k} | {v} |" for k, v in env.items()] + [""]
    for n in notes:
        lines.append(f"- {n}")
    if notes:
        lines.append("")

    order = []
    for r in runs:
        if r["scenario"] not in order:
            order.append(r["scenario"])
    for scn in order:
        rs = [r for r in runs if r["scenario"] == scn]
        title = names.get(scn) or ("Bonding" if scn == "e" else f"Internet (HTTPS): {scn}")
        lines += [f"## {scn}. {title}", "",
                  "| Engine | OK runs | SHA-256 | MB/s | Wall (s) | CPU user+sys (ms) | Peak RSS (MB) | Splits |",
                  "|---|---|---|---|---|---|---|---|"]
        for eng in engines:
            er = [r for r in rs if r["engine"] == eng]
            ok = [r for r in er if "error" not in r]
            if not er:
                continue
            if not ok:
                lines.append(f"| {eng} | 0/{len(er)} | — | — | — | — | — | — |")
                continue
            mbs = median([r["bytes"] / r["wall_ms"] * 1000 / 1e6 for r in ok])
            wall = median([r["wall_ms"] / 1000 for r in ok])
            cpu = median([r["cpu_user_ms"] + r["cpu_sys_ms"] for r in ok])
            rss = median([r["peak_rss_kb"] / 1024 for r in ok])
            splits = median([r.get("splits") for r in ok])
            verify = ok[0].get("verify")
            sha = "all match" if all(r.get("sha_ok") for r in ok) else "MISMATCH"
            if verify == "cross-engine" and sha == "all match":
                sha = "all match (cross-engine)"
            lines.append(f"| {eng} | {len(ok)}/{len(er)} | {sha} | {mbs:,.1f} | {wall:,.2f} | {cpu:,.0f} | "
                         f"{rss:,.1f} | {'' if splits is None else f'{splits:g}'} |")
        errs = [r for r in rs if "error" in r]
        for r in errs:
            lines.append(f"\n- {r['engine']} run {r['run']} failed: `{r['error'][:300]}`")
        lines.append("")
    for scn, why in skipped.items():
        lines += [f"## {scn}. Bonding", "", why, ""]
    lines += ["## Raw runs", "", f"All runs as JSON: [`{os.path.basename(json_path)}`]({os.path.basename(json_path)}).", ""]
    with open(md_path, "w") as f:
        f.write("\n".join(lines))
    log(f"Wrote {md_path} and {json_path}")


if __name__ == "__main__":
    main()
