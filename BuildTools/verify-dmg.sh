#!/bin/bash
# Install a read-only mounted image into a fresh directory, never /Applications.
set -euo pipefail
file="${1:?pass DMG path}"
expected="${2:?pass build number}"
dir=$(cd "$(dirname "$file")" && pwd)
name=$(basename "$file")
(cd "$dir" && shasum -a 256 -c "$name.sha256")
hdiutil verify "$file" >/dev/null
work=$(mktemp -d /private/tmp/fmusic-install.XXXXXXXX)
mount="$work/volume"
mkdir "$mount"
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mount" "$file" >/dev/null
trap 'hdiutil detach "$mount" >/dev/null' EXIT
app="$work/fmusic.app"
ditto "$mount/fmusic.app" "$app"
test -s "$mount/LICENSE"
test -s "$mount/THIRD_PARTY_NOTICES.txt"
codesign --verify --strict --deep "$app"
info="$app/Contents/Info.plist"
test "$(plutil -extract CFBundleVersion raw "$info")" = "$expected"
test "$(plutil -extract CFBundleIconName raw "$info")" = WaveformIcon
resources="$app/Contents/Resources"
test -s "$resources/WaveformIcon.icns"
for version in 49 50 51; do
  test -s "$resources/FmusicKit_fmusicKit.bundle/Contents/Resources/fmusic.momd/fmusic v$version.mom"
done
exe="$app/Contents/MacOS/fmusic"
archs=" $(lipo -archs "$exe") "
[[ "$archs" == *" arm64 "* && "$archs" == *" x86_64 "* ]]
if LC_ALL=C grep -aEq 'MediaRemote[.]framework|MRMediaRemoteSet' "$exe"; then
  echo 'Private media publisher detected' >&2
  exit 1
else
  result=$?
  [[ "$result" == 1 ]] || exit "$result"
fi
echo "Verified build $expected at $app"
