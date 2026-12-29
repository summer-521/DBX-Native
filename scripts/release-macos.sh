#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
用法: ./scripts/release-macos.sh [选项]

本地命令行一键构建、签名、公证、打包并可选发布 GitHub Release（基于 Xcode 项目 + XCFramework）。

选项:
  --version <ver>           应用版本号（如 0.1.6，默认 0.1.0 或 $DBX_VERSION）
  --build-number <num>      构建号（默认按 major*10000+minor*100+patch 自动计算，如 0.1.6 -> 106；也可用 $DBX_BUILD_NUMBER）
  --arch <arm64|x86_64>     指定单一目标架构（用于 arm64 / x86_64 分开发布，默认本机架构）
  --universal               编译 arm64 + x86_64 通用二进制（默认仅本机架构）
  --skip-rust               跳过 Rust XCFramework 编译（复用已有 macos/Frameworks/dbx_ffi.xcframework）
  --skip-appcast            跳过 Sparkle EdDSA 签名与 appcast.xml 生成
  --sparkle-bin <dir>       指定 Sparkle 工具目录（含 sign_update，默认自动从 SPM/DerivedData 查找）
  --team-id <id>            Apple Developer Team ID（也可用 $DBX_TEAM_ID；提供后启用 Developer ID 签名）
  --sign-identity <name>    签名证书名（默认 "Developer ID Application"，也可用 $DBX_SIGN_IDENTITY）
  --notary-profile <name>   xcrun notarytool 的 keychain profile 名（也可用 $DBX_NOTARY_PROFILE；提供后自动公证+装订）
  --publish                 通过 gh CLI 自动创建/上传 GitHub Release（tag 为 v<version>）
  --notes-file <path>       指定更新日志 Markdown 文件作为 GitHub Release 正文（别名 --changelog，也可用 $DBX_NOTES_FILE；不传则自动生成）
  --draft                   与 --publish 联用，创建为 Draft Release
  --prerelease              与 --publish 联用，标记为 Pre-release
  -h, --help                显示此帮助

示例:
  # 1. 本机自用包（ad-hoc 签名，无需开发者账号）
  ./scripts/release-macos.sh --version 0.1.5

  # 2. 正式签名 + 公证 + 生成分发 ZIP
  ./scripts/release-macos.sh \
    --version 0.1.5 \
    --team-id ABCDE12345 \
    --notary-profile DBX-Notary

  # 3. 正式签名 + 公证 + 附带更新日志自动发布 GitHub Release
  ./scripts/release-macos.sh \
    --version 0.1.5 \
    --team-id ABCDE12345 \
    --notary-profile DBX-Notary \
    --notes-file ./CHANGELOG-0.1.5.md \
    --publish
EOF
}

APP_VERSION="${DBX_VERSION:-0.1.0}"
APP_BUILD="${DBX_BUILD_NUMBER:-}"
TARGET_ARCH=""
UNIVERSAL=0
SKIP_RUST=0
SKIP_APPCAST=0
SPARKLE_BIN="${SPARKLE_BIN:-}"
TEAM_ID="${DBX_TEAM_ID:-}"
SIGN_IDENTITY="${DBX_SIGN_IDENTITY:-Developer ID Application}"
NOTARY_PROFILE="${DBX_NOTARY_PROFILE:-}"
NOTES_FILE="${DBX_NOTES_FILE:-}"
PUBLISH=0
IS_DRAFT=0
IS_PRERELEASE=0

export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --version)
      APP_VERSION="${2#v}"
      shift 2
      ;;
    --build-number)
      APP_BUILD="$2"
      shift 2
      ;;
    --arch)
      TARGET_ARCH="${2:-}"
      if [ "$TARGET_ARCH" != "arm64" ] && [ "$TARGET_ARCH" != "x86_64" ]; then
        echo "Error: --arch 仅支持 arm64 或 x86_64（收到: $TARGET_ARCH）" >&2
        exit 2
      fi
      shift 2
      ;;
    --universal)
      UNIVERSAL=1
      shift
      ;;
    --skip-rust)
      SKIP_RUST=1
      shift
      ;;
    --skip-appcast)
      SKIP_APPCAST=1
      shift
      ;;
    --sparkle-bin)
      SPARKLE_BIN="$2"
      shift 2
      ;;
    --team-id)
      TEAM_ID="$2"
      shift 2
      ;;
    --sign-identity)
      SIGN_IDENTITY="$2"
      shift 2
      ;;
    --notary-profile)
      NOTARY_PROFILE="$2"
      shift 2
      ;;
    --publish)
      PUBLISH=1
      shift
      ;;
    --notes-file|--changelog)
      NOTES_FILE="$2"
      shift 2
      ;;
    --draft)
      IS_DRAFT=1
      shift
      ;;
    --prerelease)
      IS_PRERELEASE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "未知参数: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MACOS_DIR="$ROOT_DIR/macos"
