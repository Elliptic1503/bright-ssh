# Bright SSH

Native SSH manager for Apple silicon Macs. Swift 6, SwiftUI, AppKit where SwiftUI falls short. macOS 26 or later, arm64 only.

## Commands
- `swift test`: all tests. `swift test --filter CatalogTests` runs one suite.
- `scripts/build-app.sh [release|debug]`: builds and signs `build/Bright SSH.app`.
- `scripts/demo.sh [extra servers]`: runs the app against made-up servers on localhost.

## Layout
- `Sources/BrightCore`: all logic, no UI. New logic goes here, with tests.
- `Sources/BrightSSH`: the app.
- `Tests/IntegrationTests`: uses a throwaway sshd on localhost.

## Rules
- Every connection goes through `/usr/bin/ssh`. No SSH libraries.
- SwiftTerm, pinned to an exact version, is the only direct dependency allowed. Ask before adding another.
- Never read, change or connect with the real `~/.ssh` in development. ssh ignores `$HOME`, so pass `-F` and `UserKnownHostsFile`, and run the app with `--ssh-dir`. A config with a `ProxyJump` must set `UserKnownHostsFile` itself: ssh doesn't pass options on to the jump host's ssh.
- Treat hostnames, settings and server output as untrusted. Build argument lists, never shell strings. Check names with `InputCheck`, and put `--` before the host.
- Never accept or replace a host key automatically.
- Secrets never go in arguments, environment variables, temporary files or logs.
- Never put real hostnames, addresses, usernames or signing identities in the repo. Use `example.org` and `192.0.2.0/24`.
- SSH Pilot is a reference for behaviour only. Don't read or copy its source, so the MIT licence stays clean.
- UK English in the UI and docs. No telemetry.
- Online checks default to 5 minutes. More often can trigger fail2ban.
