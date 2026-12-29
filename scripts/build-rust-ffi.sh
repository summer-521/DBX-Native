#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
RUST_DIR="$ROOT_DIR/rust"
GEN_DIR="$ROOT_DIR/macos/Generated"
PROFILE="${1:-debug}"

if [ -x "$HOME/.cargo/bin/cargo" ]; then
  export PATH="$HOME/.cargo/bin:$PATH"
elif ! command -v cargo >/dev/null 2>&1; then
  export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"
fi

if ! command -v cargo >/dev/null 2>&1; then
  echo "Error: cargo not found. Install Rust first: brew install rust"
  exit 1
fi

export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"

echo "==> Building dbx-ffi ($PROFILE, MACOSX_DEPLOYMENT_TARGET=$MACOSX_DEPLOYMENT_TARGET)..."
cd "$RUST_DIR"
if [ "$PROFILE" = "release" ]; then
  cargo build --release -p dbx-ffi
  LIB_PATH="$RUST_DIR/target/release/libdbx_ffi.dylib"
  BINDGEN_BIN="$RUST_DIR/target/release/uniffi-bindgen"
else
  cargo build -p dbx-ffi
  LIB_PATH="$RUST_DIR/target/debug/libdbx_ffi.dylib"
  BINDGEN_BIN="$RUST_DIR/target/debug/uniffi-bindgen"
fi

echo "==> Setting @rpath install name on libdbx_ffi.dylib..."
install_name_tool -id @rpath/libdbx_ffi.dylib "$LIB_PATH"

echo "==> Generating UniFFI Swift bindings..."
mkdir -p "$GEN_DIR"
"$BINDGEN_BIN" generate \
  --library "$LIB_PATH" \
  --language swift \
  --out-dir "$GEN_DIR"

echo "==> Syncing bindings into SwiftPM targets..."
mkdir -p "$ROOT_DIR/macos/Sources/CdbxFFI/include" "$ROOT_DIR/macos/Sources/DBXFFI"
cp "$GEN_DIR/dbx_ffiFFI.h" "$ROOT_DIR/macos/Sources/CdbxFFI/include/dbx_ffiFFI.h"
cp "$GEN_DIR/dbx_ffiFFI.modulemap" "$ROOT_DIR/macos/Sources/CdbxFFI/include/module.modulemap"
cp "$GEN_DIR/dbx_ffi.swift" "$ROOT_DIR/macos/Sources/DBXFFI/dbx_ffi.swift"

if command -v xcodebuild >/dev/null 2>&1; then
  "$ROOT_DIR/scripts/build-xcframework.sh" "$PROFILE" --skip-cargo
fi

echo "==> Done! Ready to build macos/ with SwiftPM or Xcode."