XCODEPROJ="$MACOS_DIR/DBXNative.xcodeproj"
DIST_DIR="$ROOT_DIR/dist"

if [ ! -d "$XCODEPROJ" ]; then
  echo "Error: 未找到 Xcode 工程: $XCODEPROJ" >&2
  exit 1
fi

if [ -n "$NOTARY_PROFILE" ] && [ -z "$TEAM_ID" ]; then
  echo "Error: 启用公证 (--notary-profile) 时必须同时提供 --team-id（或设置 DBX_TEAM_ID）。" >&2
  exit 1
fi

if [ -n "$NOTES_FILE" ] && [ ! -f "$NOTES_FILE" ]; then
  echo "Error: 指定的更新日志文件不存在: $NOTES_FILE" >&2
  exit 1
fi

if [ -z "$APP_BUILD" ]; then
  APP_BUILD="$(python3 - "$APP_VERSION" <<'PY'
import re, sys
ver = sys.argv[1].split("-", 1)[0]
m = re.match(r"^(\d+)\.(\d+)\.(\d+)$", ver)
if m:
    major, minor, patch = map(int, m.groups())
    print(major * 10000 + minor * 100 + patch)
else:
    print(1)
PY
)"
fi

ARCH_LABEL="${TARGET_ARCH:-$(uname -m)}"
if [ "$UNIVERSAL" -eq 1 ]; then
  ARCH_LABEL="universal"
fi

# 1. 构建 Release 版 Rust XCFramework
if [ "$SKIP_RUST" -eq 0 ]; then
  XCFW_ARGS=(release)
  if [ "$UNIVERSAL" -eq 1 ]; then
    XCFW_ARGS+=(--universal)
  elif [ -n "$TARGET_ARCH" ]; then
    XCFW_ARGS+=(--arch "$TARGET_ARCH")
  fi
  "$ROOT_DIR/scripts/build-xcframework.sh" "${XCFW_ARGS[@]}"
fi

if [ ! -d "$MACOS_DIR/Frameworks/dbx_ffi.xcframework" ]; then
  echo "Error: 缺少 $MACOS_DIR/Frameworks/dbx_ffi.xcframework，请先构建 Rust XCFramework。" >&2
  exit 1
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dbx-release.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

ARCHIVE_PATH="$WORK_DIR/DBXNative.xcarchive"
EXPORT_DIR="$WORK_DIR/export"
DERIVED_DATA="$WORK_DIR/DerivedData"

ARCHIVE_CMD=(
  xcodebuild
  -project "$XCODEPROJ"
  -scheme DBXNative
  -configuration Release
  -derivedDataPath "$DERIVED_DATA"
  -archivePath "$ARCHIVE_PATH"
  "MARKETING_VERSION=$APP_VERSION"
  "CURRENT_PROJECT_VERSION=$APP_BUILD"
)

if [ "$UNIVERSAL" -eq 1 ]; then
  ARCHIVE_CMD+=("ARCHS=arm64 x86_64" "ONLY_ACTIVE_ARCH=NO")
elif [ -n "$TARGET_ARCH" ]; then
  ARCHIVE_CMD+=("ARCHS=$TARGET_ARCH" "ONLY_ACTIVE_ARCH=NO")
fi

if [ -n "$TEAM_ID" ]; then
  echo "==> Archiving DBX Native v${APP_VERSION} (${APP_BUILD}) with Developer ID signing (Team: ${TEAM_ID})..."
  ARCHIVE_CMD+=(
    "DEVELOPMENT_TEAM=$TEAM_ID"
    "CODE_SIGN_STYLE=Manual"
    "CODE_SIGN_IDENTITY=$SIGN_IDENTITY"
    "OTHER_CODE_SIGN_FLAGS=--timestamp"
  )
