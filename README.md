# Bright SSH

A small native SSH manager for Apple silicon Macs. It lists the servers you already have in `~/.ssh`, shows which are online, and leaves every connection to macOS's own `/usr/bin/ssh`, so your keys, agent, jump hosts and `Match` rules work as they do in Terminal.

**Status: early development.** Milestone 1 of 6 is done. There's no release yet.

## What works now

- The server list comes from `known_hosts` and your ssh config, including `Include` files, and updates when they change.
- Groups, search, hiding, and quick connect by typing `user@host:port`. Connecting opens Terminal for now.
- Online, offline or unknown for each server, with the evidence in a tooltip.
- A host key viewer that shows fingerprints, compares them with the server, and warns if a key has changed.

Next come the built-in terminal, passwords, a live dashboard, broadcast and a file browser.

## Good to know

- **It only reads your ssh files.** The one exception is removing stored host keys, which runs `ssh-keygen -R` after you confirm.
- **Online checks** open a connection to the ssh port every 5 minutes and close it without logging in. fail2ban's `ddos` and `aggressive` modes count these, so checking more often can get your Mac banned.
- **Servers behind a jump host** show as unknown, because a direct check would prove nothing.
- **Local network:** macOS asks for permission the first time. Without it, servers on your LAN show as unknown.
- **No telemetry.** The app contacts your servers and nothing else.

## Build it

You need macOS 26 or later on Apple silicon, and Xcode 26.6 or later.

```bash
scripts/build-app.sh
open "build/Bright SSH.app"
```

`scripts/demo.sh` runs the built app against made-up servers without touching your `~/.ssh`. `swift test` runs the tests.

## Licence

[MIT](LICENSE)
