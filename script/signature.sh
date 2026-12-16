# Sourced by the scripts that prepare a release.

signature_value() {
  codesign -dvv "$1" 2>&1 | sed -n "s/^$2=//p" | head -1
}

# An ad-hoc copy opens on the Mac that built it, but its power mode helper has no team to
# trust and other Macs refuse it. Every part must carry the same Apple team.
require_release_signature() {
  local app="$1" team part
  codesign --verify --deep --strict "$app" || return 1
  team="$(signature_value "$app" TeamIdentifier)"
  if [[ ! "$team" =~ ^[A-Z0-9]{10}$ ]]; then
    echo "$app is not signed with an Apple certificate and cannot be released." >&2
    echo "Set TRIORING_SIGN_IDENTITY, then run script/build_and_run.sh --build-only again." >&2
    return 1
  fi
  for part in Contents/Helpers/TrioRingPowerHelper Contents/Frameworks/Sparkle.framework; do
    if [[ "$(signature_value "$app/$part" TeamIdentifier)" != "$team" ]]; then
      echo "$part is not signed by team $team." >&2
      return 1
    fi
  done
  if [[ "$(signature_value "$app" Authority)" != "Developer ID Application:"* ]]; then
    echo "Note: this is not a Developer ID signature. macOS can block the first manual install." >&2
  fi
}
