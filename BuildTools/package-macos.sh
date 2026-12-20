#!/bin/bash
# Package an already signed Universal app. Public distribution is an explicit opt-in.
set -euo pipefail
app="${1:?pass the path to fmusic.app}"
output="${2:-build/Release}"
mode="${3:-test}"
case "$mode" in
  test) ;;
  public) : "${DEVELOPER_ID:?missing Developer ID identity}" "${NOTARY_PROFILE:?missing notarytool Keychain profile}" ;;
  *) echo "Expected test or public" >&2; exit 1 ;;
esac
codesign --verify --strict --deep "$app"
verify_universal() {
  # Also catch dynamic private API resolution, which does not appear in otool -L.
  if [[ "$mode" == public ]]; then
    if LC_ALL=C grep -aEq 'MediaRemote[.]framework|MRMediaRemoteSet' "$1"; then
      echo "Compatibility media publisher must be disabled for distribution: $1" >&2
      exit 1
    else
      local result=$?
      [[ "$result" == 1 ]] || exit "$result"
    fi
  fi
  local architectures
  architectures=" $(lipo -archs "$1") "
  if [[ "$architectures" != *" arm64 "* || "$architectures" != *" x86_64 "* ]]; then
    echo "Missing architecture in $1 ($architectures)" >&2
    exit 1
  fi
}
verify_universal "$app/Contents/MacOS/fmusic"
for framework in "$app"/Contents/Frameworks/*.framework; do
  [[ -d "$framework" ]] || continue
  name=$(basename "$framework" .framework)
  verify_universal "$framework/$name"
done
info="$app/Contents/Info.plist"
version=$(plutil -extract CFBundleShortVersionString raw "$info")
build=$(plutil -extract CFBundleVersion raw "$info")
[[ "$version" =~ ^[0-9.]+$ && "$build" =~ ^[0-9]+$ ]]
mkdir -p "$output"
work=$(mktemp -d "${TMPDIR:-/tmp}/fmusic-package.XXXXXXXX")
stage="$work/image"
mkdir "$stage"
ditto "$app" "$stage/fmusic.app"
repo=$(cd "$(dirname "$0")/.." && pwd)
cp "$repo/LICENSE" "$repo/THIRD_PARTY_NOTICES.txt" "$stage/"
ln -s /Applications "$stage/Applications"
file="fmusic-$version-$build-universal-$mode.dmg"
if [[ "$mode" == public ]]; then
  codesign -dv --verbose=4 "$stage/fmusic.app" 2>&1 | grep 'Authority=Developer ID Application:'
  codesign -dv --verbose=4 "$stage/fmusic.app" 2>&1 | grep 'flags=.*runtime'
fi
hdiutil create -volname "fmusic" -srcfolder "$stage" -format UDZO "$work/$file"
if [[ "$mode" == public ]]; then
  codesign --timestamp --sign "$DEVELOPER_ID" "$work/$file"
  xcrun notarytool submit "$work/$file" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$work/$file"
  xcrun stapler validate "$work/$file"
fi
hdiutil verify "$work/$file"
mv "$work/$file" "$output/$file"
(cd "$output" && shasum -a 256 "$file" > "$file.sha256" && shasum -a 256 -c "$file.sha256")
echo "DMG: $output/$file"
