#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
用法: ./scripts/build-xcframework.sh [debug|release] [--arch <arm64|x86_64>] [--universal] [--skip-cargo]

  debug|release          Rust 构建配置，默认 debug
  --arch <arm64|x86_64>  指定单一目标架构（用于分开发布 arm64 / x86_64）
  --universal            同时编译 arm64 与 x86_64 并合并为 Universal XCFramework
  --skip-cargo           跳过 cargo 编译与 UniFFI 绑定生成，直接复用已有静态库打包 XCFramework
  -h, --help             显示此帮助
EOF
}

PROFILE="debug"
TARGET_ARCH=""
UNIVERSAL=0
SKIP_CARGO=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    debug|release) PROFILE="$1"; shift ;;
    --arch)
      TARGET_ARCH="${2:-}"
      if [ "$TARGET_ARCH" != "arm64" ] && [ "$TARGET_ARCH" != "x86_64" ]; then
        echo "错误: --arch 仅支持 arm64 或 x86_64（收到: $TARGET_ARCH）" >&2
        exit 2
      fi
      shift 2
      ;;
    --universal) UNIVERSAL=1; shift ;;
    --skip-cargo) SKIP_CARGO=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "未知参数: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
RUST_DIR="$ROOT_DIR/rust"
GEN_DIR="$ROOT_DIR/macos/Generated"
HEADERS_DIR="$ROOT_DIR/macos/Sources/CdbxFFI/include"
OUT_DIR="$ROOT_DIR/macos/Frameworks"
XCFRAMEWORK_PATH="$OUT_DIR/dbx_ffi.xcframework"

if [ -x "$HOME/.cargo/bin/cargo" ]; then
  export PATH="$HOME/.cargo/bin:$PATH"
elif ! command -v cargo >/dev/null 2>&1; then
  export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"
fi

if [ "$SKIP_CARGO" -eq 0 ]; then
  if ! command -v cargo >/dev/null 2>&1; then
    echo "Error: cargo not found. Install Rust first: brew install rust" >&2
    exit 1
  fi

  CARGO_ARGS=(-p dbx-ffi)
  if [ "$PROFILE" = "release" ]; then
    CARGO_ARGS=(--release "${CARGO_ARGS[@]}")
  fi

  cd "$RUST_DIR"
  HOST_ARCH="$(uname -m)"
  if [ "$UNIVERSAL" -eq 1 ]; then
    echo "==> Building dbx-ffi ($PROFILE, universal: arm64 + x86_64, macOS $MACOSX_DEPLOYMENT_TARGET+)..."
    cargo build "${CARGO_ARGS[@]}" --target aarch64-apple-darwin
    cargo build "${CARGO_ARGS[@]}" --target x86_64-apple-darwin
    cargo build "${CARGO_ARGS[@]}" --bin uniffi-bindgen

    if [ "$HOST_ARCH" = "arm64" ]; then
      BINDGEN_LIB="$RUST_DIR/target/aarch64-apple-darwin/$PROFILE/libdbx_ffi.dylib"
    else
      BINDGEN_LIB="$RUST_DIR/target/x86_64-apple-darwin/$PROFILE/libdbx_ffi.dylib"
    fi
    BINDGEN_BIN="$RUST_DIR/target/$PROFILE/uniffi-bindgen"
  elif [ -n "$TARGET_ARCH" ] && [ "$TARGET_ARCH" != "$HOST_ARCH" ]; then
    RUST_TRIPLE="x86_64-apple-darwin"
    if [ "$TARGET_ARCH" = "arm64" ]; then
      RUST_TRIPLE="aarch64-apple-darwin"
    fi
    echo "==> Cross-building dbx-ffi ($PROFILE, target: $RUST_TRIPLE, macOS $MACOSX_DEPLOYMENT_TARGET+)..."
    cargo build "${CARGO_ARGS[@]}" --target "$RUST_TRIPLE"
    # Bindgen runs on host; reuse host dylib or build it if missing
    if [ ! -f "$RUST_DIR/target/$PROFILE/libdbx_ffi.dylib" ]; then
      cargo build "${CARGO_ARGS[@]}"
    fi
    cargo build "${CARGO_ARGS[@]}" --bin uniffi-bindgen
    BINDGEN_LIB="$RUST_DIR/target/$PROFILE/libdbx_ffi.dylib"
    BINDGEN_BIN="$RUST_DIR/target/$PROFILE/uniffi-bindgen"
  else
    echo "==> Building dbx-ffi ($PROFILE, arch: $HOST_ARCH, macOS $MACOSX_DEPLOYMENT_TARGET+)..."
    cargo build "${CARGO_ARGS[@]}"
    BINDGEN_LIB="$RUST_DIR/target/$PROFILE/libdbx_ffi.dylib"
    BINDGEN_BIN="$RUST_DIR/target/$PROFILE/uniffi-bindgen"
  fi

  echo "==> Generating UniFFI Swift bindings..."
  mkdir -p "$GEN_DIR" "$HEADERS_DIR" "$ROOT_DIR/macos/Sources/DBXFFI"
  "$BINDGEN_BIN" generate \
    --library "$BINDGEN_LIB" \
    --language swift \
    --out-dir "$GEN_DIR"

  cp "$GEN_DIR/dbx_ffiFFI.h" "$HEADERS_DIR/dbx_ffiFFI.h"
  cp "$GEN_DIR/dbx_ffiFFI.modulemap" "$HEADERS_DIR/module.modulemap"
  cp "$GEN_DIR/dbx_ffi.swift" "$ROOT_DIR/macos/Sources/DBXFFI/dbx_ffi.swift"