else
  echo "==> Archiving DBX Native v${APP_VERSION} (${APP_BUILD}) with ad-hoc signing..."
  ARCHIVE_CMD+=(
    "CODE_SIGN_IDENTITY=-"
    "CODE_SIGNING_REQUIRED=NO"
    "CODE_SIGNING_ALLOWED=YES"
  )
fi

ARCHIVE_CMD+=(archive)
"${ARCHIVE_CMD[@]}"

# 2. 导出 .app
APP_PATH=""
if [ -n "$TEAM_ID" ]; then
  EXPORT_PLIST="$WORK_DIR/ExportOptions.plist"
  cat > "$EXPORT_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>developer-id</string>
    <key>signingStyle</key>
    <string>manual</string>
    <key>teamID</key>
    <string>${TEAM_ID}</string>
    <key>signingCertificate</key>
    <string>${SIGN_IDENTITY}</string>
</dict>
</plist>
EOF

  echo "==> Exporting signed app..."
  xcodebuild -exportArchive \
    -archivePath "$ARCHIVE_PATH" \
    -exportPath "$EXPORT_DIR" \
    -exportOptionsPlist "$EXPORT_PLIST"

  APP_PATH="$EXPORT_DIR/DBX Native.app"
else
  mkdir -p "$EXPORT_DIR"
  cp -R "$ARCHIVE_PATH/Products/Applications/DBX Native.app" "$EXPORT_DIR/DBX Native.app"
  APP_PATH="$EXPORT_DIR/DBX Native.app"
  codesign --force --deep --sign - "$APP_PATH"
fi

if [ ! -d "$APP_PATH" ]; then
  echo "Error: 导出产物不存在: $APP_PATH" >&2
  exit 1
fi

# 3. 公证 + 装订票据（可选）
if [ -n "$NOTARY_PROFILE" ]; then
  NOTARY_ZIP="$WORK_DIR/DBX-Native-notarize.zip"
  echo "==> Creating archive for Apple notarization..."
  ditto -c -k --norsrc --noextattr --keepParent "$APP_PATH" "$NOTARY_ZIP"

  echo "==> Submitting to Apple Notary Service (profile: $NOTARY_PROFILE)..."
  xcrun notarytool submit "$NOTARY_ZIP" \
    --keychain-profile "$NOTARY_PROFILE" \
    --wait

  echo "==> Stapling notarization ticket..."
  xcrun stapler staple "$APP_PATH"

  echo "==> Verifying signature & Gatekeeper assessment..."
  codesign --verify --deep --strict --verbose=2 "$APP_PATH"
  spctl --assess --type execute --verbose=4 "$APP_PATH"
else
  echo "==> Verifying code signature..."
  codesign --verify --deep --strict "$APP_PATH"
fi

# 4. 生成最终分发包（ZIP + DMG）与 SHA-256
mkdir -p "$DIST_DIR"
ZIP_NAME="DBX-Native-${APP_VERSION}-${ARCH_LABEL}.zip"
ZIP_PATH="$DIST_DIR/$ZIP_NAME"
ZIP_SHA_PATH="$ZIP_PATH.sha256"

DMG_NAME="DBX-Native-${APP_VERSION}-${ARCH_LABEL}.dmg"
DMG_PATH="$DIST_DIR/$DMG_NAME"
DMG_SHA_PATH="$DMG_PATH.sha256"

rm -f "$ZIP_PATH" "$ZIP_SHA_PATH" "$DMG_PATH" "$DMG_SHA_PATH"

echo "==> Packaging $ZIP_PATH..."
ditto -c -k --norsrc --noextattr --keepParent "$APP_PATH" "$ZIP_PATH"
(cd "$DIST_DIR" && shasum -a 256 "$ZIP_NAME" > "${ZIP_NAME}.sha256")

DMG_STAGE="$WORK_DIR/dmg-stage"
mkdir -p "$DMG_STAGE"
cp -R "$APP_PATH" "$DMG_STAGE/DBX Native.app"
ln -s /Applications "$DMG_STAGE/Applications"

echo "==> Creating $DMG_PATH..."
hdiutil create \
  -volname "DBX Native" \
  -srcfolder "$DMG_STAGE" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

if [ -n "$TEAM_ID" ]; then
  echo "==> Signing $DMG_PATH..."
  codesign --force --sign "$SIGN_IDENTITY" --timestamp "$DMG_PATH"
