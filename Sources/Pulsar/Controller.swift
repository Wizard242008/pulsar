import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// The whole window manager.
///
/// Performance rules this file follows, each one a deliberate design choice:
///
/// 1. **No work on idle.** No timers, no polling, no mouse monitors. We wake only for hotkeys and
///    for app lifecycle notifications the system already broadcasts.
/// 2. **Coalesce bursts.** One app activation emits several notifications; they collapse into a
///    single refresh scheduled 25 ms later.
/// 3. **Never write geometry that is already correct.** Every set is diffed against the cached
///    frame first. Re-applying an identical layout costs zero AX writes.
/// 4. **Park once.** Windows on other workspaces are moved off-screen a single time, not on every
///    layout pass.
/// 5. **Refresh only what changed** where possible: the app that activated, not the whole session.
final class Controller: NSObject {

    let store = Store()
    private var pendingRefresh: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []
    private var refusalsLogged: Set<CFHashCode> = []
    /// One Accessibility observer per app, so its windows' comings and goings are seen immediately.
    private var axObservers: [pid_t: AXObserver] = [:]
    private var appRefreshWork: [pid_t: DispatchWorkItem] = [:]
    /// Consecutive full scans that failed to find a tracked window. A window is dropped only after
    /// two, because a Space transition makes every Accessibility query come back empty for a
    /// moment — and treating that as "all windows closed" wiped the entire layout.
    var missedScans: [CFHashCode: Int] = [:]

    /// Where each window was living, kept briefly after we stop tracking it.
    ///
    /// A window that goes full screen is dropped deliberately, and comes back as a *new* window
    /// when the user leaves full screen. A failed sweep can drop one the same way. Without this
    /// memory the returning window is adopted onto the current workspace — so leaving full screen
    /// during a call walked every window onto one desktop. Ten minutes is long enough to cover a
    /// call, short enough that a genuinely new window still lands where the user is.
    var recentlyLost: [CFHashCode: (workspace: String, at: Date)] = [:]
    private let lostGrace: TimeInterval = 600

    /// Same idea keyed by app, for the window whose AX element *and* title both churn while the
    /// window itself stays put.
    ///
    /// Only trusted for a couple of seconds. Within that span the window that comes back is the one
    /// that just vanished — an element re-created mid-transition, a menu-bar app ordering its window
    /// out and straight back in. The old ten-minute grace could not tell that apart from the user
    /// closing a window and opening a new one elsewhere in the same app, so the *new* window was
    /// dragged back to the old desktop: "whatever I open lands on the desktop it opened on last
    /// time".
    var lostByApp: [String: (workspace: String, at: Date)] = [:]
    private let appLossGrace: TimeInterval = 5

    /// Where a window lived a moment before it went full screen, keyed by app and title.
    ///
    /// A full-screen window is dropped from the layout deliberately and comes back as a *new* AX
    /// element when the user leaves full screen — possibly an hour later, so no short grace works.
    /// Keyed by title rather than by app alone: the app-keyed memory cannot tell the returning
    /// window from a brand-new one opened afterwards, and that is the bug above.
    var fullScreenReturn: [String: (workspace: String, at: Date)] = [:]
    private let fullScreenGrace: TimeInterval = 8 * 60 * 60
    func fullScreenKey(_ win: Win) -> String { appKey(win) + "|" + win.title }

    /// When the app started. Windows that turn up shortly afterwards are returning windows, not new
    /// ones: after an update relaunch the apps finish registering over several seconds, so the first
    /// sweep can legitimately see only one of them. Treating that first sweep as the whole restore
    /// pass put every later window on the current desktop.
    let launchedAt = Date()
    /// Last time Accessibility went quiet (a call, a Space transition, a hung sweep) or the store
    /// emptied. Windows reappearing shortly after one of these are returning windows, so they are
    /// placed from the saved map instead of being dumped on the current desktop.
    var lastOutageAt = Date.distantPast
    /// An empty store is still an outage, however long it stays empty. The time window alone is
    /// only refreshed by scans, so a locked screen or a quiet stretch with no events lets the
    /// 20 s expire before the windows come back; they would then be adopted as new windows on
    /// whichever workspace happens to be current (the "everything piled onto b" collapse).
    var inRestoreWindow: Bool {
        store.byHash.isEmpty || Date().timeIntervalSince(max(launchedAt, lastOutageAt)) < 20
    }

    /// `blind` debug command: pretend every app refused to answer until this moment.
    var blindUntil = Date.distantPast
    /// Time of the last Space change. While this is recent, Accessibility answers are unreliable:
    /// a full-screen transition makes every app report zero windows, so nothing may be pruned.
    var spaceChangeAt = Date.distantPast

    private var inSpaceTransition: Bool {
        Date().timeIntervalSince(spaceChangeAt) < 1.2
    }
    private weak var lastFocused: Win?
    var saveWork: DispatchWorkItem?
    /// Hyprland-style hover focus. Off by default because it wakes the process on mouse movement.
    var focusFollowsMouse = false { didSet { updateMouseMonitor() } }
    private var mouseMonitor: Any?
    private var hoverWork: DispatchWorkItem?
    private var lastHoverHash: CFHashCode?

    /// Hover focus is ignored for a moment after a workspace switch.
    ///
    /// Switching lays windows out over ~100 ms, and the pointer is over whatever *was* there. Acting
    /// on it immediately means a switch can trigger the next switch before the first has settled.
    private var hoverSuppressedUntil = Date.distantPast
    /// Workspace hotkeys are ignored for a moment after a wake. The first chord after the display
    /// comes back can be a stray from the keyboard settling (a sticky Option, the unlock keys);
    /// it lands within a few seconds of the wake sweeps and switches desktops on its own.
    private var wakeQuietUntil = Date.distantPast
    /// When the last workspace switch happened, so follow-app can ignore its own echo.
    private var lastSwitchAt = Date.distantPast
    private var watchWork: DispatchWorkItem?
    /// When on, activating an app (Dock click, Cmd-Tab) jumps to the workspace holding its window.
    var followAppAcrossWorkspaces = true
    /// Guards persistence against writing an empty map before the first discovery pass finishes.
    var hasCompletedFirstRefresh = false
    var statusItem: NSStatusItem?
    private var enabledItem: NSMenuItem?
    var enabled = true

    private let parkOrigin = CGPoint(x: -30000, y: 0)
    private let refreshDelay: TimeInterval = 0.025

    // MARK: - screen

    /// Full screen rect in AX coordinates (origin top-left, y down).
    var axScreenFrame: CGRect {
        guard let screen = NSScreen.screens.first ?? NSScreen.main else {
            return CGRect(x: 0, y: 0, width: 1440, height: 900)
        }
        return screen.frame
    }

    /// Visible screen area expressed in AX coordinates (origin top-left, y down).
    var axVisibleFrame: CGRect {
        let screen = NSScreen.screens.first ?? NSScreen.main
        guard let screen else { return CGRect(x: 0, y: 0, width: 1440, height: 900) }
        let vf = screen.visibleFrame
        let screenHeight = screen.frame.height
        return CGRect(x: vf.minX,
                      y: screenHeight - vf.maxY,
                      width: vf.width,
                      height: vf.height)
    }

