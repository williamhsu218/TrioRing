#!/usr/bin/env bash
# Releases the version in Resources/Info.plist. "build" keeps everything on this Mac.
# "publish" asks first, and can be run again if it stopped halfway.
set -euo pipefail

usage() {
  cat >&2 <<'TEXT'
usage: script/release.sh version <x.y.z>   write a new version and build number to Info.plist
       script/release.sh build             test, build, sign, package and try out the committed version
       script/release.sh publish [--yes]   push, create the GitHub release and offer the update

dist/notes-<version>.md says what changed. Its first line is also the title of the release.
TRIORING_SIGN_IDENTITY selects the certificate; by default it is the one of the installed app.
TRIORING_COMMIT_TRAILER is added to the commit message, for example a Co-Authored-By line.
TEXT
  exit 2
}
fail() { echo "error: $*" >&2; exit 1; }
step() { echo "==> $*"; }

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$PROJECT_DIR"
source script/signature.sh
PLIST=Resources/Info.plist
BUNDLE_ID=com.willhsu.ring-a-bar
INSTALLED=/Applications/TrioRing.app
SPARKLE_BIN="$PROJECT_DIR/.build/artifacts/sparkle/Sparkle/bin"
plist_value() { /usr/libexec/PlistBuddy -c "Print $1" "${2:-$PLIST}"; }
VERSION="$(plist_value CFBundleShortVersionString)"
BUILD="$(plist_value CFBundleVersion)"
DMG="dist/TrioRing-$VERSION-arm64.dmg"
NOTES="dist/notes-$VERSION.md"
# The commit that the disk image was built from.
BUILT_FROM="dist/TrioRing-$VERSION.commit"

WORK="$(mktemp -d)"
TRIAL_PID=""
cleanup() {
  [[ -z "$TRIAL_PID" ]] || kill "$TRIAL_PID" 2>/dev/null || true
  hdiutil detach "$WORK/image" >/dev/null 2>&1 || true
  rm -rf -- "${WORK:?}"
}
trap cleanup EXIT

require_clean_main() {
  [[ "$(git branch --show-current)" == main ]] || fail "Releases are made from main."
  git diff --quiet HEAD -- || fail "Commit or put aside the changed files first."
  git fetch --quiet origin
  git merge-base --is-ancestor origin/main HEAD || fail "origin/main has commits that are missing here."
}

require_notes() {
  [[ -f "$NOTES" ]] && grep -q '[^[:space:]]' "$NOTES" || fail "Describe the changes in $NOTES first."
}