fi

if [ -n "$NOTARY_PROFILE" ]; then
  echo "==> Submitting $DMG_NAME to Apple Notary Service..."
  xcrun notarytool submit "$DMG_PATH" \
    --keychain-profile "$NOTARY_PROFILE" \
    --wait

  echo "==> Stapling notarization ticket to $DMG_NAME..."
  xcrun stapler staple "$DMG_PATH"
  xcrun stapler validate "$DMG_PATH"
fi

(cd "$DIST_DIR" && shasum -a 256 "$DMG_NAME" > "${DMG_NAME}.sha256")

# 4.5 生成 Sparkle appcast（arm64/universal -> appcast.xml；x86_64 -> appcast-x86_64.xml）
if [ "$ARCH_LABEL" = "x86_64" ]; then
  APPCAST_PATH="$DIST_DIR/appcast-x86_64.xml"
else
  APPCAST_PATH="$DIST_DIR/appcast.xml"
fi
HAS_APPCAST=0
rm -f "$APPCAST_PATH"

if [ "$SKIP_APPCAST" -eq 0 ]; then
  SIGN_UPDATE_BIN=""
  if [ -n "$SPARKLE_BIN" ] && [ -x "$SPARKLE_BIN/sign_update" ]; then
    SIGN_UPDATE_BIN="$SPARKLE_BIN/sign_update"
  elif [ -x "$DERIVED_DATA/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update" ]; then
    SIGN_UPDATE_BIN="$DERIVED_DATA/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update"
  elif command -v sign_update >/dev/null 2>&1; then
    SIGN_UPDATE_BIN="$(command -v sign_update)"
  else
    FOUND_BIN="$(find "$HOME/Library/Developer/Xcode/DerivedData" -maxdepth 6 -path "*/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update" -type f 2>/dev/null | head -n 1 || true)"
    if [ -n "$FOUND_BIN" ] && [ -x "$FOUND_BIN" ]; then
      SIGN_UPDATE_BIN="$FOUND_BIN"
    fi
  fi

  if [ -n "$SIGN_UPDATE_BIN" ]; then
    echo "==> Signing $ZIP_NAME with Sparkle EdDSA ($SIGN_UPDATE_BIN)..."
    ED_SIG=""
    if ED_SIG="$("$SIGN_UPDATE_BIN" -p "$ZIP_PATH" 2>/dev/null)" && [ -n "$ED_SIG" ]; then
      ZIP_LEN="$(stat -f%z "$ZIP_PATH")"
      DOWNLOAD_URL="https://github.com/summer-521/DBX-Native/releases/download/v${APP_VERSION}/${ZIP_NAME}"
      python3 - "$APPCAST_PATH" "$APP_VERSION" "$APP_BUILD" "$DOWNLOAD_URL" "$ED_SIG" "$ZIP_LEN" "${NOTES_FILE:-}" <<'PY'
import datetime, email.utils, html, re, sys

out_path, version, build, url, ed_sig, length, notes_file = sys.argv[1:8]
pub_date = email.utils.format_datetime(datetime.datetime.now(datetime.timezone.utc))

def md_to_html(md: str) -> str:
    lines = md.splitlines()
    out = []
    in_list = False
    def inline(text: str) -> str:
        t = html.escape(text)
        t = re.sub(r"`([^`]+)`", r"<code>\1</code>", t)
        t = re.sub(r"\*\*([^*]+)\*\*", r"<strong>\1</strong>", t)
        return t
    for raw in lines:
        line = raw.strip()
        if not line:
            if in_list:
                out.append("</ul>")
                in_list = False
            continue
        if line.startswith("### "):
            if in_list: out.append("</ul>"); in_list = False
            out.append(f"<h4>{inline(line[4:])}</h4>")
        elif line.startswith("## "):
            if in_list: out.append("</ul>"); in_list = False
            out.append(f"<h3>{inline(line[3:])}</h3>")
        elif line.startswith("# "):
            if in_list: out.append("</ul>"); in_list = False
            out.append(f"<h2>{inline(line[2:])}</h2>")
        elif line.startswith("- ") or line.startswith("* "):
            if not in_list:
                out.append("<ul>")
                in_list = True
            out.append(f"<li>{inline(line[2:])}</li>")
        else:
            if in_list: out.append("</ul>"); in_list = False
            out.append(f"<p>{inline(line)}</p>")
    if in_list:
        out.append("</ul>")
    return "\n".join(out)

