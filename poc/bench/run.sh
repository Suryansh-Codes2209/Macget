#!/usr/bin/env bash
# Builds the Rust POC and the Swift test bundle, then runs every
# scenario x engine x run. See README.md. Extra arguments go to bench.py, e.g.
#   ./run.sh --runs 1 --scenarios a --scale 0.05     # quick smoke test
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
WORK="${MACGET_BENCH_WORK:-${TMPDIR:-/tmp}/macget-bench}"
DERIVED="$WORK/DerivedData"
mkdir -p "$WORK"

# cargo is not on PATH in non-interactive shells with Homebrew rustup.
TOOLCHAIN="$HOME/.rustup/toolchains/stable-aarch64-apple-darwin/bin"
if ! command -v cargo >/dev/null 2>&1 && [ -x "$TOOLCHAIN/cargo" ]; then
    export PATH="$TOOLCHAIN:$PATH"
fi
# xcodebuild needs full Xcode, not the Command Line Tools.
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

echo "==> Building Rust engine and bench server (release)" >&2
(cd "$REPO/poc/rust-engine" && cargo build --release --quiet)

echo "==> Building Macget + MacgetTests for testing" >&2
xcodebuild build-for-testing -project "$REPO/Macget.xcodeproj" -scheme Macget \
    -destination 'platform=macOS' -derivedDataPath "$DERIVED" -quiet >&2

command -v aria2c >/dev/null || { echo "aria2c not found (brew install aria2)" >&2; exit 1; }

exec python3 "$HERE/bench.py" --work "$WORK" --derived "$DERIVED" "$@"
