# SSHine

Native SSH manager for Apple silicon Macs. Swift 6, SwiftUI, AppKit where SwiftUI falls short. macOS 26 or later, arm64 only.

## Commands
- `swift test`: all tests. `swift test --filter CatalogTests` runs one suite.
- `scripts/build-app.sh [release|debug]`: builds and signs `build/SSHine.app`.
- `scripts/demo.sh [--logins] [extra servers]`: runs the app against made-up servers on localhost. `--logins` adds Docker containers to log in to. `--all` shows every state, with moving numbers: `scripts/demo/all.sh` lists the servers.
- `build/SSHine.app/Contents/MacOS/SSHine --ssh-dir <folder>`: `--print-timings` prints how long the list took, `--offline` pretends that the Mac has no network.
- `scripts/test-containers.sh`: login tests on Debian, Ubuntu and Rocky. Needs Docker, so CI doesn't run them.
- `scripts/check-release.sh <app or dmg>`: fails if a build names a certificate or contains a home folder path. CI and the release workflow run it.
- `scripts/make-dmg.sh`: packs `build/SSHine.app` into a disk image with a checksum. Releases are made as [RELEASING.md](RELEASING.md) says, never from here.

## Layout
- `Sources/SSHineCore`: all logic, no UI. New logic goes here, with tests.
- `Sources/SSHine`: the app. Terminal panes, tabs and splits are in `Terminal/`, live numbers in `Dashboard/`, the file browser in `Files/`, a server's settings in `Inspector.swift`.
- [DESIGN.md](DESIGN.md) says how it should look, behave and sound. Sizes and colours come from `Look.swift`: use those, and `.quiet` instead of `.secondary` for text.
- What's wrong with a server is decided in `Concern.swift`, and the order of the list in `ServerList.swift`. The sidebar, overview and inspector only show it.
- Terminals subclass SwiftTerm's `TerminalView`, not `LocalProcessTerminalView`, because that one hides what's typed from us. Everything typed goes through `PaneTerminalView.deliver`, where broadcast copies it.
- `Sources/SSHineCore/Files`: our own SFTP version 3 client, over `ssh -s host sftp`. Remote names are raw bytes (`RemoteName`), never strings, and show control characters as "�".
- `Sources/Askpass`: the helper ssh runs to ask for a password. It decides nothing: `AskpassServer` in the app does.
- `Sources/SSHineCore/Algorithms.swift`: which key to make for a server, whether a connection is post-quantum, and what to say if ssh and the server have nothing in common.
- `Tests/IntegrationTests`: uses a throwaway sshd on localhost. In a child between `fork` and `exec`, make only plain system calls: even a `for` loop over an array can crash there.

- Tests also run on macOS 26, whose ssh is older. Anything that needs a newer one asks `LocalSSHD.knowsPostQuantumKeys` or `describesConnections` first.
- Don't wait for a `Process` with `waitUntilExit`. It now and then misses the end and hangs for ever.
- Key setup may only run `ssh-copy-id` in the container tests. The sshd on localhost runs as you, so it would change your real `authorized_keys`.

## Drawing
- A SwiftUI animation redraws the window for every frame. For anything that keeps moving, or changes with every sample, use `Drifting`, and don't animate changes too small to see. `symbolEffect` counts too: one repeating symbol cost 13% CPU.
- The server list is only built once the servers have loaded. Filling an empty list in place makes AppKit log a "reentrant operation" warning.
- A toolbar button whose label contains a `Spacer` disappears without a word, and a toolbar item never asks for its size again. For two widths, use two items.
- `.background(colour)` spreads under the sidebar. Give it `ignoresSafeAreaEdges: []`.
- Keep the menus' shape constant: disable items instead of removing them. A shortcut pressed while a menu is rebuilt gets lost.
- Give text with `fixedSize(vertical:)` a minimum width, or the split view measures it with no width at all and pushes the window's contents out at the top.
- Above `Drifting`, read the pointer with `PointerReader`, which doesn't depend on what SwiftUI thinks is underneath.

## Rules
- Every connection goes through `/usr/bin/ssh`. No SSH libraries.
- SwiftTerm, pinned to an exact version, is the only direct dependency allowed. Ask before adding another.
- Never read, change or connect with the real `~/.ssh` in development. ssh ignores `$HOME`, so pass `-F` and `UserKnownHostsFile`, and run the app with `--ssh-dir`. A config with a `ProxyJump` must set `UserKnownHostsFile` itself: ssh doesn't pass options on to the jump host's ssh.
- Treat hostnames, settings and server output as untrusted. Build argument lists, never shell strings. Check names with `InputCheck`, and put `--` before the host.
- Never accept or replace a host key automatically.
- Never choose algorithms for a connection, and never turn old ones back on. ssh's own defaults follow the times, and a list of ours wouldn't.
- Secrets never go in arguments, environment variables, temporary files or logs.
- Never put real hostnames, addresses, usernames or signing identities in the repo. Use `example.org` and `192.0.2.0/24`. The screenshots in `docs/` come from `scripts/demo.sh --logins`.
- The author stays private: no real name, email or Mac username in code, docs, commits, screenshots or builds. Commit as `Elliptic1503` with the GitHub noreply address. The copyright holder is "SSHine contributors".
- Public builds come only from the release workflow, signed ad hoc. Local builds may use a personal certificate, so never share them.
- SSH Pilot is a reference for behaviour only. Don't read or copy its source, so the MIT licence stays clean.
- UK English in the UI and docs. No telemetry.
- Broadcast only copies what someone types, pastes or puts in as a snippet, never replies to a server, mouse reports or wheel scrolling. A terminal that isn't logged in neither sends nor receives.
- Online checks default to 5 minutes. More often can trigger fail2ban.
- Anything that logs in without a terminal goes through `ConnectionPool`: one shared connection per server, and one refusal stops it until the user retries.
- Settings changed: `ConnectionPool.retire`, not `close`, so that copies in progress can finish.
- Files are written next to their target as `.sshine-<id>.part` and then renamed. Never write to the real name, never replace without asking, and never follow links when deleting.
- A new key counts only once ssh's log shows that the server accepted that very key. Stop `ssh-copy-id` with Ctrl-C, or its scratch folder stays in `~/.ssh`.
- ssh doesn't pass `-o` options such as `BatchMode` on to a jump host's ssh, and then sends it empty passwords. Use `SSHPaths.unattendedArguments`.
