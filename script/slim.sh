# Sourced by the scripts that build the app and prepare a release.

# Every executable and library in the app, symbolic links left out.
app_binaries() {
  local file
  while IFS= read -r file; do
    if lipo -archs "$file" >/dev/null 2>&1; then echo "$file"; fi
  done < <(find "$1/Contents" -type f -perm +111)
}

# Leaves out what never runs on the Macs this app is for: the symbol tables of our own binaries,
# and the headers and the other processor's half of Sparkle. Sign the app afterwards.
slim_app() {
  local app="$1" framework="$1/Contents/Frameworks/Sparkle.framework" arch file part
  arch="$(lipo -archs "$app/Contents/MacOS/TrioRing")"
  for part in Headers PrivateHeaders Modules; do
    rm -rf -- "${framework:?}/$part" "${framework:?}/Versions/B/$part"
  done
  while IFS= read -r file; do
    [[ "$(lipo -archs "$file")" == "$arch" ]] || lipo "$file" -thin "$arch" -output "$file"
  done < <(app_binaries "$app")
  strip -rSTx "$app/Contents/MacOS/TrioRing" "$app/Contents/Helpers/TrioRingPowerHelper"
}

# Without this check a change to the build could make the download three times as large unnoticed.
require_slim_app() {
  local app="$1" arch file count
  arch="$(lipo -archs "$app/Contents/MacOS/TrioRing")"
  while IFS= read -r file; do
    if [[ "$(lipo -archs "$file")" != "$arch" ]]; then
      echo "$file has code for other processors than $arch." >&2
      return 1
    fi
  done < <(app_binaries "$app")
  for file in Contents/MacOS/TrioRing Contents/Helpers/TrioRingPowerHelper; do
    # nm also lists every function of a stripped file, without its name. The full table has 55,000.
    count="$(nm -U "$app/$file" 2>/dev/null | grep -vc '<redacted function')" || true
    if (( count > 2000 )); then
      echo "$file still has $count symbols." >&2
      return 1
    fi
  done
  if [[ -e "$app/Contents/Frameworks/Sparkle.framework/Headers" ]]; then
    echo "Sparkle still has its headers." >&2
    return 1
  fi
}