    // MARK: - lifecycle

    func start() {
        Controller.shared = self
        restoreSavedState()
        installDebugHooks()
        requestAccessibility()
        buildMenuBar()
        registerHotkeys()
        updateMouseMonitor()
        observeApps()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.prepareForQuit()
        }
        refresh()
        // Launch is the messiest moment: apps are still placing their windows, so a window can
        // look maximised for a few hundred ms. Re-check a few times, then stop for good.
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            self?.autoCheckForUpdates()
        }
        for delay in [0.35, 1.0, 2.5, 5.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.refresh()
            }
        }
    }

    static weak var shared: Controller?
    private var trustTimer: Timer?

    /// Debug hooks, driven by `notifyutil -p com.devansh.pulsar.<command>`.
    /// A dump prints what this process — and only this process — can see through Accessibility.
    private func requestAccessibility() {
        if AXIsProcessTrusted() { return }

        // Prompt exactly once, ever. Otherwise the system dialog reappears at every launch and
        // login, which trains the user to click through it — and looks like the permission was
        // never remembered even when it was.
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: "didPromptForAccessibility") {
            defaults.set(true, forKey: "didPromptForAccessibility")
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue()
            _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        }

        log("Accessibility not granted — enable Pulsar in System Settings → Privacy & Security → Accessibility.")
        var ticks = 0
        trustTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
            ticks += 1
            if AXIsProcessTrusted() {
                timer.invalidate()
                self?.trustTimer = nil
                log("Accessibility granted — tiling enabled.")
                self?.refresh()
            } else if ticks >= 60 {
                timer.invalidate()
                self?.trustTimer = nil
                log("Still untrusted. Enable Pulsar in System Settings → Privacy & Security → Accessibility, then choose “Re-tile now”.")
            }
        }
    }

    // MARK: - hotkeys

    func reRegisterHotkeys() { registerHotkeys() }

    private func registerHotkeys() {
        Hotkeys.shared.unregisterAll()
        let focus: [(Character, Direction)] = [("h", .left), ("l", .right), ("k", .up), ("j", .down)]
        for (c, dir) in focus {
            guard let key = Key.letter(c) else { continue }
            Hotkeys.shared.register(key, modifiers: hotkeyModifier) { [weak self] in
                self?.focus(dir)
            }
            Hotkeys.shared.register(key, modifiers: hotkeyModifier | UInt32(shiftKey)) { [weak self] in
                self?.move(dir)
            }
        }

        Hotkeys.shared.register(.minus, modifiers: hotkeyModifier) { [weak self] in self?.resize(grow: false) }
        Hotkeys.shared.register(.equal, modifiers: hotkeyModifier) { [weak self] in self?.resize(grow: true) }
        Hotkeys.shared.register(.slash, modifiers: hotkeyModifier) { [weak self] in self?.toggleOrientation() }

        // numeric workspaces
        for n in 1...9 {
            guard let key = Key.digit(n) else { continue }
            let name = String(n)
            Hotkeys.shared.register(key, modifiers: hotkeyModifier) { [weak self] in
                self?.switchWorkspace(name, from: "hotkey")
            }
            Hotkeys.shared.register(key, modifiers: hotkeyModifier | UInt32(shiftKey)) { [weak self] in
                self?.moveToWorkspace(name)
            }
        }

        // letter workspaces, alongside the numeric ones.
        // h/j/k/l are excluded: they are focus/move keys.
        for scalar in Character("a").asciiValue!...Character("z").asciiValue! {
            guard let c = Character(UnicodeScalar(scalar)) as Character?, !"hjkl".contains(c),
                  let key = Key.letter(c) else { continue }
            let name = String(c)
            Hotkeys.shared.register(key, modifiers: hotkeyModifier) { [weak self] in
                self?.switchWorkspace(name, from: "hotkey")
            }
            Hotkeys.shared.register(key, modifiers: hotkeyModifier | UInt32(shiftKey)) { [weak self] in
                self?.moveToWorkspace(name)
            }
        }
    }

    // MARK: - observation

    private func observeApps() {
        let nc = NSWorkspace.shared.notificationCenter
        let names: [NSNotification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            // fires when the user swipes into or out of a full-screen Space, so we can
            // stop/ resume managing that window at the right moment
            NSWorkspace.activeSpaceDidChangeNotification,
            // A wake is a bigger version of the same event: every app's Accessibility registration
            // is rebuilt, so the first sweeps after it are a mixed picture of old and new elements.
            NSWorkspace.didWakeNotification,
        ]
        for name in names {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self else { return }
                if name == NSWorkspace.didActivateApplicationNotification,
                   let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                    // An activating app restores its own saved frame, so any window of its own
                    // we thought was parked has to be re-checked.
                    self.forgetParked(pid: app.processIdentifier)
                    self.followActivation(app)
                }
                if name == NSWorkspace.didActivateApplicationNotification,
                   let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                    self.refresh(app: app.processIdentifier)
                } else if name == NSWorkspace.activeSpaceDidChangeNotification {
                    self.spaceChangeAt = Date()
                    self.forgetParked()
                    // Scanning mid-transition returns empty window lists; wait for the animation.
                    // The follow-up has to land AFTER the transition window (1.2 s): at 0.8 s it
                    // was itself skipped by that guard, so no sweep ever pruned a window that had
                    // closed or quit during a Space change — it kept holding a pane for ever.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.35) { [weak self] in
                        self?.refresh()
                    }
                } else if name == NSWorkspace.didWakeNotification {
                    self.handleWake()
                } else {
                    if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                        // Hide/unhide: the app may bring its windows back wherever it likes.
                        self.forgetParked(pid: app.processIdentifier)
                    }
                    self.scheduleRefresh()
                }
            }
            observers.append(token)
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.forgetParked()
            self?.apply()
        }
    }

    /// Collapse a burst of notifications into one refresh.
    func scheduleRefresh() {
        pendingRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refresh() }
        pendingRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + refreshDelay, execute: work)
    }

    /// Wake from sleep.
    ///
    /// Everything the manager relies on is rebuilt at once: every app re-registers with the
    /// Accessibility server, the display comes back, and whichever window was full screen — a
    /// YouTube video, typically — returns to its Space. The first sweeps during that are a mixed
    /// picture of stale elements that no longer answer and new ones that do, which is precisely the
    /// state that used to be read as "every window closed". Treat the wake as an outage, suppress
    /// pruning through the settling period, and scan once things have come back.
    func handleWake() {
        log("wake: display returned, resettling")
        lastOutageAt = Date()
        wakeQuietUntil = Date().addingTimeInterval(3.5)
        spaceChangeAt = Date()
        forgetParked()
        for delay in [1.5, 3.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                // Deliberately does NOT re-arm spaceChangeAt here. A refresh taken inside the
                // transition window skips pruning; re-arming it meant the wake sweeps never
                // pruned anything, so stale entries survived a whole sleep cycle.
                self?.refresh()
            }
        }
    }

    // MARK: - refresh (discovery)

    /// Find windows we are not yet tracking and forget the ones that are gone.
    ///
    /// Full-screen windows are deliberately *removed* from management here rather than skipped
    /// later: once a window owns its own Space, any geometry write from us either does nothing or
    /// yanks the user out of full screen.
    /// Full sweep: every running app. Expensive (~25 Accessibility round trips), so it is reserved
    /// for start-up and for apps launching or quitting.
    func refresh() { refresh(only: nil) }

    /// Re-scan a single app. This is what an activation does: the other apps' windows cannot have
    /// changed just because one app came to the front.
    func refresh(app pid: pid_t) { refresh(only: pid) }

    private func refresh(only: pid_t?) {
        let started = CFAbsoluteTimeGetCurrent()
        defer {
            let ms = (CFAbsoluteTimeGetCurrent() - started) * 1000
            if ms > 8 { log(String(format: "refresh took %.1f ms", ms)) }
        }
        guard enabled else { return }

        var live = Set<CFHashCode>()
        var responsive = Set<pid_t>()
        // Elements found this sweep that are not tracked yet. They are adopted only *after* pruning,
        // so a window whose AX element was re-created — which is what a Space transition does — can
        // read the workspace its predecessor was recorded under. Adopting first meant the new
        // element could not see the old one, and every window drifted onto the current desktop.
        var found: [(el: AXUIElement, pid: pid_t, app: NSRunningApplication)] = []
        var seen = Set<CFHashCode>()

        for app in NSWorkspace.shared.runningApplications {
            let thisPid = app.processIdentifier
            // Sweep regular apps, plus any app we already hold a window for. Accessory
            // (menu-bar) apps own no tiled windows and adopting a popover as a pane is worse
            // than ignoring it — but a window once adopted from one has to keep being swept, or
            // it is never pruned when its owner orders it out instead of destroying it. Closing
            // Tailscale's window left a 600 pt pane in the plan and Helium pinned at 1080 pt on
            // a 1680 pt screen, because the sweep skipped the app that owned the orphan.
            let alreadyTracked = store.byHash.values.contains { $0.pid == thisPid }
            guard app.activationPolicy == .regular || alreadyTracked,
                  thisPid != getpid() else { continue }
            let pid = thisPid
            if let only, only != pid { continue }
            ensureObserver(for: app)
            // nil means the app never answered: a Space transition, a full-screen animation, or a
            // phone call holding the display. That is not the same as "this app has no windows",
            // and the two must never be confused — see `windowsAnswered`.
            let appWindows = Date() < blindUntil ? nil : AX.windowsAnswered(of: pid)
            if appWindows != nil { responsive.insert(pid) }
            for el in (appWindows ?? []) {
                AX.boundMessaging(el)
                let hash = CFHash(el)

                if AX.isFullScreen(el) {
                    // out of scope: never tiled, never parked. Remember where it was, so leaving
                    // full screen puts it back on its own workspace instead of this one. Keyed by
                    // title, because the returning window has a new element and may come back long
                    // after any short grace has run out.
                    if let tracked = store.byHash[hash] {
                        fullScreenReturn[fullScreenKey(tracked)] = (tracked.workspace, Date())
                        remember(tracked)
                        store.remove(tracked)
                    }
                    continue
                }

                live.insert(hash)
                if let tracked = store.byHash[hash] {
                    // The window may have been moved or resized behind our back (the app
                    // restoring its own frame, a user drag, a zoom). Re-read the truth here:
                    // trusting a cached frame is what made windows overlap and stay overlapped.
                    if let actual = AX.currentFrame(el) { tracked.frame = actual }
                    tracked.visible = !app.isHidden
                    if AX.bool(el, kAXFocusedAttribute as CFString) == true { lastFocused = tracked }
                } else if seen.insert(hash).inserted {
                    found.append((el, pid, app))
                }
            }
        }

        // Nothing answered: the Accessibility system is quiet. Whatever gets discovered in the next
        // few seconds is a returning window, not a new one.
        //
        // Only a full sweep may say this. A single-app refresh runs on every activation and every
        // window creation — precisely when a Space animation can make one app look silent — and it
        // must not arm the placement map for every window in the session just because that one app
        // missed a beat.
        if only == nil, responsive.isEmpty, !store.byHash.isEmpty {
            lastOutageAt = Date()
            log("refresh: nothing answered, restore window armed")
        }
        if inSpaceTransition {
            // Windows stay tracked through the transition; the delayed refresh that follows it does
            // the pruning with reliable data.
            adopt(found)
            apply()
            return
        }
        if let only {
            pruneResilient(live: live, pid: only, responsive: responsive)
        } else {
            pruneResilient(live: live, pid: nil, responsive: responsive)

        // Forget observers whose app is gone.
        let livePids = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
        for pid in axObservers.keys where !livePids.contains(pid) {
            axObservers.removeValue(forKey: pid)
        }
        }
        adopt(found)
        if only == nil {
            // Parking costs a read per window on other workspaces; only worth re-verifying when the
            // window set may actually have changed. Newly adopted windows need it immediately.
            parkOtherWorkspaces()
        }
        apply()
        // Only a sweep that actually saw windows counts as the restore pass. After a restart the
        // first scan can legitimately come back empty — Accessibility is still warming up, or a
        // phone call is holding the display. Marking it complete then means every window found a
        // moment later is treated as newly opened and adopted onto the *current* workspace, which
        // is how every desktop ended up collapsed onto one.
        if !store.byHash.isEmpty {
            hasCompletedFirstRefresh = true
        } else {
            // Nothing tracked at all. Keep sliding the outage clock: while the store is empty the
            // restore window would otherwise run out (it only refreshes when windows exist), and
            // the first sweep that finally sees the windows — after the lock screen, typically —
            // would adopt every one of them onto the current desktop. That is exactly the
            // "everything collapsed onto one workspace" incident.
            lastOutageAt = Date()
            log("refresh: empty sweep, still waiting for the restore pass")
        }
        if only == nil {
            recentlyLost = recentlyLost.filter { Date().timeIntervalSince($0.value.at) < lostGrace }
            lostByApp = lostByApp.filter { Date().timeIntervalSince($0.value.at) < appLossGrace }
            fullScreenReturn = fullScreenReturn.filter { Date().timeIntervalSince($0.value.at) < fullScreenGrace }
        }
        scheduleSave()

        let trusted = AXIsProcessTrusted()
        log("refresh ws=\(store.current) tracked=\(store.byHash.count) onScreen=\(live.count) trusted=\(trusted)")
    }

    /// Move every window that is not on the current workspace off-screen.
    ///
    /// Re-checked on each refresh rather than remembered, because apps routinely restore their own
    /// saved frame when reactivated — a one-shot park leaves last desktop's windows sitting on top
    /// of this one.
    /// Remember where a window was, before it is dropped.
    private func remember(_ win: Win) {
        let now = Date()
        recentlyLost[win.hash] = (win.workspace, now)
        lostByApp[appKey(win)] = (win.workspace, now)
    }

    /// Turn the elements found this sweep into tracked windows.
    ///
    /// Runs *after* pruning, so anything dropped in this same sweep is already remembered and a
    /// re-created element can inherit its predecessor's workspace. Without that ordering a Space
    /// transition — which replaces the AX elements — looked like every window closing and every
    /// window opening somewhere new.
    private func adopt(_ found: [(el: AXUIElement, pid: pid_t, app: NSRunningApplication)]) {
        // Snapshot before the loop: once the first window is added the store is non-empty, so a
        // later item would otherwise lose the restore lookup if the outage clock expired.
        let restoreLookup = inRestoreWindow || !hasCompletedFirstRefresh
        for item in found {
            let win = Win(el: item.el, pid: item.pid, app: item.app, workspace: store.current)
            win.frame = AX.currentFrame(item.el) ?? .zero
            seedMinimum(for: win)

            var why: String?
            if let lost = recentlyLost[win.hash], Date().timeIntervalSince(lost.at) < lostGrace {
                win.workspace = lost.workspace
                recentlyLost[win.hash] = nil
                why = "same element as a window just dropped"
            } else if restoreLookup,
                      let remembered = savedWorkspace(for: win) {
                // Seen before — or at least its app was. Titles drift (a Slack channel's unread
                // count, a browser's page title), so the exact-title key is only the first attempt;
                // the app's remembered workspace is the fallback that anchors those windows. This
                // applies inside the settling window only, so a window opened later still lands
                // where the user is.
                win.workspace = remembered
                why = "restore window"
            } else if let back = fullScreenReturn[fullScreenKey(win)],
                      Date().timeIntervalSince(back.at) < fullScreenGrace {
                // The same window, coming back from full screen on its own desktop.
                win.workspace = back.workspace
                fullScreenReturn[fullScreenKey(win)] = nil
                why = "returning from full screen"
            } else if let appLost = lostByApp[appKey(win)],
                      Date().timeIntervalSince(appLost.at) < appLossGrace,
                      !store.byHash.values.contains(where: { $0.pid == win.pid }) {
                // The app's only window was dropped seconds ago: this is that window with a new
                // element. It goes back where it was rather than to whatever desktop is current.
                win.workspace = appLost.workspace
                lostByApp[appKey(win)] = nil
                why = "app's window vanished a moment ago"
            }
            // Otherwise: a new window. It lands on the workspace the user is looking at, which is
            // the whole point — no app-keyed memory may move a window the user just opened.
            log("adopt: \(win.app.localizedName ?? "?") \"\(win.title.prefix(30))\" → \(win.workspace)"
                + " (\(why ?? "new window")) current=\(store.current)")
            if let weight = savedWeight(for: win) { win.weight = weight }
            store.add(win, to: win.workspace)
        }
    }

    /// Drop windows that are really gone — but not the ones a scan merely failed to see.
    ///
    /// A full-screen transition, a Space switch or a busy app can make `AXWindows` return nothing
    /// for a moment. Two consecutive misses are required before a window is forgotten, and a window
    /// that reports itself full-screen is removed immediately because that is deliberate.
    private func pruneResilient(live: Set<CFHashCode>, pid: pid_t?, responsive: Set<pid_t>) {
        var doomed: [Win] = []
        var needsConfirmation = false
        // Not one app answered. That is the Accessibility system being unavailable — a Space
        // transition, a full-screen animation, a phone call holding the display — and it is never
        // evidence that every window closed. Pruning on it is what put every window on one desktop.
        let blind = responsive.isEmpty
        for (hash, win) in store.byHash {
            // A process that is gone cannot own a window, whichever app this sweep was for.
            // Testing it before the per-pid filter is the difference between releasing the pane
            // at once and holding a ghost pane until some unrelated full sweep happens: a browser
            // that quit right after a Space change left the remaining window at part width.
            if NSRunningApplication(processIdentifier: win.pid) == nil {
                doomed.append(win)
                continue
            }
            if let pid, win.pid != pid { continue }
            if live.contains(hash) {
                missedScans[hash] = 0
                continue
            }
            if AX.isFullScreen(win.el) {
                doomed.append(win)
                continue
            }
            // A hidden app reports no windows at all, which is not the same as having closed them.
            // Forgetting them here meant Cmd-H lost the window's workspace, and unhiding dumped it
            // onto whatever workspace happened to be current. That reasoning only applies to
            // regular apps: a menu-bar (accessory) app has no Cmd-H state, so an empty answer with
            // the window absent means it was ordered out and its pane must be released.
            if win.app.isHidden, win.app.activationPolicy == .regular {
                // Keep the entry — Cmd-H must not lose the workspace — but stop it holding a
                // pane: a hidden window is not part of the screen anyone is looking at.
                win.visible = false
                missedScans[hash] = 0
                continue
            }
            // If the owning app answered this scan with at least one window, then it is alive and
            // talking to us — so this particular window really has closed, and its pane must be
            // released immediately or the other windows never expand into the gap.
            if responsive.contains(win.pid) || NSRunningApplication(processIdentifier: win.pid) == nil {
                doomed.append(win)
                continue
            }
            if blind {
                // Keep the window and every bit of its state. A later sweep, taken while
                // Accessibility is answering again, decides whether it is really gone.
                needsConfirmation = true
                continue
            }
            // The app did not answer this sweep. That is silence, not evidence — a Space
            // transition, a full-screen animation, a call banner, or simply a busy app. The window
            // is only forgotten if the window server no longer has it, which is the one source that
            // keeps answering when Accessibility does not.
            let misses = (missedScans[hash] ?? 0) + 1
            missedScans[hash] = misses
            if misses >= 3, cgWindowCount(pid: win.pid) == 0 {
                doomed.append(win)
            } else {
                needsConfirmation = true
            }
        }
        for win in doomed {
            remember(win)
            store.remove(win)
            missedScans[win.hash] = nil
        }
        if store.byHash.isEmpty, !doomed.isEmpty {
            lastOutageAt = Date()
        }
        // A single miss means "the scan may have failed"; confirm quickly rather than waiting for
        // the next unrelated event, so a closed window never leaves a permanent hole.
        if needsConfirmation {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.refresh()
            }
        }
    }

    /// Windows confirmed to be parked, keyed by AX hash.
    ///
    /// Re-reading every other workspace's frame on every pass is the most expensive thing the
    /// manager does routinely: one or two Accessibility round trips per hidden window, on every
    /// activation and every switch, into apps that are napping in the background. A parked
    /// window only becomes visible again when its app is activated or unhidden, when the Space
    /// or the screen changes, or when Pulsar itself lays it out — so those events clear this
    /// memory and a window already known parked costs no read at all.
    private var parkedKnown: Set<CFHashCode> = []

    /// Forget that windows are parked: one app's after it activates, changes visibility or hides;
    /// every window's after a Space, screen or wake change.
    private func forgetParked(pid: pid_t? = nil) {
        guard let pid else { parkedKnown.removeAll(); return }
        for win in store.byHash.values where win.pid == pid { parkedKnown.remove(win.hash) }
    }

    private func parkOtherWorkspaces() {
        let currentHashes = Set(store.windows(store.current).map(\.hash))
        let visible = axVisibleFrame
        let screen = axScreenFrame
        parkedKnown = parkedKnown.filter { store.byHash[$0] != nil }
        // Whatever is on screen now is not parked, however it got here.
        parkedKnown.subtract(currentHashes)

        for (hash, win) in store.byHash where !currentHashes.contains(hash) {
            if parkedKnown.contains(hash) { continue }
            let app = win.app.localizedName ?? "?"
            guard let actual = AX.currentFrame(win.el) else { continue }
            // Never touch a window covering the whole screen (full-screen video that has not
            // flagged itself AXFullScreen yet). Same frame the parked check uses — one read.
            if actual.width >= screen.width - 1 && actual.height >= screen.height - 1 { continue }
            if isParked(actual, visible: visible) {
                parkedKnown.insert(hash)
                continue
            }

            // Park at the BOTTOM-LEFT corner, not far off to the left.
            //
            // The window server clamps a window to keep a sliver on screen: asking for x = -30000
            // yields x = -(width - ~40), still plainly visible. The way around it is to move the
            // window so its top sits 1 pt past the bottom edge and its right edge 1 pt inside the
            // left edge: the clamp then leaves a single pixel, which is invisible.
            let p = CGPoint(x: visible.minX - actual.width + 1, y: visible.maxY - 1)
            AX.setPosition(win.el, p)

            if let after = AX.currentFrame(win.el), !isParked(after, visible: visible) {
                log("park failed: \(app) still at \(Int(after.minX)),\(Int(after.minY)) "
                    + "\(Int(after.width))x\(Int(after.height))")
            } else {
                parkedKnown.insert(hash)
            }
        }
    }

    /// Re-derive every weight in the workspace from the sizes the windows actually have.
    ///
    /// This is what makes a manual resize stick. A tiling WM normally recomputes geometry from
    /// weights on every pass, so a divider drag is undone at the next refresh — which feels like
    /// the app "randomly" resetting the split. By folding the current widths back into the weights
    /// before laying out, the ratio the user chose becomes the ratio the layout reproduces.
    ///
    /// Normalising all windows together (rather than scaling the one that moved) keeps the ratio
    /// exact and prevents drift across repeated drags.
    private func adoptExternalSizes(_ wins: [Win], frames: [CGRect?]) {
        guard wins.count > 1 else { return }

        var externallyResized = false
        var widths: [CGFloat] = []
        for (win, frame) in zip(wins, frames) {
            guard let actual = frame else { widths.append(win.frame.width); continue }
            let widthDelta = abs(actual.width - win.frame.width)
            let heightSame = abs(actual.height - win.frame.height) < 2
            if heightSame && widthDelta > 4 {
                // A window refusing to shrink to its cell is reporting its minimum, not asking to
                // be bigger; that is recorded separately and must not skew the weights.
                let isKnownClamp = actual.width > win.frame.width
                    && (store.minWidth[win.hash].map { abs(actual.width - $0) < 2 } ?? false)
                if !isKnownClamp { externallyResized = true }
            }
            widths.append(actual.width)
        }
        guard externallyResized else { return }

        let smallest = widths.min() ?? 1
        guard smallest > 1 else { return }
        for (win, width) in zip(wins, widths) {
            win.weight = min(max(width / smallest, 0.2), 12)
        }
        log("adopted manual sizes: " + wins.map { "\(Int($0.weight * 100))" }.joined(separator: "/"))
        saveImmediately()
    }

    // MARK: - following the app you just clicked

    /// Jump to the workspace that holds the activated app's window.
    ///
    /// This is what makes the Dock and Cmd-Tab behave: clicking an app that lives on another
    /// desktop takes you there instead of doing nothing because its window is parked off-screen.
    /// It deliberately does nothing when the app is already on the current workspace, which also
    /// stops it from fighting a workspace switch the user just made with a hotkey.
    private func followActivation(_ app: NSRunningApplication) {
        log("activation: \(app.localizedName ?? "?") enabled=\(enabled) follow=\(followAppAcrossWorkspaces)")
        guard enabled, followAppAcrossWorkspaces else { return }
        guard app.processIdentifier != getpid() else { return }

        // A switch focuses a window, which activates its app, which posts an activation notification
        // a moment later. Following that would undo the switch the user just asked for — so an
        // explicit switch silences follow until the echo has passed.
        guard Date().timeIntervalSince(lastSwitchAt) > 0.5 else { return }

        let appWindows = store.byHash.values.filter { $0.pid == app.processIdentifier }
        log("  app windows: \(appWindows.map { "\($0.workspace)" }.joined(separator: ",")) current=\(store.current)")
        guard !appWindows.isEmpty else { return }        // freshly launched: nothing to follow yet

        // Prefer the window the user last worked in, so a multi-window app lands where they left it.
        let target: Win?
        if let last = lastFocused, last.pid == app.processIdentifier,
           appWindows.contains(where: { $0 === last }) {
            target = last
        } else {
            target = appWindows.first
        }
        guard let window = target else { return }
        guard window.workspace != store.current else { return }

        // If this app already has a window on the current workspace, there is nothing to follow.
        //
        // Without this the app's *other* window could drag the user away from the desktop they are
        // looking at — and with focus-follows-mouse on, the pointer then immediately pulled focus
        // back to the app that was still visible here, so the two fed each other: switch, hover,
        // switch back, at two switches a second until the mouse moved.
        guard !appWindows.contains(where: { $0.workspace == store.current }) else { return }

        switchWorkspace(window.workspace, from: "follow")
        setFocus(window)
    }

    // MARK: - quitting

    /// Bring every window back on screen, at full size, when Pulsar quits.
    ///
    /// Each window ends up looking the way its own desktop looked — one window, the whole visible
    /// frame — instead of a cascade of shrinking panes. They therefore sit on top of one another:
    /// the active app is raised last so it is the one in front, and Cmd-Tab reaches the rest. Sizes
    /// are never smaller than the screen, so the next launch has no clamped geometry to undo.
    func unparkAll() {
        let visible = axVisibleFrame
        // Active app last, so it is raised last and stays in front.
        let windows = Array(store.byHash.values).sorted {
            let left = $0.app.isActive ? 1 : 0
            let right = $1.app.isActive ? 1 : 0
            if left != right { return left < right }
            return ($0.app.localizedName ?? "") < ($1.app.localizedName ?? "")
        }
        guard !windows.isEmpty else { return }

        for win in windows {
            // Full frame, exactly what a lone window on a workspace gets from the layout.
            AX.setFrame(win.el, visible)
            win.frame = visible
            // Position alone does not decide stacking: raise each in turn so the order above is the
            // order on screen, rather than whichever app macOS last activated.
            AX.raise(win.el)
        }
        log("quit: sized \(windows.count) windows to the full frame")
    }

    /// Save placement, then leave the desktop usable. Called from the menu, SIGTERM and terminate.
    func prepareForQuit() {
        saveWork?.cancel()
        saveState()
        unparkAll()
    }

    // MARK: - watching individual windows

    /// Watch an app's windows directly.
    ///
    /// App-level notifications say nothing about a single window closing: without this, closing one
    /// window of a running app leaves a hole in the layout until some unrelated event triggers a
    /// refresh. These notifications arrive immediately and cost nothing while idle.
    private func ensureObserver(for app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard axObservers[pid] == nil else { return }

        var observer: AXObserver?
        let callback: AXObserverCallback = { observer, element, notification, refcon in
            guard let refcon else { return }
            let controller = Unmanaged<Controller>.fromOpaque(refcon).takeUnretainedValue()
            controller.watchFired(observer: observer, element: element,
                                  notification: notification as String? ?? "")
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }

        let element = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let notifications = [
            kAXWindowCreatedNotification,
            kAXUIElementDestroyedNotification,
            kAXWindowMiniaturizedNotification,
            kAXWindowDeminiaturizedNotification,
        ]
        for note in notifications {
            AXObserverAddNotification(observer, element, note as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        axObservers[pid] = observer
    }

    /// Any observed window event: re-scan everything. Coalesced, because a window closing typically
    /// emits more than one notification, and title/app changes emit several more.
    /// A destroyed element only matters if it was a window we were tiling. App-level observers also
    /// report menus, tooltips and popovers being torn down, and treating those as layout changes is
    /// what made the app burn 2.5% CPU while sitting idle.
    private func watchFired(observer: AXObserver, element: AXUIElement, notification: String) {
        if notification == (kAXUIElementDestroyedNotification as String),
           store.byHash[CFHash(element)] == nil {
            return
        }

        // Only the app that changed needs re-scanning.
        guard let pid = axObservers.first(where: { $0.value == observer })?.key else { return }
        appRefreshWork[pid]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.refresh(app: pid)
        }
        appRefreshWork[pid] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: work)

        // A freshly created window is often not readable yet when the notification arrives: the
        // element exists before it has a title, a frame or a settable position, so the scan that
        // runs 40 ms later can miss it and no second notification ever comes. Re-scan once the
        // window has settled.
        if notification == (kAXWindowCreatedNotification as String) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                self?.refresh(app: pid)
            }
        }
    }

    // MARK: - focus follows mouse

    /// A global monitor is only installed while the feature is on: with it off, the app must not
    /// wake for mouse movement at all.
    private func updateMouseMonitor() {
        if let monitor = mouseMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMonitor = nil
        }
        guard focusFollowsMouse else { return }

        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            self?.scheduleHoverFocus()
        }
    }

    /// Coalesce movement: crossing three windows in a flick should cost one focus change, not three.
    private func scheduleHoverFocus() {
        hoverWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hoverFocus() }
        hoverWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10, execute: work)
    }

    private func hoverFocus() {
        guard enabled, focusFollowsMouse else { return }
        guard Date() >= hoverSuppressedUntil else { return }
        guard NSEvent.pressedMouseButtons == 0 else { return }   // never steal focus mid-drag
        _ = focusWindowUnderCursor()
    }

    /// Focus the window under the pointer, if it is on the current workspace.
    ///
    /// The layout is non-overlapping, so the pointer can only be inside one pane — the pick is
    /// deterministic and there is no stacking order to reason about.
    @discardableResult
    private func focusWindowUnderCursor() -> Bool {
        guard let screen = NSScreen.screens.first ?? NSScreen.main else { return false }
        let pointer = NSEvent.mouseLocation
        // NSEvent uses bottom-left origin, Accessibility uses top-left.
        let point = CGPoint(x: pointer.x, y: screen.frame.height - pointer.y)

        let windows = store.windows(store.current)
        guard let hit = windows.first(where: { $0.frame.contains(point) }) else { return false }
        guard hit.hash != lastHoverHash else { return true }
        lastHoverHash = hit.hash

        if AX.bool(hit.el, kAXFocusedAttribute as CFString) != true {
            setFocus(hit)
            log("focus follows mouse: \(hit.title.prefix(28))")
        }
        return true
    }

    private func isParked(_ frame: CGRect, visible: CGRect) -> Bool {
        frame.minY >= visible.maxY - 2 || frame.maxX <= visible.minX + 2
    }

    /// How many windows the window server still attributes to this process.
    ///
    /// Used as ground truth when Accessibility goes quiet. `CGWindowListCopyWindowInfo` keeps
    /// answering during Space transitions, full-screen animations and hung apps, so it can tell
    /// "the app has no windows" apart from "the app is not talking to us right now".
    private func cgWindowCount(pid: pid_t) -> Int {
        guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            return -1
        }
        var count = 0
        for entry in list where (entry[kCGWindowOwnerPID as String] as? pid_t) == pid {
            count += 1
        }
        return count
    }

    /// A frame that differs by a point or less is the same frame.
    ///
    /// The screen is 1019 pt tall, so splitting it three ways asks for 339.67 pt and macOS lands on
    /// 340. Comparing exactly meant every pass rewrote those windows: constant Accessibility traffic,
    /// visible jitter, and a log full of off-by-one "refusals" that were not refusals at all.
    private func frameMatches(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 1) -> Bool {
        abs(a.minX - b.minX) <= tolerance
            && abs(a.minY - b.minY) <= tolerance
            && abs(a.width - b.width) <= tolerance
            && abs(a.height - b.height) <= tolerance
    }

    // MARK: - layout

    /// Push the current workspace's layout to the system.
    ///
    /// Geometry is re-read from the window before every write. The cache is only a hint; treating
    /// it as truth is what allowed stale windows to stay overlapping.
    func apply(attempt: Int = 0) {
        guard enabled else { return }
        let rect = axVisibleFrame
        // Invisible windows (hidden app, ordered-out utility) keep their workspace but take no
        // space; otherwise the window beside them stays pinned at part width forever.
        let current = store.windows(store.current).filter { $0.visible }
        if current.isEmpty {
            // Nothing to tile here, but other workspaces are still hidden: bailing out early left
            // their windows sitting over this one.
            parkOtherWorkspaces()
            return
        }

        // 1–2 windows: a plain split (this is how the machine is actually used).
        // 3+: a grid. Slicing one row thin enough for 7 windows drops panes below the minimum
        // width apps accept, and a window that cannot shrink overruns its cell into its neighbour.
        // The grid keeps panes usable and still partitions the screen exactly.
        // One frame read per window, reused by the weight check and the layout write below.
        let actualBefore: [CGRect?] = current.map { AX.currentFrame($0.el) }
        adoptExternalSizes(current, frames: actualBefore)

        let minWidths = current.map { store.minWidth[$0.hash] ?? Layout.unknownMinimum }
        let minHeights = current.map { store.minHeight[$0.hash] ?? Layout.unknownMinimum }

        // 1–2 windows: a plain split (this is how the machine is actually used).
        // 3+: a grid. Slicing one row thin enough for 7 windows drops panes below the minimum
        // width apps accept, and a window that cannot shrink overruns its cell into its neighbour.
        // The grid keeps panes usable and still partitions the screen exactly.
        let frames: [CGRect]
        if current.count <= 2 {
            let mins = store.orientation == .horizontal ? minWidths : minHeights
            let maxes = (store.orientation == .horizontal ? minWidths : minHeights).indices.map { i in
                store.orientation == .horizontal
                    ? (store.maxWidth[current[i].hash] ?? .greatestFiniteMagnitude)
                    : (store.maxHeight[current[i].hash] ?? .greatestFiniteMagnitude)
            }
            frames = Layout.frames(weights: current.map(\.weight),
                                   minimums: mins,
                                   maximums: maxes,
                                   in: rect,
                                   orientation: store.orientation)
        } else {
            // Reduce the column count until every cell is at least as wide as the widest minimum
            // observed among the windows in this workspace.
            let widestKnown = minWidths.max() ?? 1
            var cols = Layout.preferredColumns(for: current.count)
            while cols > 1 && rect.width / CGFloat(cols) < widestKnown {
                cols -= 1
            }
            frames = Layout.grid(weights: current.map(\.weight),
                                 minWidths: minWidths,
                                 minHeights: minHeights,
                                 in: rect,
                                 columns: cols)
        }

        var clamped = 0
        var narrowed = 0
        for (i, pair) in zip(current, frames).enumerated() {
            let (win, frame) = pair
            // Defensive: a window may have gone full-screen between refresh and apply.
            if AX.bool(win.el, "AXFullScreen" as CFString) == true { continue }
            guard let actual = actualBefore[i], !frameMatches(actual, frame) else { continue }

            AX.setFrame(win.el, frame)
            win.frame = frame

            guard let after = AX.currentFrame(win.el) else { continue }

            // The app clamped itself to its own minimum: it is bigger than the cell offered.
            // Remember it so the next pass allocates around it instead of fighting it.
            //
            // Two agreeing sightings, like the maximum below: a single frame that is bigger than the
            // cell can also be an animation in flight or a setFrame that silently did nothing.
            // Believing one of those poisoned Helium's minimum at 1655 pt, which over-subscribed the
            // screen and forced the even-split fallback — the exact gap this is fixing.
            if after.width > frame.width + 2 {
                clamped += 1
                if let recorded = store.minWidth[win.hash], recorded >= after.width - 2 {
                    // Already known; nothing to learn.
                } else if let seen = store.pendingMinWidth[win.hash], abs(seen - after.width) <= 2 {
                    store.minWidth[win.hash] = after.width
                    store.pendingMinWidth.removeValue(forKey: win.hash)
                    persistMinimum(app: win.app, width: after.width, height: nil)
                    let app = win.app.localizedName ?? "?"
                    log("min width learned: \(app) = \(Int(after.width)) (cell was \(Int(frame.width)))")
                } else {
                    store.pendingMinWidth[win.hash] = after.width
                }
            } else if let recorded = store.minWidth[win.hash], after.width < recorded - 2 {
                // Proof the recorded minimum was wrong: the app is demonstrably narrower than the
                // floor we invented for it. Trust the observation, not the memory.
                store.minWidth[win.hash] = after.width
                store.pendingMinWidth.removeValue(forKey: win.hash)
                persistMinimum(app: win.app, width: after.width, height: nil)
                let app = win.app.localizedName ?? "?"
                log("min width corrected: \(app) = \(Int(after.width)) (was \(Int(recorded)))")
            }
            // The mirror case: the app refused to *grow*. System Settings stops at 757 pt, so the
            // cell it was given is never filled and the leftover shows as a gap at the screen edge.
            // One sighting can be an animation in progress, so it takes two before it is believed.
            if after.width < frame.width - 2 {
                narrowed += 1
                let seen = store.pendingMaxWidth[win.hash]
                if let seen, abs(seen - after.width) <= 2, store.maxWidth[win.hash] != after.width {
                    store.maxWidth[win.hash] = after.width
                    store.pendingMaxWidth.removeValue(forKey: win.hash)
                    // A minimum above the ceiling is the same number learned from the other side.
                    if let min = store.minWidth[win.hash], min > after.width {
                        store.minWidth[win.hash] = after.width
                        persistMinimum(app: win.app, width: after.width, height: nil)
                    }
                    log("max width learned: \(win.app.localizedName ?? "?") = \(Int(after.width)) "
                        + "(cell was \(Int(frame.width)))")
                } else {
                    store.pendingMaxWidth[win.hash] = after.width
                }
            } else if after.width > frame.width + 2 {
                // It accepted a wider frame than it once refused: the ceiling was transient.
                store.maxWidth.removeValue(forKey: win.hash)
                store.pendingMaxWidth.removeValue(forKey: win.hash)
            }
            if after.height < frame.height - 2 {
                let seen = store.pendingMaxHeight[win.hash]
                if let seen, abs(seen - after.height) <= 2, store.maxHeight[win.hash] != after.height {
                    store.maxHeight[win.hash] = after.height
                    store.pendingMaxHeight.removeValue(forKey: win.hash)
                } else {
                    store.pendingMaxHeight[win.hash] = after.height
                }
            } else if after.height > frame.height + 2 {
                store.maxHeight.removeValue(forKey: win.hash)
                store.pendingMaxHeight.removeValue(forKey: win.hash)
            }

            if after.height > frame.height + 2 {
                clamped += 1
                if let recorded = store.minHeight[win.hash], recorded >= after.height - 2 {
                    // known
                } else if let seen = store.pendingMinHeight[win.hash], abs(seen - after.height) <= 2 {
                    store.minHeight[win.hash] = after.height
                    store.pendingMinHeight.removeValue(forKey: win.hash)
                    persistMinimum(app: win.app, width: nil, height: after.height)
                    let app = win.app.localizedName ?? "?"
                    log("min height learned: \(app) = \(Int(after.height)) (cell was \(Int(frame.height)))")
                } else {
                    store.pendingMinHeight[win.hash] = after.height
                }
            } else if let recorded = store.minHeight[win.hash], after.height < recorded - 2, after.height > 0 {
                store.minHeight[win.hash] = after.height
                store.pendingMinHeight.removeValue(forKey: win.hash)
                persistMinimum(app: win.app, width: nil, height: after.height)
            }
            if !frameMatches(after, frame), !refusalsLogged.contains(win.hash) {
                refusalsLogged.insert(win.hash)
                let app = win.app.localizedName ?? "?"
                log("refused geometry: \(app) wanted \(Int(frame.width))x\(Int(frame.height)) "
                    + "at \(Int(frame.minX)),\(Int(frame.minY)) "
                    + "got \(Int(after.width))x\(Int(after.height)) at \(Int(after.minX)),\(Int(after.minY))")
            }
        }

        // Keep weights honest: restate them in terms of the sizes the layout actually produced.
        // A window clamped to its minimum leaves its weight inflated, and then the next shrink
        // command appears to do nothing — the weight moves but the split cannot. Re-deriving from
        // the achieved frames keeps one weight unit equal to one "smallest pane" and makes every
        // subsequent adjustment visible.
        if current.count > 1, store.orientation == .horizontal {
            let widths = frames.map(\.width)
            if let smallest = widths.min(), smallest > 1, widths.count == current.count {
                for (win, width) in zip(current, widths) {
                    win.weight = min(max(width / smallest, 0.2), 12)
                }
            }
        }

        // Every path through apply ends here, including the targeted refresh that runs when a
        // window is created, so windows belonging to other workspaces are always hidden again.
        parkOtherWorkspaces()

        // Re-lay out with what we just learned. Bounded: each retry either reduces the column count
        // or is the last one, so this cannot spin.
        if (clamped > 0 || narrowed > 0) && attempt < 2 {
            apply(attempt: attempt + 1)
        }
    }

    // MARK: - commands

    /// Which window a hotkey should act on, in order of trustworthiness.
    ///
    /// 1. a window that reports `AXFocused`;
    /// 2. the frontmost app's `AXFocusedWindow` — covers apps that don't expose per-window focus;
    /// 3. the last window we focused or saw focused, if it is still on this workspace;
    /// 4. the first window, so a hotkey is never a no-op.
    ///
    /// Falling straight to (4) is what makes "move" act on the wrong window: with several apps
    /// open, "the first window in the list" is rarely the one the user is looking at.
    func focused() -> Win? {
        let list = store.windows(store.current)
        guard !list.isEmpty else { return nil }

        if let hit = list.first(where: { AX.bool($0.el, kAXFocusedAttribute as CFString) == true }) {
            lastFocused = hit
            log("focused via AXFocused: \(hit.title.isEmpty ? "?" : hit.title)")
            return hit
        }
        if let app = NSWorkspace.shared.frontmostApplication {
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            if let el = AX.element(axApp, kAXFocusedWindowAttribute as CFString),
               let win = store.byHash[CFHash(el)],
               list.contains(where: { $0 === win }) {
                lastFocused = win
                log("focused via frontmost app AXFocusedWindow: \(win.title)")
                return win
            }
        }
        if let last = lastFocused, list.contains(where: { $0 === last }) {
            log("focused via lastFocused: \(last.title)")
            return last
        }
        log("focused via fallback (first window): \(list[0].title)")
        return list[0]
    }

    /// Pane geometry on the current workspace, in list order: the same frames `apply` lays out, so
    /// directional commands follow what is on screen rather than the order windows were added.
    private func currentPaneFrames(_ list: [Win]) -> [CGRect] {
        list.map { $0.frame }
    }

    func focus(_ direction: Direction) {
        refresh()
        let list = store.windows(store.current)
        guard let win = focused(), let i = list.firstIndex(where: { $0 === win }) else { return }
        guard let j = Layout.neighbour(from: i, frames: currentPaneFrames(list),
                                       direction: direction) else { return }
        setFocus(list[j])
    }

    func move(_ direction: Direction) {
        refresh()
        let list = store.windows(store.current)
        guard let win = focused(), let i = list.firstIndex(where: { $0 === win }) else { return }
        guard let j = Layout.neighbour(from: i, frames: currentPaneFrames(list),
                                       direction: direction) else { return }
        // Swap with the neighbour: the window takes the neighbour's slot and vice versa.
        store.swap(win, list[j])
        apply()
        setFocus(win)
        saveImmediately()
    }

    func resize(grow: Bool) {
        guard let win = focused() else { return }
        win.weight = min(max(win.weight * (grow ? 1.25 : 0.8), 0.2), 5)
        apply()
    }

    func toggleOrientation() {
        store.orientation = store.orientation.opposite
        apply()
        scheduleSave()
    }

    func switchWorkspace(_ name: String, from source: String = "direct") {
        guard store.current != name else { return }
        if source == "hotkey", Date() < wakeQuietUntil {
            log("hotkey \(name) ignored: workspace hotkeys sleep through the wake settle")
            return
        }
        let started = CFAbsoluteTimeGetCurrent()
        defer {
            let ms = (CFAbsoluteTimeGetCurrent() - started) * 1000
            log(String(format: "switch %@ took %.1f ms (%@)", name, ms, source))
        }
        store.current = name
        hoverSuppressedUntil = Date().addingTimeInterval(0.4)
        lastSwitchAt = Date()
        saveImmediately()
        // No rescan: the set of windows did not change, only which ones are visible.
        // apply() parks the workspaces that were just hidden on its way out, so a second
        // explicit pass here was pure duplicated Accessibility traffic.
        apply()
        if focusFollowsMouse, focusWindowUnderCursor() { return }
        if let first = store.windows(name).first { setFocus(first) }
    }

    func moveToWorkspace(_ name: String) {
        guard let win = focused() else { return }
        store.move(win, to: name)
        saveImmediately()
        apply()
        if let next = store.windows(store.current).first { setFocus(next) }
    }

    private func setFocus(_ win: Win) {
        lastFocused = win
        AX.setBool(win.el, kAXMainAttribute as CFString, true)
        AX.setBool(win.el, kAXFocusedAttribute as CFString, true)
        // activate() is a ~10-20 ms trip through LaunchServices; skip it when the app is already
        // in front, which is the common case when moving focus inside one app.
        if !win.app.isActive { win.app.activate(options: []) }
    }

    // MARK: - menu bar

    var aboutWindow: NSWindow?
    var settingsWindow: NSWindow?
    var onboardingWindow: NSWindow?
    var onboardingBody: NSView?
    var onboardingNext: NSButton?
    var onboardingBack: NSButton?
    var onboardingSkip: NSButton?
    var onboardingDots: NSTextField?
    var onboardingStep = 0
    var onboardingTimer: Timer?
    var whatsNewWindow: NSWindow?
    var helpWindow: NSWindow?
    /// Whether to put windows back where they were on launch.
    var restoreOnLaunch = true

    /// Modifier used by every shortcut, so the whole scheme can be moved off Option.
    var hotkeyModifierName: String {
        UserDefaults.standard.string(forKey: "hotkeyModifier") ?? "option"
    }

    var hotkeyModifier: UInt32 {
        switch hotkeyModifierName {
        case "control": return UInt32(controlKey)
        case "command": return UInt32(cmdKey)
        default:        return UInt32(optionKey)
        }
    }

    private func buildMenuBar() {
        installStatusItem()
    }

    @objc func toggleEnabled(_ sender: NSMenuItem) {
        enabled.toggle()
        sender.state = enabled ? .on : .off
        if enabled { refresh() }
    }

    @objc func reloadNow() {
        refresh()
    }

    @objc func quit() {
        prepareForQuit()
        NSApp.terminate(nil)
    }

    /// Deep link into the exact pane, so the permission is two clicks away and not a hunt.
    @objc func showGettingStarted() { showOnboarding(force: true) }

    @objc func openAccessibility() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }
}

/// Log to stderr *and* a file, because a launchd-started app has nowhere to print.
func log(_ message: String) {
    let line = "pulsar: " + message + "\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)

    let url = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/Pulsar.log")
    let data = line.data(using: .utf8)!

    // Keep the log bounded; it now records app activations, so it would otherwise grow forever.
    if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int,
       size > 512 * 1024 {
        try? FileManager.default.removeItem(at: url)
    }
    if let handle = try? FileHandle(forWritingTo: url) {
        handle.seekToEndOfFile()
        handle.write(data)
        try? handle.close()
    } else {
        try? data.write(to: url)
    }
}
