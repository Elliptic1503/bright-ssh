# SSHine

A small native SSH manager for Apple silicon Macs. It lists the servers you already have in `~/.ssh`, shows which are online, opens them in tabs and splits, and leaves every connection to macOS's own `/usr/bin/ssh`, so your keys, agent, jump hosts and `Match` rules work as they do in Terminal.

![A terminal with live numbers beside it, where the CPU is a sun and memory is water in a glass](docs/dashboard.png)

The app is about 7 MB and needs macOS 26 or later on Apple silicon. No account, no telemetry.

## Install

1. Download `SSHine-….dmg` from the [latest release](https://github.com/Elliptic1503/sshine/releases/latest), open it, and drag SSHine to Applications.
2. Open SSHine. macOS says it can't check the app and won't open it, because it isn't notarised by Apple. Press Done.
3. Go to System Settings > Privacy & Security, scroll down to the message about SSHine, and press Open Anyway.

You only do this once per version. Notarising would put the author's name in the app, so instead, releases are built in the open by [GitHub Actions](.github/workflows/release.yml). To check that your download is the one GitHub built, put the `.sha256` file next to it and run:

```bash
cd ~/Downloads && shasum -a 256 -c SSHine-*.dmg.sha256
```

The first time it runs, macOS asks if SSHine may find devices on your local network. Without that, servers on your LAN show as unknown. After an update, macOS may ask again, also for access to passwords you saved.

## What it does

- The server list comes from `known_hosts` and your ssh config, including `Include` files, and updates when they change.
- An overview of what needs attention: servers that are offline, need a reboot, refuse a login, have a new host key or are running out of disk space, with the button that deals with it.
- One field, ⌘O, to find a server, connect to a new `user@host:port`, or run a snippet.
- Pinned servers, groups and hidden ones, in the order you give them.
- A built-in terminal with tabs and nested splits. If a login is refused, you can connect as someone else and keep that username if it works.
- Broadcast: type into several terminals at once. You choose them first, and nothing is sent until you press Start. A bar names the servers for as long as it lasts, and each terminal that receives has a coloured edge and a label.
- Snippets: saved commands to insert or run in one terminal, or in all of them after you've seen the list of servers.
- Your tabs and splits come back after a restart. Click a terminal to reconnect it, or have them all reconnect by themselves.
- An inspector with the settings of each server: username, port, key, jump host, agent forwarding, compression and keep-alive. It shows whether a value comes from SSHine, your ssh config or ssh itself. Plain `ssh` in Terminal follows what you change, and one button undoes all of it.
- Optional saved passwords, kept in your login keychain. Your keys are always tried first.
- Online, offline, reboot needed or unknown for each server, with the evidence in a tooltip.
- Login checks, off until you turn them on for a server, find out whether it's waiting for a reboot. No sudo needed.
- Live numbers for Linux servers, beside the terminal: CPU, memory, disks, network, load, uptime and pending reboot.
- A file browser for each server, with Finder as the other side. Drag files and folders both ways, rename, delete, make folders and change permissions.
- Key setup: make a key or pick one you have, put it on a server, and check that it really logs you in before making it that server's default. New keys are post-quantum if the server takes them.
- A mark on servers whose connections aren't post-quantum yet, so you know which ones to update.
- A host key viewer that shows fingerprints, compares them with the server, and warns if a key has changed.

| Broadcast to three servers | The file browser |
|---|---|
| ![Three terminals with coloured headers, and a bar that names the servers that receive what is typed](docs/broadcast.png) | ![The files of a server, with sizes, dates and permissions](docs/files.png) |

### Shortcuts

| | |
|---|---|
| Open a server, connect to a new one, or run a snippet | ⌘O |
| Overview | ⇧⌘H |
| Terminal, live numbers, files, inspector for the selected server | ⌘↩, ⌘B, ⌘E, ⌘I |
| New tab, split right, split down | ⌘T, ⌘D, ⇧⌘D |
| Move between terminals, between tabs | ⌥⌘ and an arrow, ⌘1 to ⌘9 |
| Broadcast, leave this terminal out | ⇧⌘I, ⌥⌘I |
| Snippets | ⇧⌘S |

The rest is in the menus, and in [DESIGN.md](DESIGN.md).

## Good to know

- **Your ssh config:** server settings go in `~/.ssh/sshine.conf`, a file of the app's own. The first time you save one, the app shows you the single `Include` line it wants to add at the top of `~/.ssh/config`, and makes a dated backup. It never changes another line. Nothing is written until you agree.
- **Undo** removes that line and moves `sshine.conf` to the Trash. It doesn't restore the backup, because other tools may have edited your config since.
- **Your known hosts:** the app only removes stored keys, with `ssh-keygen -R`, after you confirm. New keys are accepted by you, in the terminal, as usual.
- **Saved passwords** are sent only when ssh asks for that exact username and host, and once per connection. Jump hosts never get them.
- **Broadcast** skips terminals that haven't finished logging in, and what you type in one of those stays there, so a password never reaches another server. Pastes and snippets follow what you type, and ask first if they have more than one line. Broadcast is always off when the app starts, and a terminal that you open or reconnect later stays out until you include it.
- **Snippets** are saved as plain text in the app's own settings, so don't put passwords in them.
- **Reopened tabs** start new logins. What was on screen isn't saved, and programs only survive if they ran in tmux or screen. When several reconnect together with the same login, one goes first and the others wait until it's in, so a wrong password isn't sent several times.
- **Servers can't read your clipboard.** Letting them copy to it, as tmux and vim do, is off until you allow it in Settings.
- **Online checks** open a connection to the ssh port every 5 minutes and close it without logging in. fail2ban's `ddos` and `aggressive` modes count these, so checking more often can get your Mac banned.
- **Login checks** log in every 15 minutes with your keys, or a saved password. If a server refuses, the app marks it in the list and stops trying it, even after a restart, until you press Try Again or change its username, key or password. They never accept a new or changed host key.
- **Reboot needed** comes from `/run/reboot-required`, from `needs-restarting` on the Red Hat family, or from comparing the running kernel with the newest one installed. If none of these can tell, as in a container, the app says so instead of guessing.
- **Live numbers** install nothing. A small `sh` loop reads `/proc` and `df` over one ssh connection, and ends when you hide the numbers or the connection drops.
- **Disk warnings** come from the live numbers. SSHine knows about a full disk once it has shown a server's numbers, and remembers it until it sees that there's room again.
- **Copying files** never leaves half a file under the real name. Data goes into a hidden `.sshine-….part` file that takes the name once it's complete. If something with that name exists, the app asks first. A file that belongs to someone else isn't replaced if that would change its owner.
- **Not everything is copied:** links to folders inside a folder you copy, pipes and other special files are skipped, and the app lists them. Finder's `.DS_Store` files are left out without a mention.
- **Deleting on a server** is final, because servers have no Trash. The app asks first, and never follows a link out of the folder.
- **Post-quantum connections:** SSHine never picks the encryption itself, so your Mac's ssh uses the best method that the server knows too. The mark appears once something has logged in, and goes away once the server is up to date. It needs OpenSSH 10.3 or later on your Mac. `ssh -V` shows which one you have.
- **New keys** are a hybrid of ML-DSA and Ed25519 if both sides can use it, which takes OpenSSH 10.5 or later. Otherwise they're ECDSA P-384, or Ed25519 for servers that refuse that. The app asks the server first, without logging in. The keys you have stay as they are.
- **Servers that are too old** may stop working after a macOS update, because ssh drops old methods over time. The app then says so, and never turns them back on.
- **Key setup** uses `ssh-keygen` and `ssh-copy-id`. It never replaces a key you have and never touches the server's sshd settings. You type passwords and passphrases in a small terminal, and SSHine doesn't store them. If you like, ssh keeps the passphrase in your Keychain.
- **Servers behind a jump host** show as unknown unless login checks are on, because a direct check would prove nothing.
- **No telemetry.** The app contacts your servers and nothing else.

## Build it

You need Xcode 26.6 or later.

```bash
scripts/build-app.sh
open "build/SSHine.app"
```

`scripts/demo.sh` runs the built app against made-up servers without touching your `~/.ssh`. With `--logins` it adds Docker containers you can log in to, and with `--all` it shows every state there is. `swift test` runs the tests, and `scripts/test-containers.sh` tests logins on Debian, Ubuntu and Rocky Linux. [DESIGN.md](DESIGN.md) says how the app should look and behave, and [RELEASING.md](RELEASING.md) how releases are made.

## Licence

[MIT](LICENSE). The terminal is [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm), also MIT. See the [acknowledgements](Resources/Acknowledgements.txt).
