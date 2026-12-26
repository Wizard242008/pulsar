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
    private var confirmWork: DispatchWorkItem?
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
    var lostByApp: [String: (workspace: String, title: String, at: Date)] = [:]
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
    private weak var lastFocused: Win? {
        didSet { if let win = lastFocused { focusMemory[win.workspace] = win.hash } }
    }
    /// The window last focused on each workspace, so coming back lands where the user left off.
    private var focusMemory: [String: CFHashCode] = [:]
    /// Apps that let a query time out, and until when to leave them alone. Asking a hung app again
    /// on every sweep blocks the main thread — and with it every shortcut — for seconds at a time.
    private var backoffUntil: [pid_t: Date] = [:]
    private var hasPreparedForQuit = false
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
    private var previousWorkspace: String?
    var cheatSheet: NSPanel?
    /// Practice items ticked off during the tour.
    var tourDone: Set<TourTask> = []
    var updateActivity: NSBackgroundActivityScheduler?
    var enabled = true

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

    /// The screen is locked, asleep, or showing the login window.
    ///
    /// In that state apps *do* answer Accessibility, and the answer is "no windows" — which is
    /// indistinguishable from the user closing everything. Every lock used to drop and re-adopt
    /// the whole session, dozens of times a night, and each round was a chance to lose placement
    /// or pane order. Asked fresh each time instead of tracked with notifications: a missed
    /// "unlocked" must never leave the window manager asleep.
    private var isAway: Bool {
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return true }
        if let session = CGSessionCopyCurrentDictionary() as? [String: Any],
           (session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true { return true }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        return front == "com.apple.loginwindow" || front == "com.apple.ScreenSaver.Engine"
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
            LogFile.flush()
        }
        refresh()
        // Launch is the messiest moment: apps are still placing their windows, so a window can
        // look maximised for a few hundred ms. Re-check a few times, then stop for good.
        startUpdateSchedule()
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
        // Posted by macOS whenever an Accessibility switch is flipped. The one-minute poll below
        // only helps someone who grants the permission straight away.
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.accessibility.api"), object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard AXIsProcessTrusted() else { return }
                self?.refresh()
            }
        }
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
        // Paused means paused: a registered chord is swallowed even if nothing acts on it.
        guard enabled else { return }
        let focus: [(Character, Direction)] = [("h", .left), ("l", .right), ("k", .up), ("j", .down)]
        for (c, dir) in focus {
            guard let key = Key.letter(c) else { continue }
            Hotkeys.shared.register(key, modifiers: hotkeyModifier) { [weak self] in
                self?.focus(dir)
                self?.tourDid(.focus)
            }
            Hotkeys.shared.register(key, modifiers: hotkeyModifier | UInt32(shiftKey)) { [weak self] in
                self?.move(dir)
            }
        }

        Hotkeys.shared.register(.minus, modifiers: hotkeyModifier) { [weak self] in self?.resize(grow: false) }
        Hotkeys.shared.register(.equal, modifiers: hotkeyModifier) { [weak self] in self?.resize(grow: true) }
        Hotkeys.shared.register(.slash, modifiers: hotkeyModifier) { [weak self] in self?.toggleOrientation() }

        Hotkeys.shared.register(.grave, modifiers: hotkeyModifier) { [weak self] in
            self?.switchBack(from: "hotkey")
            self?.tourDid(.back)
        }
        Hotkeys.shared.register(.slash, modifiers: hotkeyModifier | UInt32(shiftKey)) { [weak self] in
            self?.toggleCheatSheet()
            self?.tourDid(.cheatSheet)
        }

        // numeric workspaces
        for n in 1...9 {
            guard let key = Key.digit(n) else { continue }
            let name = String(n)
            Hotkeys.shared.register(key, modifiers: hotkeyModifier) { [weak self] in
                self?.switchWorkspace(name, from: "hotkey")
                self?.tourDid(.workspace)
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
                self?.tourDid(.workspace)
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
        // Unlocking and display wake do not post didWake, and nothing was scanned while away.
        observers.append(nc.addObserver(forName: NSWorkspace.screensDidWakeNotification,
                                        object: nil, queue: .main) { [weak self] _ in
            self?.handleWake()
        })
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            self?.handleWake(quiet: 1.0)
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            // macOS resizes windows to suit the new screen; that is not the user dragging them.
            for win in self.store.byHash.values { win.requested = nil; win.achieved = nil }
            self.forgetParked()
            self.apply()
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
    ///
    /// `quiet` is how long workspace hotkeys stay ignored. After an unlock the keyboard has
    /// already settled while the password was typed, so that path asks for much less.
    func handleWake(quiet: TimeInterval = 3.5, retries: Int = 5) {
        guard !isAway else {
            // Either still locked, in which case the unlock calls again, or just unlocked and the
            // system has not caught up yet. A few looks cover the second case.
            if retries > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.handleWake(quiet: quiet, retries: retries - 1)
                }
            }
            return
        }
        log("wake: display returned, resettling")
        lastOutageAt = Date()
        wakeQuietUntil = max(wakeQuietUntil, Date().addingTimeInterval(quiet))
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

    private func isBackingOff(_ pid: pid_t) -> Bool {
        backoffUntil[pid].map { Date() < $0 } ?? false
    }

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

    /// Scans run off the main thread, one at a time.
    ///
    /// Measured on a live session, laying out takes about a millisecond and the rest of a refresh
    /// is waiting for busy apps to answer — a browser can take a quarter of a second. Waiting on
    /// the main thread made every shortcut pressed meanwhile wait too.
    private var isScanning = false
    /// Requests that arrived during a scan. They run afterwards, since that scan may have asked
    /// before the change happened. A full one covers all the others.
    private var queuedFullScan = false
    private var queuedScans: Set<pid_t> = []
    /// Bumped whenever Pulsar moves windows. Frames scanned before a move are out of date.
    private var geometryGeneration = 0

    private typealias ScanTarget = (app: NSRunningApplication, pid: pid_t)
    private typealias ScanAnswer = (windows: [AX.Snapshot]?, seconds: Double)

    private func refresh(only: pid_t?) {
        guard enabled, !isAway, !hasPreparedForQuit else { return }
        if isScanning {
            if let only { queuedScans.insert(only) } else { queuedFullScan = true }
            return
        }

        // Regular apps, plus any app we already hold a window for. Accessory (menu-bar) apps own no
        // tiled windows and adopting a popover as a pane is worse than ignoring it — but a window
        // once adopted from one has to keep being swept, or it is never pruned when its owner
        // orders it out instead of destroying it. Closing Tailscale's window left a 600 pt pane in
        // the plan and Helium pinned at 1080 pt on a 1680 pt screen, because the sweep skipped the
        // app that owned the orphan.
        let trackedPids = Set(store.byHash.values.map(\.pid))
        let known = Set(store.byHash.keys)
        let candidates: [NSRunningApplication]
        if let only {
            candidates = NSRunningApplication(processIdentifier: only).map { [$0] } ?? []
        } else {
            candidates = NSWorkspace.shared.runningApplications
        }
        let ignored = ignoredApps
        let apps: [ScanTarget] = candidates.map { (app: $0, pid: $0.processIdentifier) }.filter {
            $0.pid != getpid() && !ignored.contains($0.app.bundleIdentifier ?? "") && ($0.app.activationPolicy == .regular || trackedPids.contains($0.pid))
        }
        for item in apps { ensureObserver(for: item.app) }

        // nil means the app never answered: a Space transition, a full-screen animation, or a
        // phone call holding the display. That is not the same as "this app has no windows",
        // and the two must never be confused — see `AX.scan`.
        let skip = Set(apps.map(\.pid).filter { Date() < blindUntil || isBackingOff($0) })
        let generation = geometryGeneration
        let duringTransition = inSpaceTransition
        isScanning = true
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let started = CFAbsoluteTimeGetCurrent()
            let answers = AX.concurrently(apps.count) { i -> ScanAnswer in
                let pid = apps[i].pid
                if skip.contains(pid) { return (nil, 0) }
                let asked = CFAbsoluteTimeGetCurrent()
                let windows = AX.scan(pid, known: known)
                return (windows, CFAbsoluteTimeGetCurrent() - asked)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.isScanning = false
                self.absorb(answers, from: apps, only: only, scanStarted: started,
                            framesValid: generation == self.geometryGeneration,
                            duringTransition: duringTransition)
                self.runQueuedScans()
            }
        }
    }

    private func runQueuedScans() {
        if queuedFullScan {
            queuedFullScan = false
            queuedScans.removeAll()
            refresh()
        } else if let next = queuedScans.popFirst() {
            refresh(app: next)
        }
    }

    /// Take in what a scan found: update, forget, adopt, lay out. Main thread only.
    private func absorb(_ answers: [ScanAnswer], from apps: [ScanTarget], only: pid_t?,
                        scanStarted: CFAbsoluteTime, framesValid: Bool, duringTransition: Bool) {
        // Things may have changed while the apps were answering.
        guard enabled, !isAway, !hasPreparedForQuit else { return }
        let now = CFAbsoluteTimeGetCurrent()
        var slowest = ""
        if let worst = answers.indices.max(by: { answers[$0].seconds < answers[$1].seconds }) {
            slowest = String(format: ", slowest %@ %.1f", apps[worst].app.localizedName ?? "?", answers[worst].seconds * 1000)
        }
        defer {
            let ended = CFAbsoluteTimeGetCurrent()
            if ended - scanStarted > 0.008 {
                log(String(format: "refresh took %.1f ms (scan %.1f, layout %.1f%@)", (ended - scanStarted) * 1000,
                           (now - scanStarted) * 1000, (ended - now) * 1000, slowest))
            }
        }

        var live = Set<CFHashCode>()
        var responsive = Set<pid_t>()
        // Elements found this sweep that are not tracked yet. They are adopted only *after* pruning,
        // so a window whose AX element was re-created — which is what a Space transition does — can
        // read the workspace its predecessor was recorded under. Adopting first meant the new
        // element could not see the old one, and every window drifted onto the current desktop.
        var found: [(window: AX.Snapshot, pid: pid_t, app: NSRunningApplication)] = []
        var seen = Set<CFHashCode>()

        let ignored = ignoredApps
        for (item, answer) in zip(apps, answers) {
            let (app, pid) = item
            if answer.seconds > 0.4 {
                log(String(format: "slow app: %@ took %.0f ms to answer", app.localizedName ?? "?", answer.seconds * 1000))
                if answer.windows == nil { backoffUntil[pid] = Date().addingTimeInterval(5) }
            }
            guard let windows = answer.windows else { continue }
            responsive.insert(pid)
            if ignored.contains(app.bundleIdentifier ?? "") { continue }   // ignored since the scan began
            for snapshot in windows {
                let hash = CFHash(snapshot.el)
                if snapshot.fullScreen {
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
                    if framesValid, let frame = snapshot.frame {
                        tracked.frame = frame
                        tracked.frameReadAt = now
                    }
                    tracked.storedTitle = snapshot.title
                    tracked.visible = !app.isHidden
                    // Every app has a focused window of its own; only the active app's is the user's.
                    if snapshot.focused, app.isActive { lastFocused = tracked }
                } else if seen.insert(hash).inserted {
                    found.append((snapshot, pid, app))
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
        if inSpaceTransition || duringTransition {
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
                appRefreshWork.removeValue(forKey: pid)
            }
            backoffUntil = backoffUntil.filter { $0.value > Date() }
        }
        adopt(found)
        if hasCompletedFirstRefresh {
            apply()                   // also parks whatever belongs to other workspaces
        } else {
            // First pass after launch: every window is on screen in some order. Bring this
            // workspace's forward, so the ones about to be parked end up behind them.
            apply(coverFirst: true)
            for win in store.panes(store.current) { AX.raise(win.el) }
            parkOtherWorkspaces()
        }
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

        // Asking is a round trip to a system service, and windows that answered already prove it.
        let trusted = !live.isEmpty || AXIsProcessTrusted()
        log("refresh ws=\(store.current) tracked=\(store.byHash.count) onScreen=\(live.count) trusted=\(trusted)")
    }

    /// Remember where a window was, before it is dropped.
    private func remember(_ win: Win) {
        let now = Date()
        recentlyLost[win.hash] = (win.workspace, now)
        lostByApp[appKey(win)] = (win.workspace, win.title, now)
    }

    /// Turn the elements found this sweep into tracked windows.
    ///
    /// Runs *after* pruning, so anything dropped in this same sweep is already remembered and a
    /// re-created element can inherit its predecessor's workspace. Without that ordering a Space
    /// transition — which replaces the AX elements — looked like every window closing and every
    /// window opening somewhere new.
    private func adopt(_ found: [(window: AX.Snapshot, pid: pid_t, app: NSRunningApplication)]) {
        // Snapshot before the loop: once the first window is added the store is non-empty, so a
        // later item would otherwise lose the restore lookup if the outage clock expired.
        let restoreLookup = inRestoreWindow || !hasCompletedFirstRefresh
        for item in found {
            let win = Win(el: item.window.el, pid: item.pid, app: item.app, workspace: store.current)
            win.storedTitle = item.window.title
            win.visible = !item.app.isHidden
            win.frame = item.window.frame ?? .zero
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
                      // Same title: that window. Another title only counts straight away; a moment
                      // later it is the user closing one window and opening the next somewhere else.
                      Date().timeIntervalSince(appLost.at) < (appLost.title == win.title ? appLossGrace : 0.5),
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
        lazy var elsewhere = isOnAnotherSpace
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
            if !isBackingOff(win.pid), AX.isFullScreen(win.el) {
                fullScreenReturn[fullScreenKey(win)] = (win.workspace, Date())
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
            //
            // Unless another Space is showing. Apps list only the windows of the Space in front, so
            // while a video plays full screen all the others answer, truthfully, "none". A window
            // that was closed no longer answers for itself; one waiting on its own Space does.
            if responsive.contains(win.pid) {
                if elsewhere, AX.stillExists(win.el) {
                    missedScans[hash] = 0
                    continue
                }
                doomed.append(win)
                continue
            }
            if blind {
                // Keep the window and every bit of its state. A later sweep, taken while
                // Accessibility is answering again, decides whether it is really gone. Counted only
                // so the confirmation sweeps slow down: a revoked permission is silent for good.
                missedScans[hash] = (missedScans[hash] ?? 0) + 1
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
        //
        // Backs off while the answer stays the same. At a fixed 250 ms, one app that never answered
        // kept the manager sweeping the whole session four times a second for as long as it hung.
        if needsConfirmation {
            let misses = store.byHash.keys.compactMap { missedScans[$0] }.max() ?? 0
            let delay = min(0.25 * pow(2, Double(max(0, misses - 3))), 10)
            confirmWork?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.refresh() }
            confirmWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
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

    /// Move every window that is not on the current workspace off-screen.
    ///
    /// Re-checked on each refresh rather than remembered, because apps routinely restore their own
    /// saved frame when reactivated — a one-shot park leaves last desktop's windows sitting on top
    /// of this one.
    private func parkOtherWorkspaces() {
        let wins = parkCandidates()
        let (visible, screen) = (axVisibleFrame, axScreenFrame)
        record(AX.concurrently(wins.count) { Self.park(wins[$0].el, visible: visible, screen: screen) }, for: wins)
    }

    /// Hides windows after a switch. They are already covered by then, so nobody has to wait for it.
    private let hidingQueue = DispatchQueue(label: "pulsar.hiding", qos: .userInteractive)
    private let hiding = HidingPass()

    /// The number of the current hiding pass. Work belonging to an older number stops.
    private final class HidingPass {
        private let lock = NSLock()
        private var number = 0
        @discardableResult func next() -> Int { lock.lock(); defer { lock.unlock() }; number += 1; return number }
        func isCurrent(_ n: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return n == number }
    }

    /// Windows a hiding pass may be moving right now, and how many passes have yet to finish.
    private var beingHidden: Set<CFHashCode> = []
    private var hidingPasses = 0

    private func parkInBackground(attempt: Int = 0) {
        let pass = hiding.next()
        let wins = parkCandidates()
        let (visible, screen) = (axVisibleFrame, axScreenFrame)
        let elements = wins.map(\.el)
        geometryGeneration += 1
        hidingPasses += 1
        beingHidden.formUnion(wins.map(\.hash))
        hidingQueue.async { [weak self, hiding] in
            let outcomes = AX.concurrently(elements.count) { i -> Parking in
                hiding.isCurrent(pass) ? Self.park(elements[i], visible: visible, screen: screen) : .unknown
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.hidingPasses -= 1
                if self.hidingPasses == 0 { self.beingHidden.removeAll() }
                guard hiding.isCurrent(pass) else { return }
                self.record(outcomes, for: wins)
                self.retryHiding(after: pass, attempt: attempt)
            }
        }
    }

    /// A busy app can miss its turn, and then nothing would come back for its windows until the
    /// next rescan. Long enough to outlast the pause given to an app that timed out.
    private func retryHiding(after pass: Int, attempt: Int) {
        let left = store.byHash.values.contains { $0.workspace != store.current && !parkedKnown.contains($0.hash) }
        guard left, attempt < 8 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0.3 : 1)) { [weak self] in
            guard let self, self.enabled, !self.isAway, !self.hasPreparedForQuit,
                  self.hiding.isCurrent(pass) else { return }
            self.parkInBackground(attempt: attempt + 1)
        }
    }

    /// Call before putting windows back on screen: a hiding pass still under way would take them
    /// away again.
    ///
    /// Waits for the window being moved at this moment, but only if it is one of `returning`: a busy
    /// app that is on its way out must not hold up a switch.
    func stopHiding(for returning: [Win]? = nil) {
        hiding.next()
        if let returning, !returning.contains(where: { beingHidden.contains($0.hash) }) { return }
        hidingQueue.sync {}
    }

    private enum Parking { case unknown, covering, parked, failed(CGRect) }

    /// Windows of other workspaces that are not known to be parked already.
    private func parkCandidates() -> [Win] {
        let currentHashes = Set(store.windows(store.current).map(\.hash))
        parkedKnown = parkedKnown.filter { store.byHash[$0] != nil }
        // Whatever is on screen now is not parked, however it got here.
        parkedKnown.subtract(currentHashes)
        return store.byHash.values.filter {
            !currentHashes.contains($0.hash) && !parkedKnown.contains($0.hash) && !isBackingOff($0.pid)
        }
    }

    /// Move one window out of sight. Touches only its element, so several can run side by side.
    private static func park(_ el: AXUIElement, visible: CGRect, screen: CGRect) -> Parking {
        guard let actual = AX.currentFrame(el) else { return .unknown }
        // Never touch a window covering the whole screen (full-screen video that has not
        // flagged itself AXFullScreen yet). Same frame the parked check uses — one read.
        if actual.width >= screen.width - 1 && actual.height >= screen.height - 1 { return .covering }
        if isParked(actual, visible: visible) { return .parked }

        // Park past the bottom-left corner.
        //
        // The window server insists on keeping part of a window reachable: ask for a spot fully off
        // screen and it puts 40 pt back. One point inside the edge is the least it accepts, which
        // leaves a strip 1 pt wide and as tall as the title bar, plus the window's shadow. Half a
        // point looks better at first — it rounds to nothing — but the window is pulled back to
        // 40 pt within half a second (see the "probe" debug command). So the strip stays, and
        // workspace switches keep it covered instead; see `apply(coverFirst:)`.
        AX.setPosition(el, CGPoint(x: screen.minX - actual.width + 1, y: screen.maxY - 1))
        if let after = AX.currentFrame(el), !isParked(after, visible: visible) { return .failed(after) }
        return .parked
    }

    private func record(_ outcomes: [Parking], for wins: [Win]) {
        if !wins.isEmpty { geometryGeneration += 1 }
        for (win, outcome) in zip(wins, outcomes) {
            switch outcome {
            case .parked: parkedKnown.insert(win.hash)
            case .failed(let after):
                log("park failed: \(win.app.localizedName ?? "?") still at \(Int(after.minX)),\(Int(after.minY)) "
                    + "\(Int(after.width))x\(Int(after.height))")
            case .unknown, .covering: break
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
    /// Works on the axis the layout divides, one row at a time: a grid row is sliced on its own,
    /// so a drag in one must not disturb the others.
    private func adoptExternalSizes(_ wins: [Win], frames: [CGRect?], in rect: CGRect, gap: CGFloat) {
        guard wins.count > 1 else { return }
        let vertical = wins.count == 2 && store.orientation == .vertical
        func along(_ r: CGRect) -> CGFloat { vertical ? r.height : r.width }
        func across(_ r: CGRect) -> CGFloat { vertical ? r.width : r.height }

        var rows: [Int: [Int]] = [:]
        for (i, win) in wins.enumerated() {
            // A window with no layout history yet has nothing to compare against, and the ratios
            // around it are about to change anyway.
            guard let achieved = win.achieved, frames[i] != nil else { return }
            rows[vertical ? 0 : Int(achieved.minY.rounded()), default: []].append(i)
        }

        var changed = false
        for row in rows.values where row.count > 1 {
            let resized = row.map { i -> Bool in
                guard let actual = frames[i], let requested = wins[i].requested,
                      let achieved = wins[i].achieved else { return false }
                // Matching either is not a drag: apps settle a moment after the write, and an app
                // that refused the cell is reporting its own limit.
                return abs(across(actual) - across(achieved)) < 2
                    && abs(along(actual) - along(achieved)) > 4
                    && abs(along(actual) - along(requested)) > 4
            }
            let before = row.map { along(wins[$0].achieved!) + gap }
            let after = row.map { along(frames[$0]!) + gap }
            guard let weights = Layout.weights(resizedFrom: before, to: after, resized: resized,
                                               total: along(rect)) else { continue }
            for (i, weight) in zip(row, weights) { wins[i].weight = weight }
            changed = true
        }
        guard changed else { return }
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
        stopHiding()
        let visible = axVisibleFrame
        // Active app last, so it is raised last and stays in front.
        let windows = Array(store.byHash.values).sorted {
            let left = $0.app.isActive ? 1 : 0
            let right = $1.app.isActive ? 1 : 0
            if left != right { return left < right }
            return ($0.app.localizedName ?? "") < ($1.app.localizedName ?? "")
        }
        guard !windows.isEmpty else { return }

        // Full frame, exactly what a lone window on a workspace gets from the layout.
        _ = AX.concurrently(windows.count) { AX.setFrame(windows[$0].el, visible) }
        for win in windows {
            win.frame = visible
            // Position alone does not decide stacking: raise each in turn so the order above is the
            // order on screen, rather than whichever app macOS last activated.
            AX.raise(win.el)
        }
        log("quit: sized \(windows.count) windows to the full frame")
    }

    /// Save placement, then leave the desktop usable. Called from the menu, SIGTERM and terminate.
    func prepareForQuit() {
        // Quitting from the menu arrives here twice: directly, and again from willTerminate.
        guard !hasPreparedForQuit else { return }
        hasPreparedForQuit = true
        // Paused: the windows were already handed back and may have been arranged by hand since.
        guard enabled else { return }
        saveWork?.cancel()
        for win in store.byHash.values { win.refreshTitle() }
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
        guard axObservers[pid] == nil, !isBackingOff(pid) else { return }

        var observer: AXObserver?
        let callback: AXObserverCallback = { observer, element, notification, refcon in
            guard let refcon else { return }
            let controller = Unmanaged<Controller>.fromOpaque(refcon).takeUnretainedValue()
            controller.watchFired(observer: observer, element: element,
                                  notification: notification as String? ?? "")
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }

        let element = AX.appElement(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let notifications = [
            kAXWindowCreatedNotification,
            kAXUIElementDestroyedNotification,
            kAXWindowMiniaturizedNotification,
            kAXWindowDeminiaturizedNotification,
        ]
        var watching = false
        for note in notifications {
            let status = AXObserverAddNotification(observer, element, note as CFString, refcon)
            if note == kAXWindowCreatedNotification { watching = status == .success }
        }
        // An app that is still launching (or a permission not granted yet) refuses the
        // registration. Keeping the dead observer meant that app's windows were never watched
        // again until it was restarted; dropping it lets the next sweep retry.
        guard watching else { return }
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

        // Un-minimising is the user asking for the window here and now. Its remembered desktop
        // would send it straight off-screen again.
        if notification == (kAXWindowDeminiaturizedNotification as String) {
            recentlyLost[CFHash(element)] = nil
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

        let windows = store.panes(store.current)
        guard let hit = windows.first(where: { $0.frame.contains(point) }) else { return false }
        guard hit.hash != lastHoverHash else { return true }
        lastHoverHash = hit.hash

        if !hit.app.isActive || AX.bool(hit.el, kAXFocusedAttribute as CFString) != true {
            setFocus(hit)
            log("focus follows mouse: \(hit.title.prefix(28))")
        }
        return true
    }

    private static func isParked(_ frame: CGRect, visible: CGRect) -> Bool {
        frame.minY >= visible.maxY - 2 || frame.maxX <= visible.minX + 2
    }

    /// Whether the Space in front is not the one Pulsar tiles: a full-screen window, or another
    /// macOS desktop.
    ///
    /// Parked windows keep a point on screen, so on the tiling Space at least one managed app
    /// always has a window the window server calls visible.
    private var isOnAnotherSpace: Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return false }
        let pids = Set(store.byHash.values.map(\.pid))
        let (screen, visible) = (axScreenFrame, axVisibleFrame)
        return !list.contains { entry in
            guard let pid = entry[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
                  entry[kCGWindowLayer as String] as? Int == 0,
                  let raw = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: raw) else { return false }
            // The full-screen window itself may belong to a managed app.
            let covers = bounds.width >= screen.width - 1
                && (bounds.height >= screen.height - 1 || bounds.minY < visible.minY - 1)
            return !covers
        }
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
    ///
    /// `coverFirst` is for workspace switches: the arriving windows are brought to the front and the
    /// leaving ones stay put, so the caller can hide them once they are covered.
    func apply(attempt: Int = 0, coverFirst: Bool = false) {
        guard enabled, !isAway else { return }
        // Cells are laid out edge to edge on a frame inset by half a gap, then each gives up half a
        // gap on every side, so the space is the same between panes and around them.
        let gap = paneGap
        let screenArea = axVisibleFrame
        let rect = screenArea.insetBy(dx: gap / 2, dy: gap / 2)
        // Invisible windows (hidden app, ordered-out utility) keep their workspace but take no
        // space; otherwise the window beside them stays pinned at part width forever.
        let current = store.panes(store.current)
        if current.isEmpty {
            // Nothing to tile here, but other workspaces are still hidden: bailing out early left
            // their windows sitting over this one.
            if !coverFirst { parkOtherWorkspaces() }
            return
        }

        // One frame read per window, reused by the weight check and the layout write below.
        //
        // A sweep that ran a moment ago has already asked; asking again doubled the cost of every
        // activation.
        let now = CFAbsoluteTimeGetCurrent()
        let actualBefore = AX.concurrently(current.count) { i -> CGRect? in
            let win = current[i]
            return now - win.frameReadAt < 0.05 ? win.frame : AX.currentFrame(win.el)
        }
        adoptExternalSizes(current, frames: actualBefore, in: rect, gap: gap)

        // A window seen past a recorded limit proves the limit wrong. The layout never asks for
        // more than a known maximum or less than a known minimum, so without this a value learned
        // from one bad reading could not be unlearned while the window lived.
        for (win, frame) in zip(current, actualBefore) {
            guard let frame else { continue }
            store.correctLimits(win.hash, seen: frame.size)
        }

        let minWidths = current.map { (store.minWidth[$0.hash] ?? Layout.unknownMinimum) + gap }
        let minHeights = current.map { (store.minHeight[$0.hash] ?? Layout.unknownMinimum) + gap }
        let maxWidths = current.map { store.maxWidth[$0.hash].map { $0 + gap } ?? .greatestFiniteMagnitude }
        let maxHeights = current.map { store.maxHeight[$0.hash].map { $0 + gap } ?? .greatestFiniteMagnitude }

        // 1–2 windows: a plain split (this is how the machine is actually used).
        // 3+: a grid. Slicing one row thin enough for 7 windows drops panes below the minimum
        // width apps accept, and a window that cannot shrink overruns its cell into its neighbour.
        // The grid keeps panes usable and still partitions the screen exactly.
        let cells: [CGRect]
        if current.count <= 2 {
            let mins = store.orientation == .horizontal ? minWidths : minHeights
            let maxes = store.orientation == .horizontal ? maxWidths : maxHeights
            cells = Layout.frames(weights: current.map(\.weight),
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
            cells = Layout.grid(weights: current.map(\.weight),
                                 minWidths: minWidths,
                                 minHeights: minHeights,
                                 maxWidths: maxWidths,
                                 in: rect,
                                 columns: cols)
        }

        let frames = Layout.padded(cells, gap: gap)

        // Decide what to write first, then write to all windows at once: the panes move together,
        // and the pass takes as long as the slowest app instead of all of them added up.
        var writes: [(win: Win, from: CGRect, to: CGRect)] = []
        for (i, pair) in zip(current, frames).enumerated() {
            let (win, frame) = pair
            guard let actual = actualBefore[i] else { continue }
            let askedBefore = win.requested.map { frameMatches($0, frame) } ?? false
            let settledThere = win.achieved.map { frameMatches($0, actual) } ?? false
            win.requested = frame
            win.achieved = actual
            win.frame = actual
            if frameMatches(actual, frame) { continue }
            // The app was asked for exactly this and settled exactly here, and its limits are
            // already known. Asking again on every pass is pure traffic.
            if askedBefore, settledThere, !store.isLearning(win.hash),
               abs(actual.minX - frame.minX) <= 1, abs(actual.minY - frame.minY) <= 1 { continue }
            writes.append((win, actual, frame))
        }

        // Windows leaving the screen go in the same batch as the ones arriving, so a switch takes as
        // long as its slowest window rather than one half after the other.
        let leaving = coverFirst ? [] : parkCandidates()
        let screen = axScreenFrame
        if !writes.isEmpty { geometryGeneration += 1 }
        enum Moved { case laidOut(CGRect?), away(Parking) }
        let moves = AX.concurrently(writes.count + leaving.count) { i -> Moved in
            if i >= writes.count {
                return .away(Self.park(leaving[i - writes.count].el, visible: screenArea, screen: screen))
            }
            let write = writes[i]
            // Defensive: a window may have gone full-screen between refresh and apply.
            if AX.isFullScreen(write.win.el) { return .laidOut(nil) }
            let frame = AX.setFrame(write.win.el, write.to, from: write.from)
            if coverFirst { AX.raise(write.win.el) }
            return .laidOut(frame)
        }
        let results = moves.prefix(writes.count).map { move -> CGRect? in
            if case .laidOut(let frame) = move { return frame }
            return nil
        }
        record(moves.dropFirst(writes.count).map { move -> Parking in
            if case .away(let outcome) = move { return outcome }
            return .unknown
        }, for: leaving)

        var learned = false
        for (write, result) in zip(writes, results) {
            guard let after = result else { continue }
            let (win, frame) = (write.win, write.to)
            win.achieved = after
            win.frame = after
            win.frameReadAt = 0        // it may still be animating; the next pass must look again
            if store.learnLimits(win.hash, cell: frame.size, got: after.size) { learned = true }
            persistMinimum(for: win)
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
            if let weights = Layout.normalised(cells.map(\.width)), weights.count == current.count {
                for (win, weight) in zip(current, weights) { win.weight = weight }
            }
        }

        // Re-lay out with what we just learned. Bounded, and skipped when nothing was learned: a
        // window that simply cannot fit used to cost three full passes every time.
        if learned && attempt < 2 {
            apply(attempt: attempt + 1, coverFirst: coverFirst)
        }
    }

    // MARK: - commands

    /// Which window a hotkey should act on, in order of trustworthiness.
    ///
    /// 1. the frontmost app's `AXFocusedWindow` — one question, asked of the right app;
    /// 2. a window that reports `AXFocused` (background apps have one too, so this comes second);
    /// 3. the last window we focused or saw focused, if it is still on this workspace;
    /// 4. the first window, so a hotkey is never a no-op.
    ///
    /// Falling straight to (4) is what makes "move" act on the wrong window: with several apps
    /// open, "the first window in the list" is rarely the one the user is looking at.
    func focused() -> Win? {
        let list = store.panes(store.current)
        guard !list.isEmpty else { return nil }

        if let app = NSWorkspace.shared.frontmostApplication {
            let axApp = AX.appElement(app.processIdentifier)
            if let el = AX.element(axApp, kAXFocusedWindowAttribute as CFString),
               let win = store.byHash[CFHash(el)],
               list.contains(where: { $0 === win }) {
                lastFocused = win
                return win
            }
        }
        if let hit = list.first(where: { AX.bool($0.el, kAXFocusedAttribute as CFString) == true }) {
            lastFocused = hit
            return hit
        }
        if let last = lastFocused, list.contains(where: { $0 === last }) {
            return last
        }
        log("focused via fallback (first window): \(list[0].title)")
        return list[0]
    }

    /// The panes on the current workspace, with their frames read fresh from the screen.
    ///
    /// Directional commands used to sweep every running app first, which put 25–450 ms between the
    /// key and the focus change. Window observers already keep the set of windows current, so only
    /// the geometry of these few needs asking. A window that does not answer means the set is out
    /// of date after all, and only then is the full sweep worth its price.
    private func freshPanes() -> [Win] {
        let panes = store.panes(store.current)
        let frames = AX.concurrently(panes.count) { AX.currentFrame(panes[$0].el) }
        let now = CFAbsoluteTimeGetCurrent()
        for (win, frame) in zip(panes, frames) {
            guard let frame else { refresh(); break }
            win.frame = frame
            win.frameReadAt = now
        }
        return store.panes(store.current)
    }

    /// The focused window and the pane next to it in `direction`.
    private func neighbour(_ direction: Direction) -> (win: Win, target: Win)? {
        guard enabled else { return nil }
        let list = freshPanes()
        guard let win = focused(), let i = list.firstIndex(where: { $0 === win }),
              let j = Layout.neighbour(from: i, frames: list.map(\.frame), direction: direction)
        else { return nil }
        return (win, list[j])
    }

    func focus(_ direction: Direction) {
        guard let pair = neighbour(direction) else { return }
        setFocus(pair.target)
    }

    func move(_ direction: Direction) {
        guard let pair = neighbour(direction) else { return }
        // Swap with the neighbour: the window takes the neighbour's slot and vice versa.
        store.swap(pair.win, pair.target)
        // The two have traded places on purpose; their old geometry must not read as a drag.
        for win in store.panes(store.current) { win.achieved = nil }
        apply()
        setFocus(pair.win)
        saveImmediately()
    }

    func resize(grow: Bool) {
        // A lone window always fills the screen; changing its weight would only surprise later.
        guard enabled, store.panes(store.current).count > 1, let win = focused() else { return }
        win.weight = min(max(win.weight * (grow ? 1.25 : 0.8), 0.2), Layout.maximumWeight)
        apply()
        scheduleSave()
    }

    func toggleOrientation() {
        guard enabled else { return }
        store.orientation = store.orientation.opposite
        apply()
        scheduleSave()
    }

    func switchWorkspace(_ name: String, from source: String = "direct") {
        guard enabled, store.current != name else { return }
        if source == "hotkey", Date() < wakeQuietUntil {
            log("hotkey \(name) ignored: workspace hotkeys sleep through the wake settle")
            return
        }
        let started = CFAbsoluteTimeGetCurrent()
        var shown = started
        defer {
            let ended = CFAbsoluteTimeGetCurrent()
            log(String(format: "switch %@ took %.1f ms (%@; show %.1f, focus %.1f)", name, (ended - started) * 1000,
                       source, (shown - started) * 1000, (ended - shown) * 1000))
        }
        stopHiding(for: store.windows(name))
        previousWorkspace = store.current
        store.current = name
        lastHoverHash = nil      // the pane under the pointer is new, even if it was hovered before
        hoverSuppressedUntil = Date().addingTimeInterval(0.4)
        lastSwitchAt = Date()
        // The desktop itself is recorded at once; the full map can wait until the windows have
        // moved. Saving it here put the whole write in front of the switch.
        UserDefaults.standard.set(name, forKey: "currentWorkspace")
        scheduleSave()
        // No rescan: the set of windows did not change, only which ones are visible.
        //
        // New windows first, then focus, then the old ones leave behind them. The other way round
        // the old windows could be seen sliding into the corner.
        apply(coverFirst: true)
        shown = CFAbsoluteTimeGetCurrent()
        if !(focusFollowsMouse && focusWindowUnderCursor()) { focusLastUsed(on: name) }
        parkInBackground()
    }

    /// Jump back to the workspace used before this one; pressed again, it returns.
    func switchBack(from source: String = "direct") {
        guard let previousWorkspace else { return }
        switchWorkspace(previousWorkspace, from: source)
    }

    func moveToWorkspace(_ name: String) {
        // Sending a window to the desktop it is on would only shuffle it to the end of the row.
        guard enabled, name != store.current, let win = focused() else { return }
        store.move(win, to: name)
        focusMemory[name] = win.hash
        stopHiding(for: store.windows(store.current))
        apply(coverFirst: true)
        focusLastUsed(on: store.current)
        parkInBackground()
        saveImmediately()
    }

    /// Focus the window last used on a workspace, or its first one. Hidden apps are skipped:
    /// activating one would unhide it.
    private func focusLastUsed(on name: String) {
        let list = store.panes(name)
        guard let win = list.first(where: { $0.hash == focusMemory[name] }) ?? list.first else { return }
        setFocus(win)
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
    var onboardingTrusted = false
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
        case "control-option": return UInt32(controlKey | optionKey)
        case "control": return UInt32(controlKey)
        case "command": return UInt32(cmdKey)
        default:        return UInt32(optionKey)
        }
    }

    private func buildMenuBar() {
        installStatusItem()
    }

    @objc func toggleEnabled() {
        if enabled {
            // Hand every window back first. Pausing used to leave the other desktops' windows
            // parked off-screen, with the shortcuts that could reach them doing nothing.
            saveState()
            unparkAll()
            enabled = false
        } else {
            enabled = true
            forgetParked()
            lastOutageAt = Date()
            for win in store.byHash.values { win.requested = nil; win.achieved = nil }
            refresh()
        }
        registerHotkeys()
        log("tiling \(enabled ? "resumed" : "paused")")
    }

    @objc func reloadNow() {
        refresh()
    }

    @objc func quit() {
        prepareForQuit()
        NSApp.terminate(nil)
    }

    @objc func showGettingStarted() { showOnboarding(force: true) }
}
