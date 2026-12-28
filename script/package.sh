#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_DIR/script/signature.sh"
source "$PROJECT_DIR/script/slim.sh"
APP_BUNDLE="$PROJECT_DIR/dist/TrioRing.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP_BUNDLE/Contents/Info.plist")"
require_release_signature "$APP_BUNDLE"
require_slim_app "$APP_BUNDLE"
# The symbols belong to this build only, so they are kept next to its disk image.
binary_id() { dwarfdump --uuid "$1" | awk '{ print $2 }'; }
SYMBOLS="$PROJECT_DIR/dist/TrioRing.dSYM"
[[ -d "$SYMBOLS" && "$(binary_id "$SYMBOLS")" == "$(binary_id "$APP_BUNDLE/Contents/MacOS/TrioRing")" ]] \
  || { echo "$SYMBOLS does not belong to the app. Run script/build_and_run.sh --build-only again." >&2; exit 1; }
STAGING_DIR="$(mktemp -d "$PROJECT_DIR/dist/.dmg.XXXXXX")"
trap 'rm -rf "$STAGING_DIR"' EXIT
ditto "$APP_BUNDLE" "$STAGING_DIR/TrioRing.app"
ln -s /Applications "$STAGING_DIR/Applications"
hdiutil create -volname "TrioRing $VERSION" -srcfolder "$STAGING_DIR" -ov -format ULMO "$PROJECT_DIR/dist/TrioRing-$VERSION-arm64.dmg"
rm -rf -- "$PROJECT_DIR/dist/TrioRing-$VERSION.dSYM"
ditto "$SYMBOLS" "$PROJECT_DIR/dist/TrioRing-$VERSION.dSYM"