if notes_file:
    with open(notes_file, "r", encoding="utf-8") as f:
        desc_html = md_to_html(f.read())
else:
    desc_html = f"<p>DBX Native v{html.escape(version)} 更新发布。</p>"

xml = f'''<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>DBX Native Updates</title>
    <link>https://github.com/summer-521/DBX-Native/releases</link>
    <description>DBX Native macOS release feed</description>
    <language>zh-cn</language>
    <item>
      <title>DBX Native v{html.escape(version)}</title>
      <pubDate>{pub_date}</pubDate>
      <sparkle:version>{html.escape(build)}</sparkle:version>
      <sparkle:shortVersionString>{html.escape(version)}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <description><![CDATA[
{desc_html}
      ]]></description>
      <enclosure url="{html.escape(url)}" sparkle:edSignature="{html.escape(ed_sig)}" length="{html.escape(length)}" type="application/octet-stream" />
    </item>
  </channel>
</rss>
'''
with open(out_path, "w", encoding="utf-8") as f:
    f.write(xml)
PY
      HAS_APPCAST=1
      echo "==> Generated $APPCAST_PATH (build $APP_BUILD)"
    else
      if [ "$PUBLISH" -eq 1 ] || [ -n "$TEAM_ID" ]; then
        echo "Error: Sparkle EdDSA 签名失败，请确认本机 Keychain 已导入 Ed25519 私钥（可用 generate_keys 检查）。" >&2
        exit 1
      fi
      echo "Warning: 未找到 Sparkle EdDSA 私钥，已跳过 appcast.xml 生成（本机自用包不受影响）。"
    fi
  else
    if [ "$PUBLISH" -eq 1 ] || [ -n "$TEAM_ID" ]; then
      echo "Error: 未找到 Sparkle sign_update 工具，请传入 --sparkle-bin 或确保 SPM 依赖已解析。" >&2
      exit 1
    fi
    echo "Warning: 未找到 sign_update，已跳过 appcast.xml 生成。"
  fi
fi

if [ "$HAS_APPCAST" -eq 1 ]; then
  ls -lh "$ZIP_PATH" "$ZIP_SHA_PATH" "$DMG_PATH" "$DMG_SHA_PATH" "$APPCAST_PATH"
else
  ls -lh "$ZIP_PATH" "$ZIP_SHA_PATH" "$DMG_PATH" "$DMG_SHA_PATH"
fi
cat "$ZIP_SHA_PATH" "$DMG_SHA_PATH"

# 5. 可选发布 GitHub Release
if [ "$PUBLISH" -eq 1 ]; then
  if ! command -v gh >/dev/null 2>&1; then
    echo "Error: 未找到 gh CLI，无法自动发布 Release。请先安装: brew install gh" >&2
    exit 1
  fi

  TAG_NAME="v${APP_VERSION}"
  UPLOAD_FILES=(
    "$ZIP_PATH" "$ZIP_SHA_PATH"
    "$DMG_PATH" "$DMG_SHA_PATH"
  )
  if [ "$HAS_APPCAST" -eq 1 ]; then
    UPLOAD_FILES+=("$APPCAST_PATH")
  fi

  if gh release view "$TAG_NAME" >/dev/null 2>&1; then
    echo "==> Uploading ${ARCH_LABEL} assets to existing GitHub Release ${TAG_NAME}..."
    gh release upload "$TAG_NAME" "${UPLOAD_FILES[@]}" --clobber
  else
    GH_ARGS=(
      release create "$TAG_NAME"
      "${UPLOAD_FILES[@]}"
      --title "DBX Native ${TAG_NAME}"
    )
    if [ -n "$NOTES_FILE" ]; then
      GH_ARGS+=(--notes-file "$NOTES_FILE")
    else
      GH_ARGS+=(--generate-notes)
    fi
    if [ "$IS_DRAFT" -eq 1 ]; then
      GH_ARGS+=(--draft)
    fi
    if [ "$IS_PRERELEASE" -eq 1 ]; then
      GH_ARGS+=(--prerelease)
    fi

    echo "==> Publishing GitHub Release ${TAG_NAME}..."
    gh "${GH_ARGS[@]}"
  fi
fi

echo "==> Release finished successfully!"