fi

if [ ! -f "$HEADERS_DIR/dbx_ffiFFI.h" ] || [ ! -f "$HEADERS_DIR/module.modulemap" ]; then
  echo "Error: missing UniFFI C headers in $HEADERS_DIR" >&2
  exit 1
fi

TMP_STAGE="$(mktemp -d "${TMPDIR:-/tmp}/dbx-xcfw.XXXXXX")"
trap 'rm -rf "$TMP_STAGE"' EXIT

HOST_ARCH="$(uname -m)"
if [ "$UNIVERSAL" -eq 1 ]; then
  ARM_LIB="$RUST_DIR/target/aarch64-apple-darwin/$PROFILE/libdbx_ffi.a"
  X86_LIB="$RUST_DIR/target/x86_64-apple-darwin/$PROFILE/libdbx_ffi.a"
  if [ ! -f "$ARM_LIB" ] || [ ! -f "$X86_LIB" ]; then
    echo "Error: universal static libraries not found ($ARM_LIB / $X86_LIB)" >&2
    exit 1
  fi
  STATIC_LIB="$TMP_STAGE/libdbx_ffi.a"
  echo "==> Creating universal static library via lipo..."
  lipo -create "$ARM_LIB" "$X86_LIB" -output "$STATIC_LIB"
elif [ -n "$TARGET_ARCH" ] && [ "$TARGET_ARCH" != "$HOST_ARCH" ]; then
  RUST_TRIPLE="x86_64-apple-darwin"
  if [ "$TARGET_ARCH" = "arm64" ]; then
    RUST_TRIPLE="aarch64-apple-darwin"
  fi
  STATIC_LIB="$RUST_DIR/target/$RUST_TRIPLE/$PROFILE/libdbx_ffi.a"
  if [ ! -f "$STATIC_LIB" ]; then
    echo "Error: static library not found at $STATIC_LIB" >&2
    exit 1
  fi
else
  STATIC_LIB="$RUST_DIR/target/$PROFILE/libdbx_ffi.a"
  if [ ! -f "$STATIC_LIB" ]; then
    echo "Error: static library not found at $STATIC_LIB" >&2
    exit 1
  fi
fi

mkdir -p "$TMP_STAGE/headers" "$OUT_DIR"
cp "$HEADERS_DIR/dbx_ffiFFI.h" "$TMP_STAGE/headers/dbx_ffiFFI.h"

echo "==> Packaging $XCFRAMEWORK_PATH ($PROFILE)..."
rm -rf "$XCFRAMEWORK_PATH"
xcodebuild -create-xcframework \
  -library "$STATIC_LIB" \
  -headers "$TMP_STAGE/headers" \
  -output "$XCFRAMEWORK_PATH"

echo "==> Done: $XCFRAMEWORK_PATH"
