#!/bin/sh
# Manual release, run on a Mac with gh logged in:   ./scripts/release.sh 0.0.1
#
# Builds a universal (arm64 + x86_64), ad-hoc signed Snapper.app, zips it, packs the Linux
# Quickshell files, writes SHA256SUMS, tags vX.Y.Z, pushes the tag and creates the GitHub release.
set -eu

V="${1:?usage: scripts/release.sh <version>, e.g. 0.0.1}"
TAG="v$V"
cd "$(dirname "$0")/.."

case "$V" in *[!0-9.]* | "" ) echo "version must look like 1.2.3" >&2; exit 1 ;; esac
[ -z "$(git status --porcelain)" ] || { echo "working tree is not clean; commit first" >&2; exit 1; }
[ "$(git rev-parse --abbrev-ref HEAD)" = main ] || { echo "release from main" >&2; exit 1; }
git fetch -q origin main
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || { echo "main is not in sync with origin; push or pull first" >&2; exit 1; }
if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then echo "tag $TAG already exists" >&2; exit 1; fi
gh auth status >/dev/null 2>&1 || { echo "gh is not logged in" >&2; exit 1; }

DIST="dist/$V"
rm -rf "$DIST"
mkdir -p "$DIST"

echo "==> macOS app"
VERSION="$V" UNIVERSAL=1 macos/build.sh
lipo -info macos/build/Snapper.app/Contents/MacOS/Snapper
ditto -c -k --keepParent macos/build/Snapper.app "$DIST/Snapper-$V-macos.zip"

echo "==> Linux files"
tar -czf "$DIST/snapper-$V-linux.tar.gz" -s ",^linux,snapper-$V-linux," linux

(cd "$DIST" && shasum -a 256 -- * > SHA256SUMS)

PREV="$(git describe --tags --abbrev=0 2>/dev/null || true)"
if [ -n "$PREV" ]; then CHANGES="$(git log --format='- %s' "$PREV"..HEAD)"; else CHANGES="- First release."; fi
NOTES="dist/NOTES-$V.md"
cat > "$NOTES" <<EOF
## Changes

$CHANGES

## macOS (15 or newer, Apple Silicon or Intel)

1. Download \`Snapper-$V-macos.zip\`, unzip it and move \`Snapper.app\` to \`/Applications\`.
2. The app is ad-hoc signed, not notarized (no paid Apple developer account), so clear the download quarantine once:
   \`\`\`sh
   xattr -dr com.apple.quarantine /Applications/Snapper.app
   \`\`\`
   (or open it, then System Settings → Privacy & Security → Open Anyway).
3. Open it and allow Screen Recording and notifications. ⌘⇧2 takes a screenshot, ⌃⌘⇧2 records.

Each new version has a new ad-hoc signature, so macOS asks for Screen Recording again after updating.

## Linux (Wayland, Quickshell)

Unpack \`snapper-$V-linux.tar.gz\` and bind \`screenshot\` / \`screenrecord\` to Print / Ctrl+Print. See the README for dependencies and the Nix snippet.

Checksums are in \`SHA256SUMS\`.
EOF

echo "==> tag $TAG and publish"
git tag -a "$TAG" -m "Snapper $V"
git push origin "$TAG"
gh release create "$TAG" "$DIST"/* --title "Snapper $V" --notes-file "$NOTES" --verify-tag
gh release view "$TAG" --json url --jq .url
