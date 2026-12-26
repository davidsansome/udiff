#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_NAME=$'\xce\xbcdiff.app' # U+03BC (Greek small letter mu)
APP_DIR="$DIST_DIR/$APP_NAME"
INSTALL=false

for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=true ;;
  esac
done

echo "Building μdiff (release)..."
cd "$ROOT_DIR"
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/udiff"

echo "Bundling $APP_DIR..."
rm -rf "$DIST_DIR/udiff.app" "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/udiff"
chmod +x "$APP_DIR/Contents/MacOS/udiff"

ICON_SRC="$ROOT_DIR/Resources/AppIcon.png"
if [ ! -f "$ICON_SRC" ]; then
  echo "Error: missing app icon source at $ICON_SRC" >&2
  exit 1
fi

echo "Generating AppIcon.icns..."
ICONSET_DIR="$DIST_DIR/AppIcon.iconset"
rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"
for size in 16 32 128 256 512; do
  size2x=$((size * 2))
  sips -z "$size" "$size" "$ICON_SRC" --out "$ICONSET_DIR/icon_${size}x${size}.png" >/dev/null
  sips -z "$size2x" "$size2x" "$ICON_SRC" --out "$ICONSET_DIR/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET_DIR" -o "$APP_DIR/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET_DIR"

cat > "$APP_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>μdiff</string>
    <key>CFBundleExecutable</key>
    <string>udiff</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.udiff.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>μdiff</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>LSEnvironment</key>
    <dict>
        <key>UDIFF_LS_LAUNCH</key>
        <string>1</string>
    </dict>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Patch / Diff File</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>CFBundleTypeExtensions</key>
            <array>
                <string>diff</string>
                <string>patch</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST

echo "Built $APP_DIR"

if [ "$INSTALL" = true ]; then
  TARGET_APP="/Applications/$APP_NAME"
  STAGE_APP="/Applications/.${APP_NAME}.staging.$$"
  TMP_LINK="$HOME/.local/bin/.udiff-link.tmp.$$"
  cleanup_staging() {
    rm -rf "$STAGE_APP" "$TMP_LINK"
  }
  trap cleanup_staging EXIT

  echo "Installing $TARGET_APP..."
  rm -rf "$STAGE_APP"
  cp -R "$APP_DIR" "$STAGE_APP"

  if [ -e "$TARGET_APP" ]; then
    # Atomically swap the staged bundle with the installed bundle via macOS renamex_np(RENAME_SWAP)
    # so /Applications/μdiff.app is never missing or partially written during replacement.
    python3 - "$STAGE_APP" "$TARGET_APP" <<'PY'
import ctypes, os, sys

src, dst = sys.argv[1].encode("utf-8"), sys.argv[2].encode("utf-8")
libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
libc.renamex_np.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
libc.renamex_np.restype = ctypes.c_int

RENAME_SWAP = 0x00000002
if libc.renamex_np(src, dst, RENAME_SWAP) != 0:
    err = ctypes.get_errno()
    raise OSError(err, os.strerror(err))
PY
    rm -rf "$STAGE_APP"
  else
    mv "$STAGE_APP" "$TARGET_APP"
  fi

  rm -rf /Applications/udiff.app
  # Nudge Finder/Dock to refresh the cached app icon
  touch "$TARGET_APP"

  echo "Installing CLI symlinks at ~/.local/bin/{μdiff,µdiff,udiff}..."
  mkdir -p "$HOME/.local/bin"
  TARGET_BIN="$TARGET_APP/Contents/MacOS/udiff"
  # U+03BC (Greek small letter mu), U+00B5 (micro sign / Option+M), and ASCII fallback.
  # Remove any stale U+00B5 entry first so case-insensitive APFS keeps the U+03BC name
  # (APFS case-folding maps U+00B5 -> U+03BC automatically; case-sensitive volumes get both).
  rm -f "$HOME/.local/bin/"$'\xc2\xb5diff' "$HOME/.local/bin/"$'\xce\xbcdiff'
  ln -s "$TARGET_BIN" "$HOME/.local/bin/"$'\xce\xbcdiff'
  if [ ! -e "$HOME/.local/bin/"$'\xc2\xb5diff' ]; then
    ln -s "$TARGET_BIN" "$HOME/.local/bin/"$'\xc2\xb5diff'
  fi
  # Atomically replace ~/.local/bin/udiff (used by MCP configs) so respawn never hits ENOENT.
  rm -f "$TMP_LINK"
  ln -s "$TARGET_BIN" "$TMP_LINK"
  mv -f "$TMP_LINK" "$HOME/.local/bin/udiff"

  echo "Installing agent skill for Antigravity & Claude Code..."
  for SKILL_DIR in "$HOME/.gemini/config/skills/udiff" "$HOME/.claude/skills/udiff"; do
    # A linked skill is managed somewhere else, such as a dotfiles repo, so don't overwrite it.
    if [ -L "$SKILL_DIR" ] || [ -L "$SKILL_DIR/SKILL.md" ]; then
      echo "Skipping $SKILL_DIR: it's a link"
      continue
    fi
    mkdir -p "$SKILL_DIR"
    cp "$ROOT_DIR/skills/udiff/SKILL.md" "$SKILL_DIR/SKILL.md"
  done

  echo "Installed!"
fi
