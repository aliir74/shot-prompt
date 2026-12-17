#!/bin/sh
# Use the release version when packaging and the nearest tag for local builds.
set -eu
out=${1:?usage: scripts/write-mac-info.sh output.plist [version]}
version=${2:-}
if [ -z "$version" ]; then
  tag=$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || echo v0.0.0)
  version=${tag#v}
fi
cp Apps/macOS/Info.plist "$out"
for key in CFBundleShortVersionString CFBundleVersion; do
  plutil -replace "$key" -string "$version" "$out"
  test "$(plutil -extract "$key" raw "$out")" = "$version"
done
