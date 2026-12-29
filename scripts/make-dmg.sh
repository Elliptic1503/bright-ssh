#!/bin/bash
# Packs "build/SSHine.app" into a disk image with a SHA-256 checksum next to it.
set -euo pipefail
cd "$(dirname "$0")/../build"
name="SSHine-$(cat ../VERSION).dmg"
stage="$(mktemp -d)"; trap 'rm -rf "$stage"' EXIT
ditto SSHine.app "$stage/SSHine.app"
ln -s /Applications "$stage/Applications"
rm -f "$name" "$name.sha256"
hdiutil create -quiet -volname SSHine -srcfolder "$stage" -fs HFS+ -format UDZO "$name"
shasum -a 256 "$name" | tee "$name.sha256"
