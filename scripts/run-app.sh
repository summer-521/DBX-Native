#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MACOS_DIR="$ROOT_DIR/macos"
APP_BUNDLE="$MACOS_DIR/DBX Native.app"
BIN_SRC="$MACOS_DIR/.build/debug/DBXNative"
DYLIB_SRC="$ROOT_DIR/rust/target/debug/libdbx_ffi.dylib"

echo "==> Building DBXNative..."
CLANG_MODULE_CACHE_PATH=/tmp/clang-module-cache TMPDIR=/tmp \
  swift build --package-path "$MACOS_DIR" --scratch-path "$MACOS_DIR/.build" --disable-sandbox

echo "==> Packaging DBX Native.app (zh-Hans localization)..."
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

# Add @executable_path/../Frameworks rpath so the .app bundle is self-contained
install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP_BUNDLE/Contents/MacOS/DBXNative" 2>/dev/null || true

cat > "$APP_BUNDLE/Contents/Info.plist" << 'EOF'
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
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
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

echo "==> Packaged & signed: $APP_BUNDLE"

if [ "${1:-}" != "--build-only" ]; then
  open "$APP_BUNDLE"
fi
