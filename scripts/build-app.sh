#!/bin/bash
# Builds and signs "build/Bright SSH.app".
#   scripts/build-app.sh [release|debug]
# Signs ad hoc unless SIGN_IDENTITY is set, in the environment or in an
# untracked .signing file. A real identity keeps Keychain and Local Network
# permission across rebuilds.
set -euo pipefail
cd "$(dirname "$0")/.."

config="${1:-release}"
if [[ -z "${SIGN_IDENTITY:-}" && -f .signing ]]; then source .signing; fi
identity="${SIGN_IDENTITY:--}"
version="$(cat VERSION)"
build="$(git rev-list --count HEAD 2>/dev/null || echo 1)"

swift build -c "$config" --arch arm64
bin="$(swift build -c "$config" --arch arm64 --show-bin-path)"

app="build/Bright SSH.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
cp "$bin/BrightSSH" "$app/Contents/MacOS/BrightSSH"
cp "$bin/bright-ssh-askpass" "$app/Contents/Helpers/bright-ssh-askpass"
if [[ "$config" == release ]]; then strip -rSTx "$app/Contents/MacOS/BrightSSH" "$app/Contents/Helpers/bright-ssh-askpass"; fi
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cp LICENSE "$app/Contents/Resources/LICENSE.txt"
cp Resources/Acknowledgements.txt "$app/Contents/Resources/Acknowledgements.txt"
plutil -replace CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$build" "$app/Contents/Info.plist"

sign=(codesign --force --options runtime --sign "$identity")
if [[ "$identity" == Developer\ ID* ]]; then sign+=(--timestamp); else sign+=(--timestamp=none); fi
# The helper is signed first, because the app's signature covers it.
"${sign[@]}" "$app/Contents/Helpers/bright-ssh-askpass"
"${sign[@]}" "$app"
codesign --verify --strict "$app"

echo "Built $app $version ($build), $(du -sk "$app" | cut -f1) KB, signed with: ${identity/#-/ad hoc}"
