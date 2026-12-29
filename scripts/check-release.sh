#!/bin/bash
# Fails if a build isn't fit to publish: it must be signed ad hoc and must not say who built it.
#   scripts/check-release.sh <SSHine.app or .dmg>
set -euo pipefail
fail() { echo "Don't publish this: $1" >&2; exit 1; }
root="${1:?Which app or disk image?}"
[[ -e "$root" ]] || fail "$root doesn't exist."

if [[ "$root" == *.dmg ]]; then
  mount="$(mktemp -d)"
  trap 'hdiutil detach -quiet "$mount"; rmdir "$mount"' EXIT
  hdiutil attach -quiet -readonly -nobrowse -mountpoint "$mount" "$root"
  root="$mount"
fi

programs=0
while IFS= read -r -d '' file; do
  [[ "$(file -b "$file")" == *Mach-O* ]] || continue
  programs=$((programs + 1)); name="$(basename "$file")"
  signature="$(codesign --display --verbose=4 "$file" 2>&1)"
  # The certificate's name isn't printed, because logs on GitHub are public.
  if grep -q '^Authority=' <<< "$signature"; then fail "$name is signed with a certificate, which names a person."; fi
  grep -qx 'Signature=adhoc' <<< "$signature" || fail "$name isn't signed ad hoc."
  grep -qx 'TeamIdentifier=not set' <<< "$signature" || fail "the signature of $name has a team."
  codesign --verify --strict "$file" || fail "the signature of $name is broken."
done < <(find "$root" -type f -print0)
(( programs >= 2 )) || fail "the app or its password helper is missing."

# Any home folder counts, so nobody's username has to be written here. "runner" is GitHub's build machine.
others="$(LC_ALL=C grep -raohE '/Users/[A-Za-z0-9._-]+' "$root" | grep -vcx '/Users/runner' || true)"
(( others == 0 )) || fail "it contains $others paths to someone's home folder."
echo "Fit to publish: $programs programs signed ad hoc, no certificate, no home folder."
