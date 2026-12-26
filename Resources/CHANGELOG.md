# Changelog

Newest first. The app reads the section matching its own version to fill the "What's new" sheet, so
keep the heading format exactly `## <version>` and the bullets starting with `- `.

## 2.3.0

- Faster: apps are scanned side by side with far fewer questions each, so one slow app no longer holds up the rest. Focus and move act on the panes directly instead of rescanning every app, and a workspace switch moves windows before it saves anything.
- Locking the screen no longer makes Pulsar forget and re-find every window.
- Resizing a window by hand sticks, at exactly the width you dragged it to, also in grids and vertical splits.
- Switching workspaces returns to the window you last used there, not the first one.
- Pausing tiling gives every window back and releases the shortcuts. It used to leave other workspaces' windows off-screen.
- Updates restart Pulsar properly, check the developer signature before installing, and keep the old version if anything goes wrong. Pulsar also checks daily while it stays open, not only at launch.
- New: Open at login, in Settings. New: Control + Option as the shortcut modifier.
- Fixed: windows of an app that was still launching were sometimes never watched; hidden apps could be focused or swapped; un-minimising could send a window to another workspace; capped windows left gaps in grids.
- The log has timestamps and keeps one previous file.

## 2.2.1

- A long empty scan (locked screen, display sleep, a quiet stretch with no window events) can no longer pile every window onto the current desktop. The restore window used to expire 20 seconds after the last scan; now it stays armed while nothing is tracked, so returning windows are placed from the saved map instead of being adopted as new windows onto the desktop in view.

## 2.2.0

- **Report a Bug…** is now in the menu. It copies a diagnostic summary — Pulsar version, macOS, Mac model, memory, display, Accessibility status and settings — to the clipboard, then opens the bug report form on GitHub. Paste the details with ⌘V into the Diagnostics field and describe what happened.
- **Request a Feature…** is now in the menu. It opens the feature request form for ideas, shortcuts and quality-of-life requests.
- Both are also in **Settings → General**, and the repository now has bug report and feature request forms so reports arrive with the right details.

## 2.1.7

- A workspace hotkey can no longer fire in the few seconds right after the screen wakes. The first
  chord after a wake (a sticky Option, the unlock keystrokes) could switch desktops on its own —
  the "everything is on b" surprise after an unlock. Workspace switches are ignored for 3.5 s after
  a wake, and every switch log line now names its trigger — `(hotkey)`, `(follow)`, `(menu)`,
  `(debug)` — so a stray switch is no longer anonymous.

## 2.1.6

- Switching workspaces and apps is lighter. A window that is already parked off-screen is
  remembered instead of being re-measured on every pass; it is re-checked when its app activates
  or hides, or when the Space or the screen changes. Frame reads now take one Accessibility call
  instead of two, and the duplicate parking pass after a workspace switch is gone.
- A window that quits while a Space change or a wake is settling no longer stays in the layout as
  a ghost holding a pane — which left the only real window on that workspace at part width with an
  empty strip beside it. The sweep meant to tidy up after the transition was landing inside the
  transition guard and skipping clean-up; it now runs once the transition is over, and a window
  whose owning process has exited is dropped by the very next scan, whatever triggered it.

## 2.1.5

- A new window opens on the desktop you are looking at. Closing a window and opening another in the
  same app — Finder is the usual case — used to send the new window back to the desktop the old one
  had been on, because an app's remembered workspace was trusted for ten minutes.
- A window coming back from full screen still returns to its own desktop, however long it was away:
  it is remembered by its title instead of by its app, so an hour of video no longer costs placement.
  `dump` now prints each window's workspace.

## 2.1.4

- A hidden window no longer holds a pane. Apps that hide themselves — Cmd-H, or a menu-bar
  utility that keeps its window alive instead of closing it — stay tracked with their workspace
  intact, but the layout ignores them while they are invisible, so the window beside them expands
  to the full width and contracts again when they come back.

## 2.1.3

- Closing a menu-bar app's window no longer leaves the other window stuck at part width. Tailscale
  (and anything else that shows a window and then orders it out instead of destroying it) is covered:
  a window we already track keeps being swept even after its app drops back to accessory policy, so
  the pane it was holding is released and the neighbour expands to the full width.
- Directional focus follows the screen, not the window list, and the update installer waits for the
  old process to exit before swapping the bundle.

## 2.1.2

- Directional focus and move follow the panes on screen. In a grid, `h j k l` now go to the pane
  actually to the left, right, above or below, instead of stepping through the list one index at a time.
- Directional move swaps the two panes' places, so the window moves where you pointed.
- Updates install reliably: the new build waits for the old one to quit before it is started, so the
  update no longer ends with no running Pulsar.
- A failed update no longer leaves the disk image mounted.
- Closing the Welcome window stops its permission check, so an idle Pulsar no longer wakes once a second.
- The saved window history is trimmed as intended instead of growing without limit.

## 2.1.1

- An app that refuses to grow — System Settings stops at 757 pt however wide it is asked to be — no
  longer leaves an empty strip at the right edge. The other panes take the space it will not use.
- Minimum sizes are only believed after two agreeing sightings, and are corrected downwards when a
  window is later seen smaller. One bad reading had inflated a window's minimum to 1655 pt, which
  over-subscribed the screen and produced the same gap from the other direction.

## 2.1.0

- Guided first run: a four-step tour covers what Pulsar does, the one permission it needs, and the keys.
- The permission step opens Privacy & Security → Accessibility directly, and turns green the moment the switch is on.
- Pulsar can relaunch itself after a permission is granted — macOS only applies a new grant to processes started afterwards.
- "What's new" after an update, with a switch in Settings to turn it off.
- Settings rebuilt: scrollable, wider, and grouped into Behaviour, Keys, Permissions and General.
- Getting Started… in the menu reopens the tour at any time.

## 2.0.10

- Fixed the lock screen collapsing every window onto one desktop.
- Panes divide evenly when minimum sizes cannot all fit, instead of running off the bottom of the screen.
- Unseen windows get a 44 pt minimum, so nothing can be squashed to a sliver.

## 2.0.9

- A window that returns from full screen keeps its workspace.
- Adopted windows inherit their predecessor's workspace after a Space transition.

## 2.0.6

- Survives Accessibility outages — a phone call or a full-screen animation no longer looks like every window closing.
- Quitting gives every window back at full size.
