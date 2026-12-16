#!/usr/bin/env bash
# Fills Casks/shotprompt.rb with a release's version and checksum into
# dist/shotprompt.rb, then pushes it to the tap (aliir74/homebrew-tap).
#   scripts/publish-cask.sh <version> <dmg>
# NO_PUSH=1 only writes dist/shotprompt.rb. TAP_REMOTE overrides the tap URL.
set -euo pipefail
VERSION="$1" DMG="$2"
TAP="${TAP_REMOTE:-git@github.com:aliir74/homebrew-tap.git}"
SHA="$(shasum -a 256 "$DMG" | cut -d' ' -f1)"

mkdir -p dist
{
  echo "# Written by shot-prompt's release workflow (scripts/publish-cask.sh); don't edit by hand."
  sed -e '/^#/d' \
      -e "s/^  version \".*\"/  version \"$VERSION\"/" \
      -e "s/^  sha256 \".*\"/  sha256 \"$SHA\"/" Casks/shotprompt.rb
} > dist/shotprompt.rb
grep -qx "  version \"$VERSION\"" dist/shotprompt.rb
grep -qx "  sha256 \"$SHA\"" dist/shotprompt.rb
[ "${NO_PUSH:-}" = 1 ] && exit 0

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
git clone -q --depth 1 "$TAP" "$WORK"
mkdir -p "$WORK/Casks"
cp dist/shotprompt.rb "$WORK/Casks/shotprompt.rb"
cd "$WORK"
git add Casks/shotprompt.rb
if git diff --cached --quiet; then
  echo "The tap already has shotprompt $VERSION."
  exit 0
fi
git -c user.name="${TAP_COMMIT_NAME:-github-actions[bot]}" \
    -c user.email="${TAP_COMMIT_EMAIL:-41898183+github-actions[bot]@users.noreply.github.com}" \
    commit -qm "shotprompt $VERSION"
git push -q origin HEAD
echo "Pushed shotprompt $VERSION to the tap."
