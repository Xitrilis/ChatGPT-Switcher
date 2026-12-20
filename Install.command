#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")"
ROOT="$PWD"
SUPPORT="$HOME/Library/Application Support/ChatGPT Switcher"
APPS="$HOME/Applications"
APP="$APPS/ChatGPT Switcher.app"
DESKTOP="$HOME/Desktop"
LOG="$SUPPORT/install.log"
STAGE=""
REPLACE_PENDING=0
LSREGISTER='/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister'
cleanup() {
  if [ -n "$STAGE" ] && [ -d "$STAGE" ]; then
    if [ "$REPLACE_PENDING" -eq 1 ] && [ -d "$STAGE/previous.app" ]; then
      echo 'Restoring the previous app (account data unchanged).'
      if [ -e "$APP" ]; then mv "$APP" "$STAGE/failed.app" || return; fi
      if ! mv "$STAGE/previous.app" "$APP"; then
        echo "Could not restore automatically. Previous app remains at $STAGE/previous.app"
        return
      fi
      if [ -x "$LSREGISTER" ]; then "$LSREGISTER" -f "$APP" || true; fi
    fi
    /bin/rm -rf "$STAGE"
  fi
}
trap cleanup EXIT
trap 'printf "\nInstallation failed. See the error above.\nBuild log: %s\n" "$LOG"; read -r -p "Press Enter to close... " || true' ERR
printf '\nChatGPT Switcher 0.3.12 - local installer\n\n'
if [ "$(uname -s)" != Darwin ]; then echo 'This installer must be run on macOS.'; exit 1; fi
MAJOR="$(sw_vers -productVersion | cut -d. -f1)"
if [ "$MAJOR" -lt 14 ]; then echo 'macOS 14 Sonoma or newer is required.'; exit 1; fi
if ! /usr/bin/xcode-select -p >/dev/null 2>&1 || ! /usr/bin/xcrun --find swiftc >/dev/null 2>&1; then
  echo 'Install Apple Command Line Tools first: xcode-select --install'
  exit 1
fi
if /usr/bin/pgrep -x Switcher >/dev/null 2>&1; then
  echo 'Quit ChatGPT Switcher (Cmd+Q) before installing or updating.'; exit 1
fi
mkdir -p "$SUPPORT" "$APPS" "$DESKTOP"
chmod 700 "$SUPPORT"
# Compile before dependency downloads, so SDK issues fail early. Keep a log
# with toolchain diagnostics (no account data) for troubleshooting.
printf '[1/4] Compiling native macOS app...\n'
STAGE="$(mktemp -d "$APPS/.switcher-build.XXXXXX")"
BUILD="$STAGE/ChatGPT Switcher.app"
mkdir -p "$BUILD/Contents/MacOS" "$BUILD/Contents/Resources"
{
  printf 'ChatGPT Switcher 0.3.12\n'
  /usr/bin/sw_vers
  printf 'Architecture: %s\n' "$(uname -m)"
  printf 'Developer directory: %s\n' "$(/usr/bin/xcode-select -p)"
  /usr/bin/xcrun swiftc --version
  printf 'macOS SDK: %s\n' "$(/usr/bin/xcrun --sdk macosx --show-sdk-version)"
  /usr/bin/xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 -O \
    -sdk "$(/usr/bin/xcrun --sdk macosx --show-sdk-path)" \
    -target "$(uname -m)-apple-macosx14.0" \
    -framework AppKit -framework SwiftUI -framework Security -framework ApplicationServices -framework CoreServices \
    "$ROOT/src/Switcher.swift" -o "$BUILD/Contents/MacOS/Switcher"
} 2>&1 | tee "$LOG"
cp "$ROOT/src/Info.plist" "$BUILD/Contents/Info.plist"
cp "$ROOT/src/browser.py" "$BUILD/Contents/Resources/browser.py"
if [ -d "$ROOT/src/Switcher.iconset" ]; then
  /usr/bin/iconutil -c icns "$ROOT/src/Switcher.iconset" -o "$BUILD/Contents/Resources/Switcher.icns"
fi
/usr/bin/plutil -lint "$BUILD/Contents/Info.plist"
/usr/bin/codesign --force --sign - "$BUILD"
/usr/bin/codesign --verify --strict "$BUILD"
printf '[2/4] Checking browser dependencies (reusing previous installation)...\n'
PY="$SUPPORT/venv/bin/python3"
# Reuse a working private Python environment, even if the user's PATH changed.
if [ ! -x "$PY" ] || ! "$PY" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)' >/dev/null 2>&1; then
  if ! command -v python3 >/dev/null 2>&1 || ! python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)'; then
    echo 'Install Python 3.10+ first (python.org or Homebrew: brew install python).'
    exit 1
  fi
  python3 -m venv "$SUPPORT/venv"
fi
# Keep a working Playwright installation unchanged. Download only when needed.
if ! "$PY" -c 'from importlib.metadata import version; from playwright.async_api import async_playwright; v=version("playwright").split("."); assert int(v[0]) == 1 and int(v[1]) >= 55' >/dev/null 2>&1; then
  "$PY" -m pip --disable-pip-version-check install 'playwright>=1.55,<2'
fi
PLAYWRIGHT_BROWSERS_PATH="$SUPPORT/browsers" "$PY" -m playwright install chromium
printf '[3/4] Installing app and creating desktop shortcut...\n'
# Back up ONLY the app bundle, not secrets or profiles. Keep its original
# path, identity, preferences and Keychain service. Roll back on failure.
if [ -e "$APP" ]; then
  /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP" "$STAGE/previous-app.zip"
  mv "$STAGE/previous-app.zip" "$SUPPORT/previous-app.zip"
  REPLACE_PENDING=1
  mv "$APP" "$STAGE/previous.app"
fi
mv "$BUILD" "$APP"
LINK="$DESKTOP/ChatGPT Switcher.app"
if [ -L "$LINK" ]; then
  if [ "$(readlink "$LINK")" != "$APP" ]; then echo "Existing desktop link left untouched: $LINK"; fi
elif [ ! -e "$LINK" ]; then
  ln -s "$APP" "$LINK"
else
  echo "Desktop shortcut not replaced: $LINK already exists."
fi
if [ -x "$LSREGISTER" ]; then "$LSREGISTER" -f "$APP" || true; fi
printf '[4/4] Opening ChatGPT Switcher...\n'
/usr/bin/open "$APP"
# open only confirms LaunchServices accepted the request. Also look for the
# process; this does not assert that login or any UI interaction succeeded.
RUNNING=0
for attempt in 1 2 3 4 5 6 7 8 9 10; do
  if /usr/bin/pgrep -x Switcher >/dev/null 2>&1; then RUNNING=1; break; fi
  sleep 1
done
printf '\nInstalled: %s\nDesktop: %s\nBuild log: %s\n' "$APP" "$LINK" "$LOG"
if [ "$RUNNING" -eq 1 ]; then
  REPLACE_PENDING=0
  echo 'Switcher process detected. Account data has not been changed.'
  echo 'Browser choices and default browser unchanged.'
else
  echo 'Switcher process was not detected. The previous app will be restored if this was an update.'
  exit 1
fi
