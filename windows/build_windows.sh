#!/bin/bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"
OUT_EXE="$ROOT/GalaxyBudsFlasher-Windows-x64.exe"

if [ ! -f "$ROOT/Resources/buds_patches.bdsp" ]; then
  echo "ERROR: Missing $ROOT/Resources/buds_patches.bdsp" >&2
  exit 1
fi

cd "$DIR"

echo "[1/3] Running Rust host unit tests (CRC16, SPP, 6-model bit-exact .bdsp parity)..."
cargo test -- --nocapture

echo "[2/3] Cross-compiling standalone Windows x64 executable (x86_64-pc-windows-gnu)..."
mkdir -p "$DIR/.cargo"
cat > "$DIR/.cargo/config.toml" <<'CFG'
[target.x86_64-pc-windows-gnu]
linker = "x86_64-w64-mingw32-gcc"
ar = "x86_64-w64-mingw32-ar"
CFG

cargo build --release --target x86_64-pc-windows-gnu

echo "[3/3] Copying standalone Windows executable..."
cp "$DIR/target/x86_64-pc-windows-gnu/release/galaxy-buds-flasher-win.exe" "$OUT_EXE"
file "$OUT_EXE"
ls -lh "$OUT_EXE"
echo "WINDOWS BUILD OK -> $OUT_EXE"
