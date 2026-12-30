#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
用法: ./scripts/run-app.sh [--release] [--build-only]

  --release      使用 Release 优化构建（需先运行 ./scripts/build-rust-ffi.sh release）
  --build-only   仅构建并打包，不启动应用
  -h, --help     显示此帮助
EOF
}

PROFILE="debug"
BUILD_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --release) PROFILE="release" ;;
    --build-only) BUILD_ONLY=1 ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "未知参数: $arg" >&2
      usage >&2
      exit 2
      ;;
  esac
done

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MACOS_DIR="$ROOT_DIR/macos"
APP_BUNDLE="$MACOS_DIR/DBX Native.app"
BIN_SRC="$MACOS_DIR/.build/$PROFILE/DBXNative"
DYLIB_SRC="$ROOT_DIR/rust/target/$PROFILE/libdbx_ffi.dylib"
APP_VERSION="${DBX_VERSION:-0.1.0}"
APP_BUILD="${DBX_BUILD_NUMBER:-1}"

if [ ! -f "$DYLIB_SRC" ]; then
  echo "未找到 Rust 动态库: $DYLIB_SRC" >&2
  echo "请先运行: ./scripts/build-rust-ffi.sh $PROFILE" >&2
  exit 1
fi

SDK_VERSION="$(xcrun --show-sdk-version 2>/dev/null || echo 14.0)"
echo "==> Building DBXNative ($PROFILE, minos 14.0, sdk $SDK_VERSION)..."
CLANG_MODULE_CACHE_PATH=/tmp/clang-module-cache TMPDIR=/tmp \
  swift build --package-path "$MACOS_DIR" --configuration "$PROFILE" \
    --scratch-path "$MACOS_DIR/.build" --disable-sandbox \
    -Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker "$SDK_VERSION"

echo "==> Packaging DBX Native.app ($PROFILE, zh-Hans localization)..."
rm -rf "$APP_BUNDLE"
mkdir -p \
  "$APP_BUNDLE/Contents/MacOS" \
  "$APP_BUNDLE/Contents/Frameworks" \
  "$APP_BUNDLE/Contents/Resources/zh-Hans.lproj"

cp "$BIN_SRC" "$APP_BUNDLE/Contents/MacOS/DBXNative"
cp "$DYLIB_SRC" "$APP_BUNDLE/Contents/Frameworks/libdbx_ffi.dylib"
if [ -f "$MACOS_DIR/Resources/AppIcon.icns" ]; then
  cp "$MACOS_DIR/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

# Remove build-machine rpaths so the bundle always loads its embedded Rust library.
BIN_DEST="$APP_BUNDLE/Contents/MacOS/DBXNative"
while IFS= read -r rpath; do
  case "$rpath" in
    "$ROOT_DIR"/*)
      install_name_tool -delete_rpath "$rpath" "$BIN_DEST"
      ;;
  esac
done < <(otool -l "$BIN_DEST" | awk '
  /cmd LC_RPATH/ { in_rpath=1; next }
  in_rpath && /path / {
    sub(/^[[:space:]]*path /, "")
    sub(/ \(offset [0-9]+\)$/, "")
    print
    in_rpath=0
  }
')
install_name_tool -add_rpath "@executable_path/../Frameworks" "$BIN_DEST"

cat > "$APP_BUNDLE/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>zh-Hans</string>
    </array>
    <key>CFBundleDisplayName</key>
    <string>DBX Native</string>
    <key>CFBundleName</key>
    <string>DBX Native</string>
    <key>CFBundleExecutable</key>
    <string>DBXNative</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.dbx.native</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_BUILD}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

# Re-sign after install_name_tool (required on Apple Silicon)
codesign --force --deep --sign - "$APP_BUNDLE"
touch "$APP_BUNDLE"

echo "==> Packaged & signed ($PROFILE): $APP_BUNDLE"

if [ "$BUILD_ONLY" -eq 0 ]; then
  open "$APP_BUNDLE"
fi
