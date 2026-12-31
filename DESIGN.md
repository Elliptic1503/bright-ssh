# Design

How SSHine should look and behave. When a change doesn't fit, change this page first.

## Principles

1. **Light goes where attention is needed.** Healthy servers are a small grey dot. Only trouble gets a colour, and always with a shape and words of its own.
2. **The terminal is the app.** Everything around it is thin, and can be hidden.
3. **Nothing moves by itself.** Routine checks change no position. Rows stay in the order you gave them, and nothing leaves the overview while the pointer is in it.
4. **The keyboard is enough.** It's always visible where it is, and lands where the work goes on. Arrow keys in the sidebar never move it into a terminal.
5. **Say what happened, what we know, and what to do next.** ssh's own words are one click away. The safe choice is the default.
6. **Standard first.** Sidebar, toolbar, inspector, menus and settings are the system's own, glass included. No glass on terminals and numbers.

## What lives where

| Place | What |
|---|---|
| Sidebar | Every server: status, name, and what's wrong. The user or port only when it isn't the usual one. |
| Overview | What needs attention, since when, and the button that deals with it. Then pinned and recent servers. |
| Open field, ⌘O | Finds a server, connects to a new `user@host:port`, or runs a snippet. |
| Tab | Terminals in splits, or files. Each pane names its server and user. The tab bar appears with the second tab. |
| Live numbers, ⌘B | Beside the terminal, below it if there's no room. They follow the keyboard from pane to pane. |
| Inspector, ⌘I | What changes rarely: connection, key, password, login checks, host keys. Each value says if it comes from SSHine, `~/.ssh/config` or ssh's defaults. |
| Bar at the top | Broadcast only. It lists the servers before anything is sent, and stays while broadcast is on. |

## Shared values

All of them are in [Look.swift](Sources/SSHine/Look.swift).

- **Space** 4, 8, 12, 20, 32, and 6 between a symbol and its words. **Corners** 5 for highlights, 8 for fields and code, 20 for the open field. **Heights** 24 for pane headers and tabs, 32 for the tab bar, 36 for bars.
- **Type:** the system font at the system's sizes. `title2` for a page, `title3` for a state, `headline` for a section or sheet, `callout` for captions. Monospaced only for what people type or copy. Live numbers use fixed-width digits.
- **Colour:** the accent colour for selection, focus, the main button and memory. `quiet` for captions, because the system's grey is too pale. `warning` for what can wait, `alarm` for what's broken or dangerous, `good` for the answer to a question somebody asked. `broadcast`, a magenta, for nothing else. Text has a contrast of at least 4.5 to 1, and each colour has a stronger version for Increase Contrast.
- **Symbols:** shield for a changed host key, octagon for offline, person for a stopped login, drive for a full disk, arrow for a reboot, dot for online, dotted circle for unknown.
- **Motion:** only the gauges and graphs keep moving, through `Drifting`, which leaves the work to macOS. They stand still with Reduce Motion.

## Words

Short, UK English. Buttons name the action: "Remove Stored Keys", not "OK". Times are clock times, "since 07:12", because "2 minutes ago" goes out of date. Numbers have a unit and a context: "41 of 80 GB".

## Shortcuts

They follow Terminal and iTerm2, and never use a key that a remote shell needs.

| | |
|---|---|
| Open field, overview | ⌘O, ⇧⌘H |
| Open the selected server, in a split | ⌘↩, ⌥⌘↩ (in the open field: ↩, ⌥↩) |
| New tab, split right, split down | ⌘T, ⌘D, ⇧⌘D |
| Close pane, close tab | ⌘W, ⇧⌘W |
| Between panes, between tabs | ⌥⌘ and an arrow, ⌘1 to ⌘9 or ⌃⇥ or ⇧⌘[ and ⇧⌘] |
| Find, clear, text size | ⌘F, ⌘K, ⌘+ ⌘− ⌘0 |
| Live numbers, files, inspector, tab bar | ⌘B, ⌘E, ⌘I, ⇧⌘T |
| Server settings, set up key | ⌥⌘, and ⇧⌘K |
| Broadcast, include this terminal | ⇧⌘I, ⌥⌘I |
| Snippets, reconnect, check all servers | ⇧⌘S, ⇧⌘R, ⌘R |
| Upload, download, new folder | ⇧⌘U, ⇧⌘L, ⇧⌘N |
