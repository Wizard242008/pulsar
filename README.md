<p align="center">
  <img src="docs/icon.png" width="120" alt="Pulsar">
</p>

<h1 align="center">Pulsar</h1>

<p align="center">
  A tiling window manager for macOS.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-13%2B-blue" alt="macOS 13+">
  <img src="https://img.shields.io/badge/Apple%20silicon-arm64-blue" alt="Apple silicon">
  <img src="https://img.shields.io/badge/license-MIT-green" alt="MIT">
  <img src="https://img.shields.io/badge/version-2.3.0-lightgrey" alt="2.3.0">
</p>

---

## Similar to Hyprland

If you have used [Hyprland](https://hyprland.org) on Linux, the model will be familiar.

| | Hyprland | Pulsar |
|---|---|---|
| Platform | Linux, Wayland | macOS, Accessibility APIs |
| Tiling | dynamic, dwindle or master | split for two windows, grid for three or more |
| Workspaces | numbered, per monitor | `1`–`9` and `a`–`z`, single display |
| Focus | `Super` + `h j k l` | `alt` + `h j k l` |
| Directional move | `Super` + `Shift` + arrows | `alt` + `Shift` + `h j k l` |
| Resize | `Super` + right-drag, or binds | `alt` + `-` / `alt` + `=` |
| Config file | `hyprland.conf` | none — keys are fixed |
| Gaps | configurable | none, small, medium or large |

The differences come from the platform: windows keep their native title bars and traffic lights,
and the whole application is one small menu-bar agent rather than a compositor.

## Requirements

- macOS 13 or later on Apple silicon
- Accessibility permission, granted once
- No dependencies — no package manager step, no third-party libraries

## Install

Download **`Pulsar.dmg`** from [Releases](https://github.com/Wizard242008/pulsar/releases), open it,
and drag **Pulsar** into **Applications**.

## First run

Launch it once from Applications. Pulsar opens a **four-step tour**: what it does, the one
permission it needs, the keys, and how to get back to the guide later. The tour appears **once**,
never again on relaunch or after an update — reopen it any time from the menu with **Getting
Started…**, or from **Settings → Show the Guided Tour…**.

To have it start by itself, turn on **Open Pulsar at login** in the last step of the tour or in
Settings.

> **macOS says it cannot verify Pulsar.** The app is signed, but not notarised by Apple. Open it once
> and close the warning, then go to System Settings → **Privacy & Security**, scroll down and click
> **Open Anyway**. On macOS 14 and earlier you can right-click the app and choose **Open** instead.
> You only do this once.

<details>
<summary>Build from source</summary>

```bash
git clone https://github.com/Wizard242008/pulsar.git
cd pulsar
./build.sh
```

`build.sh` compiles with `swiftc`, draws the icon, writes `build/Pulsar.dmg`, signs the bundle,
installs it to `/Applications` and restarts it.

</details>

## Permission

Accessibility is the **only** permission Pulsar needs — not Screen Recording, not Full Disk Access,
no admin password. It is what lets any app read another app's windows.

On first launch the tour handles it. If you ever need to do it by hand:

1. **Menu → Open Accessibility Settings…** (or System Settings → **Privacy & Security →
   Accessibility** — Pulsar's button deep-links straight to that pane, not the top of the section)
2. If **Pulsar** is not in the list, click **+** and choose `/Applications/Pulsar.app`
3. Turn the switch next to **Pulsar** on
Tiling starts by itself a moment later. If it does not, use **Relaunch Pulsar** in Settings.

Until it is granted the app cannot read or move windows, so nothing will tile. The menu shows
*Accessibility permission needed* and the tour's status line turns green once the switch is on.

## Keys

| Keys | Action |
|---|---|
| `alt` + `h` `j` `k` `l` | focus left / down / up / right |
| `alt` + `Shift` + `h` `j` `k` `l` | move the focused window |
| `alt` + `-` / `alt` + `=` | shrink / grow the focused window |
| `alt` + `/` | toggle horizontal / vertical split |
| `alt` + `` ` `` | back to the last workspace |
| `alt` + `Shift` + `/` | show or hide the shortcut card |
| `alt` + `1`…`9` | switch to workspace 1–9 |
| `alt` + `Shift` + `1`…`9` | send the focused window to that workspace |
| `alt` + `a`…`z` (except `h j k l`) | switch to that lettered workspace |
| `alt` + `Shift` + letter | send the focused window to that workspace |

`alt` is the Option key. Press `alt` + `Shift` + `/` any time for a card with all of these.

Clicking an app in the Dock, or reaching it with Cmd-Tab, jumps to the workspace that holds its
window.

## Settings

**Settings…** in the menu (`⌘,`) covers what is configurable:

| Setting | Effect |
|---|---|
| Space between windows | none, small, medium or large |
| Follow an app to its workspace | clicking an app jumps to the workspace holding its window |
| Focus follows mouse | hovering focuses a window, and entering a workspace focuses the pane under the pointer |
| Restore my layout at launch | windows return to their workspaces on launch; off means everything starts on one |
| Modifier for all shortcuts | moves the whole scheme from `alt` to `control`, `command` or `control`+`option`, applied immediately |
| Open Pulsar at login | adds Pulsar to the system's login items |
| Check for Updates | runs an update check on demand |
| Show Log | opens `~/Library/Logs/Pulsar.log` |
| Report a Bug… | copies diagnostics to the clipboard and opens the bug report form |
| Request a Feature… | opens the feature request form |

## Behaviour

- **One window fills the screen, two split it, three or more form a grid.** Built for a handful of
  windows per workspace.
- **Apps' minimum sizes are respected.** macOS offers no way to ask for a window's minimum, so it is
  measured: a window that refuses a size keeps it, that size is recorded for the app, and the layout
  allocates around it. If the minimums cannot all fit, panes run past the screen edge rather than
  overlapping.
- **A size you set stays set.** Dragging a divider is folded back into the layout ratio and saved
  per window, so it survives refreshes and restarts.
- **Full-screen windows are left alone.** A window reporting `AXFullScreen` is removed from
  management entirely — never tiled, never hidden.
- **A new window opens where you are.** The window you just opened lands on the desktop you are
  looking at. Remembered placement is for windows that were already there, so opening Finder on a
  fresh workspace does not send it back to the workspace it used before.
- **Placement survives restarts.** Windows are remembered by app bundle id plus window title, with a
  per-app fallback when the title has changed.
- **Quitting gives your windows back.** Every hidden window is moved onto the visible screen when
  Pulsar exits, each sized to the full frame so it looks the way it did on its own workspace. They
  return to their workspaces next launch, because placement is saved first.

## Workspaces

Workspaces are `1`–`9` and `a`–`z`, excluding `h`, `j`, `k`, `l` because those focus windows.

Windows on other workspaces are moved to the bottom-left corner of the screen, behind the ones in use.
macOS always keeps one point of a window on screen, so on an empty workspace, or with space between
windows, a hairline can remain there. Switching back moves them into place.

To keep an app out of the layout altogether, bring it to the front and choose **Leave “App” Alone**
in the Pulsar menu.

The current workspace, the layout direction, each window's size and its workspace are stored in
`~/Library/Preferences/com.devansh.pulsar.plist`.

## Updates

Pulsar checks GitHub Releases once a day in the background; **Check for Updates…** checks on demand.

**Install Update** downloads the DMG, checks that it is signed by the same developer, replaces the app in `/Applications`, clears the quarantine
flag and relaunches. **Release Notes** opens the GitHub page instead. Accessibility permission is
kept across updates, because the bundle identifier and signing certificate do not change.

After an update, Pulsar shows a short **What's new** note listing that version's changes (read from
`Resources/CHANGELOG.md`, so it works offline). It is shown once per version, never on an ordinary
launch, and can be turned off in **Settings → Behaviour → Show what's new after an update**.

## Feedback

Bugs and ideas are welcome at <https://github.com/Wizard242008/pulsar/issues/new/choose>.

Two menu items fill in the paperwork:

- **Report a Bug…** copies a short diagnostic summary to your clipboard — Pulsar version, macOS, Mac
  model, memory, display, Accessibility status and settings — and opens the bug report form. Paste
  it into the Diagnostics field with ⌘V and describe what happened.
- **Request a Feature…** opens the feature request form for ideas and shortcuts.

Both are also in **Settings → General**. For timing or layout problems, the log at
`~/Library/Logs/Pulsar.log` has the details.

## Troubleshooting

The log is at `~/Library/Logs/Pulsar.log`. The line that explains most problems:

```
2026-12-25 21:12:03.120 pulsar: refresh ws=b tracked=5 onScreen=5 trusted=true
```

`trusted=false` means the Accessibility permission is missing or was reset.

`build/wmpeek` reports what the window server actually did, without needing any permission:

```bash
./build/wmpeek --check     # overlap count, pane positions, total span
./build/wmpeek --parked    # windows hidden on other workspaces
```

Ask the running app to re-tile, or to dump its own view of every window:

```bash
notifyutil -p com.devansh.pulsar.retile
notifyutil -p com.devansh.pulsar.dump     # then read the log
```

If permission seems to reset after a rebuild, that is signing: an ad-hoc signature's identity is the
binary hash, so a new build looks like a new app. `build.sh` signs with a certificate, which keeps
the grant.

## Building

`swift build` does not work on this machine — CommandLineTools has a broken XCBuild — so `build.sh`
calls `swiftc` directly:

```bash
swiftc -O -swift-version 5 -target arm64-apple-macos13.0 Sources/Pulsar/*.swift -o build/Pulsar
```

| File | Purpose |
|---|---|
| `Sources/Pulsar/main.swift` | entry point, `--diagnose`, `--render-glyph`, `--render-help` |
| `Sources/Pulsar/Controller.swift` | discovery, layout application, workspaces, focus |
| `Sources/Pulsar/Persistence.swift` | window identity, placement, sizes, quit behaviour |
| `Sources/Pulsar/Layout.swift` | pure geometry — splits, grid, minimum-size allocation |
| `Sources/Pulsar/AX.swift` | Accessibility wrappers |
| `Sources/Pulsar/Model.swift` | `Win`, `Orientation`, `Store` |
| `Sources/Pulsar/Hotkeys.swift` | Carbon hotkey registration |
| `Sources/Pulsar/UI.swift` | menu-bar item, menu, About |
| `Sources/Pulsar/Settings.swift` | Settings and Help windows |
| `Sources/Pulsar/Onboarding.swift` | first-run tour, permission deep link and relaunch |
| `Sources/Pulsar/WhatsNew.swift` | post-update notes, read from `Resources/CHANGELOG.md` |
| `Sources/Pulsar/Update.swift` | release check and install |
| `Sources/Pulsar/Preferences.swift` | gaps, ignored apps, modifier names |
| `Sources/Pulsar/CheatSheet.swift` | the shortcut card |
| `Sources/Pulsar/LoginItem.swift` | starting at login |
| `Sources/Pulsar/Log.swift` | background log writer |
| `Sources/Pulsar/Feedback.swift` | bug report, feature request and diagnostics |
| `Sources/Pulsar/Debug.swift` | development hooks driven by `notifyutil` |
| `Tools/makeicon` | draws the app icon at every iconset size |
| `Tools/wintest` | the windows the live tests open and close; `build.sh` does not build it |
| `Tools/wmpeek` | reads window geometry without Accessibility |

`python3 tests/run.py --layout` runs the layout tests without touching any window. Without the flag
the full suite runs: it restarts Pulsar and opens test windows.

## License

MIT — see [LICENSE](LICENSE).
