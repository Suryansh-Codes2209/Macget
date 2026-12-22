#!/bin/bash
# Builds the Rust download engine (engine/macget-ffi) as a static library for
# the app to link: engine/target/xcode/libmacget_ffi.a
#
# Run by the "Build Rust engine" phase in Macget.xcodeproj; also works by hand.
#   scripts/build-engine.sh           build
#   scripts/build-engine.sh --check   only check that cargo can be found
#
# Always a release build, even for Debug app builds: the engine is unusably
# slow without optimisation, and a build with nothing to do takes a moment.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# Xcode started from the Dock doesn't see the shell's PATH.
if ! command -v cargo >/dev/null 2>&1; then
  for DIR in "${CARGO_HOME:-$HOME/.cargo}/bin" /opt/homebrew/opt/rustup/bin /usr/local/opt/rustup/bin \
             "${RUSTUP_HOME:-$HOME/.rustup}"/toolchains/stable-*/bin; do
    if [[ -x "$DIR/cargo" ]]; then
      export PATH="$DIR:$PATH"
      break
    fi
  done
fi
if ! command -v cargo >/dev/null 2>&1; then
  # "error:" makes Xcode show the line in the issue navigator.
  echo "error: Rust is needed to build MacGet's download engine. Install it from https://rustup.rs, then build again." >&2
  exit 1
fi
if [[ "${1:-}" == "--check" ]]; then
  cargo --version
  exit 0
fi

# Without this, ring's assembly targets the build machine's macOS and the
# linker warns.
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-26.4}"
# Line tables make the archive about 80 MB, and the app never uses them.
export CARGO_PROFILE_RELEASE_DEBUG=0
# A target directory of its own: the settings above differ from a plain
# `cargo build`, so sharing one would rebuild everything on each switch.
export CARGO_TARGET_DIR="$ROOT/engine/target/xcode-build"

OUT_DIR="$ROOT/engine/target/xcode"
OUT="$OUT_DIR/libmacget_ffi.a"
mkdir -p "$OUT_DIR"

cd "$ROOT/engine"
SLICES=()
for ARCH in ${ARCHS:-$(uname -m)}; do
  case "$ARCH" in
    arm64) TARGET=aarch64-apple-darwin ;;
    x86_64) TARGET=x86_64-apple-darwin ;;
    *) echo "error: no Rust target for architecture $ARCH" >&2; exit 1 ;;
  esac
  if ! cargo build --release --locked -p macget-ffi --target "$TARGET"; then
    echo "error: building the Rust engine for $ARCH failed (if the target is missing: rustup target add $TARGET)" >&2
    exit 1
  fi
  SLICES+=("$CARGO_TARGET_DIR/$TARGET/release/libmacget_ffi.a")
done

# Unique, because two Xcode builds can run this at once.
NEW="$(mktemp "$OUT_DIR/.libmacget_ffi.XXXXXX")"
trap 'rm -f "$NEW"' EXIT
if [[ ${#SLICES[@]} -eq 1 ]]; then
  cp "${SLICES[0]}" "$NEW"
else
  lipo -create "${SLICES[@]}" -output "$NEW"
fi
# Leave an unchanged library alone, so Xcode doesn't relink the app.
if ! cmp -s "$NEW" "$OUT"; then
  chmod 644 "$NEW"
  mv "$NEW" "$OUT"
fi