set_version() {
  local next="${1:-}"
  [[ "$next" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || usage
  [[ "$next" != "$VERSION" && "$(printf '%s\n' "$VERSION" "$next" | sort -V | tail -1)" == "$next" ]] \
    || fail "$next is not newer than $VERSION."
  # Edit the two lines only. plutil would rewrite the whole file.
  sed -i '' -e "/<key>CFBundleShortVersionString<\/key>/{n;s/>$VERSION</>$next</;}" \
    -e "/<key>CFBundleVersion<\/key>/{n;s/>$BUILD</>$((BUILD + 1))</;}" "$PLIST"
  [[ "$(plist_value CFBundleShortVersionString)" == "$next" && "$(plist_value CFBundleVersion)" == "$((BUILD + 1))" ]] \
    || fail "Info.plist could not be updated."
  echo "TrioRing $next, build $((BUILD + 1))"
}

signing_identity() {
  local name
  if [[ -n "${TRIORING_SIGN_IDENTITY:-}" ]]; then echo "$TRIORING_SIGN_IDENTITY"; return; fi
  [[ -d "$INSTALLED" ]] || fail "Set TRIORING_SIGN_IDENTITY; there is no installed TrioRing to take it from."
  name="$(signature_value "$INSTALLED" Authority)"
  security find-identity -v -p codesigning | awk -v name="\"$name\"" 'index($0, name) { print $2; exit }'
}

# A copy under another identifier cannot touch the settings or the helper of the installed app.
try_out() {
  local app="$WORK/TrioRing.app" id="$BUNDLE_ID.selftest"
  ditto "$1" "$app"
  plutil -replace CFBundleIdentifier -string "$id" "$app/Contents/Info.plist"
  codesign --force --sign "$2" --timestamp=none --entitlements Resources/TrioRing.entitlements "$app" 2>/dev/null
  "$app/Contents/MacOS/TrioRing" >/dev/null 2>&1 &
  TRIAL_PID=$!
  sleep 8
  kill -0 "$TRIAL_PID" 2>/dev/null || fail "The packaged app stopped within 8 seconds."
  kill "$TRIAL_PID"
  wait "$TRIAL_PID" 2>/dev/null || true
  TRIAL_PID=""
  defaults delete "$id" >/dev/null 2>&1 || true
  rm -rf -- ~/Library/{Caches,HTTPStorages}/"$id" ~/Library/Preferences/"$id".plist
}

build() {
  require_clean_main
  require_notes
  [[ -z "$(git ls-remote --tags origin "refs/tags/v$VERSION")" ]] || fail "v$VERSION is already released."
  local identity requirement
  identity="$(signing_identity)"
  [[ -n "$identity" ]] || fail "The certificate of the installed TrioRing is not in the keychain."

  step "Testing"
  swift test
  step "Building TrioRing $VERSION ($BUILD)"
  TRIORING_SIGN_IDENTITY="$identity" ./script/build_and_run.sh --build-only
  ./script/package.sh
  step "Checking the disk image"
  mkdir "$WORK/image"
  hdiutil attach -nobrowse -readonly -mountpoint "$WORK/image" "$DMG" >/dev/null
  local app="$WORK/image/TrioRing.app"
  require_release_signature "$app"
  [[ "$(plist_value CFBundleShortVersionString "$app/Contents/Info.plist")" == "$VERSION" \
    && "$(plist_value CFBundleVersion "$app/Contents/Info.plist")" == "$BUILD" ]] || fail "The disk image has another version."
  if [[ -d "$INSTALLED" ]]; then
    # The power mode helper and the permissions of existing users depend on this.
    requirement="$(codesign -d -r- "$INSTALLED" 2>/dev/null | sed -n 's/^designated => //p')"
    codesign --verify -R="$requirement" "$app" || fail "The signature differs from the installed TrioRing."
  fi
  step "Trying out a copy for 8 seconds"
  try_out "$app" "$identity"
  git rev-parse HEAD > "$BUILT_FROM"
  shasum -a 256 "$DMG"
  echo "Ready. Nothing has been published. Next: script/release.sh publish"
}

publish() {
  require_clean_main
  require_notes
  [[ -f "$DMG" && -f "$BUILT_FROM" ]] || fail "Run script/release.sh build first."
  local repository commit title feed offered previous
  commit="$(cat "$BUILT_FROM")"
  # After a run that stopped halfway, only the commit with the update feed may follow.
  git merge-base --is-ancestor "$commit" HEAD \
    && git diff --quiet "$commit" HEAD -- . ':!README.md' ':!updates/appcast.xml' \
    || fail "The sources changed after the disk image was built. Run script/release.sh build again."
  repository="$(gh repo view --json nameWithOwner --jq .nameWithOwner)"
  title="$(grep -m1 '[^[:space:]]' "$NOTES")"
  title="TrioRing $VERSION · ${title%。}"
  if [[ "${1:-}" != --yes ]]; then
    read -r -p "Publish \"$title\" to $repository? [y/N] " answer
    [[ "$answer" == [yY] ]] || fail "Not published."
  fi

  step "Pushing main"
  git push --quiet origin main
  if gh release view "v$VERSION" >/dev/null 2>&1; then
    step "v$VERSION already exists"
  else
    step "Creating the release"
    { cat "$NOTES"; echo; cat script/release_footer.md; } > "$WORK/release.md"
    gh release create "v$VERSION" "$DMG" --target "$commit" --title "$title" --notes-file "$WORK/release.md" --latest
  fi
  curl -fsSL -o "$WORK/public.dmg" "https://github.com/$repository/releases/download/v$VERSION/$(basename "$DMG")"
  cmp "$WORK/public.dmg" "$DMG" || fail "The public download differs from $DMG."

  if ! grep -q "<sparkle:shortVersionString>$VERSION<" updates/appcast.xml; then
    step "Offering the update"
    ./script/make_appcast.sh "$SPARKLE_BIN" "$DMG" "$NOTES" > "$WORK/appcast.xml"
    "$SPARKLE_BIN/sign_update" --account "$BUNDLE_ID" --verify "$WORK/appcast.xml"
    previous="$(sed -nE 's/.*TrioRing-([0-9.]+)-arm64\.dmg.*/\1/p' README.md | head -1)"
    [[ -n "$previous" ]] || fail "README.md has no download link to update."
    cp "$WORK/appcast.xml" updates/appcast.xml
    sed -i '' "s/${previous//./\\.}/$VERSION/g" README.md
    git add README.md updates/appcast.xml
    git commit --quiet -m "Offer TrioRing $VERSION through Sparkle and the README" \
      ${TRIORING_COMMIT_TRAILER:+-m "$TRIORING_COMMIT_TRAILER"}
  fi
  git push --quiet origin main

  step "Waiting for the public update feed"
  feed="$(plist_value SUFeedURL)"
  offered=""
  for _ in {1..60}; do
    if curl -fsSL -o "$WORK/live.xml" "$feed" && cmp -s "$WORK/live.xml" updates/appcast.xml; then offered=1; break; fi
    sleep 10
  done
  [[ -n "$offered" ]] || fail "The public feed still has an older version. Run this again later."
  "$SPARKLE_BIN/sign_update" --account "$BUNDLE_ID" --verify "$WORK/live.xml"
  echo "Published https://github.com/$repository/releases/tag/v$VERSION"
  echo "CI is still running: gh run list --limit 2"
}

case "${1:-}" in
  version) set_version "${2:-}" ;;
  build) build ;;
  publish) publish "${2:-}" ;;
  *) usage ;;
esac
