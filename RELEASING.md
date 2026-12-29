# Releasing

Public builds come only from the [release workflow](.github/workflows/release.yml). It runs on GitHub's own Macs and signs ad hoc, so a build can't say who made it. Never publish a build from your own Mac: it may be signed with a personal certificate, and a certificate names a person.

## Make a release

1. Set the new version in `VERSION`, commit, push, and wait until CI is green.
2. Tag it. The tag's message becomes the release notes, so write it for users. The tag must be `v` followed by what's in `VERSION`, or the workflow stops.

   ```bash
   git tag -a "v$(cat VERSION)"
   ```

   ```bash
   git push origin "v$(cat VERSION)"
   ```

3. The workflow runs the tests, builds `SSHine-<version>.dmg` with a SHA-256 checksum, checks it with `scripts/check-release.sh`, and publishes both.
4. Download the DMG from the release page and open the app once, as a user would.

If the workflow fails before it publishes, nothing is public yet. Fix the problem, delete the tag here and on GitHub, and tag again. Once a version has been published, leave its tag alone and release a new version instead.

## What the check refuses

`scripts/check-release.sh` stops the release if a program in it is signed with any certificate, has a team, has a broken signature, or contains a path to someone's home folder. It never prints the certificate's name, because logs on GitHub are public.

## Why it isn't notarised

Notarising needs a paid Apple Developer account and a Developer ID certificate, and that certificate shows its owner's name to everyone who downloads the app. SSHine's author wants to stay private, so releases are signed ad hoc, and the [README](README.md#install) explains how to open the app the first time.

To switch one day, for example with an organisation's account:

1. Store the certificate and an App Store Connect API key as secrets of a protected GitHub environment.
2. In the workflow, import the certificate into a temporary keychain and set `SIGN_IDENTITY` to its name. `scripts/build-app.sh` already adds the timestamp and hardened runtime that notarising needs.
3. After `scripts/make-dmg.sh`, sign the DMG, send it with `xcrun notarytool submit --wait`, and run `xcrun stapler staple`. Then make the checksum again, because stapling changes the file.
4. Change `scripts/check-release.sh` to expect exactly that certificate instead of none.
