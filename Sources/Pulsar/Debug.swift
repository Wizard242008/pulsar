import AppKit

// Development hooks, driven from outside the process with `notifyutil`. None of this runs unless
// something posts one of the notifications, so it costs nothing in normal use.

extension Controller {

    func installDebugHooks() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer: CFNotificationCallback = { _, _, name, _, _ in
            guard let raw = name?.rawValue as String? else { return }
            DispatchQueue.main.async {
                guard let controller = Controller.shared else { return }
                if raw.hasSuffix(".dump") { controller.dumpState() }
                if raw.hasSuffix(".retile") { controller.refresh() }
                if raw.hasSuffix(".cmd") { controller.runCommandFromFile() }
            }
        }
        CFNotificationCenterAddObserver(center, nil, observer,
                                        "com.devansh.pulsar.dump" as CFString, nil, .deliverImmediately)
        CFNotificationCenterAddObserver(center, nil, observer,
                                        "com.devansh.pulsar.retile" as CFString, nil, .deliverImmediately)
        // Darwin notifications carry no payload, so the command travels in a file and this is the
        // trigger. Registered under one fixed name — observing all notifications system-wide would
        // wake the app for unrelated traffic and defeat the point of an idle-free WM.
        CFNotificationCenterAddObserver(center, nil, observer,
                                        "com.devansh.pulsar.cmd" as CFString, nil, .deliverImmediately)
    }

    var commandFileURL: URL {
        URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/Pulsar.cmd")
    }

    func runCommandFromFile() {
        let url = commandFileURL
        guard let command = try? String(contentsOf: url, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !command.isEmpty else { return }
        try? FileManager.default.removeItem(at: url)
        log("debug command: \(command)")
        runDebugCommand(command)
    }

    /// Try hiding spots with one app's window ("probe-<bundle id>") and report where macOS really
    /// leaves it. Positions are clamped to keep part of a window reachable, and the rules are not
    /// documented, so this is the only way to know.
    func parkProbe(_ bundleId: String) {
        guard let win = store.byHash.values.first(where: { $0.app.bundleIdentifier == bundleId }),
              let start = AX.currentFrame(win.el) else { log("probe: no window for \(bundleId)"); return }
        let v = axVisibleFrame, s = axScreenFrame
        let w = start.width
        let spots: [(String, CGPoint)] = [
            ("bottom-left 1pt", CGPoint(x: v.minX - w + 1, y: v.maxY - 1)),
            ("bottom-left 0.5pt", CGPoint(x: v.minX - w + 0.5, y: v.maxY - 1)),
            ("bottom-left 0.1pt", CGPoint(x: v.minX - w + 0.1, y: v.maxY - 1)),
            ("bottom-left 0pt", CGPoint(x: s.minX - w, y: s.maxY)),
            ("bottom-right 1pt", CGPoint(x: s.maxX - 1, y: s.maxY - 1)),
            ("bottom-right 0.5pt", CGPoint(x: s.maxX - 0.5, y: s.maxY - 1)),
            ("bottom-right 0.1pt", CGPoint(x: s.maxX - 0.1, y: s.maxY - 1)),
            ("bottom-right 0pt", CGPoint(x: s.maxX, y: s.maxY)),
        ]
        for (name, spot) in spots {
            AX.setPosition(win.el, start.origin)
            AX.setPosition(win.el, spot)
            // Read more than once: the window server can accept a spot and take it back later.
            var seen: [String] = []
            for delay: UInt32 in [0, 60_000, 400_000] {
                usleep(delay)
                let f = AX.currentFrame(win.el) ?? .zero
                let shown = f.intersection(s)
                seen.append("\(f.minX),\(f.minY) shows \(shown.isNull ? "nothing" : "\(shown.width)x\(shown.height)")")
            }
            log("probe \(name): " + seen.joined(separator: " | "))
        }
        AX.setPosition(win.el, start.origin)
        log("probe done")
    }

    func runDebugCommand(_ command: String) {
        // Single-word commands never reach the verb-argument split below.
        if command == "drag" {
            guard let win = focused(), let f = AX.currentFrame(win.el) else { return }
            let newWidth = max(f.width * 1.45, 200)
            AX.setSize(win.el, CGSize(width: newWidth, height: f.height))
            log("drag: forced width \(Int(f.width)) -> \(Int(newWidth)), cached frame left stale")
            return
        }
        if command == "orient" { toggleOrientation(); return }
        if command == "axraw" {
            // What the Accessibility layer really returns, before any filtering: used to tell a
            // window the manager refuses from a window the system never offered.
            for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
                let el = AXUIElementCreateApplication(app.processIdentifier)
                var value: CFTypeRef?
                let err = AXUIElementCopyAttributeValue(el, kAXWindowsAttribute as CFString, &value)
                let list = value as? [AXUIElement] ?? []
                if list.isEmpty && err != .success { continue }
                log("axraw \(app.localizedName ?? "?") pid=\(app.processIdentifier) count=\(list.count) err=\(err.rawValue)")
                for w in list {
                    func attr(_ name: String) -> String {
                        var v: CFTypeRef?
                        AXUIElementCopyAttributeValue(w, name as CFString, &v)
                        if let s = v as? String { return s }
                        if let n = v as? NSNumber { return n.stringValue }
                        return "nil"
                    }
                    var settable: DarwinBoolean = false
                    AXUIElementIsAttributeSettable(w, kAXPositionAttribute as CFString, &settable)
                    log("    role=\(attr(kAXRoleAttribute)) sub=\(attr(kAXSubroleAttribute)) min=\(attr(kAXMinimizedAttribute)) movable=\(settable.boolValue) title=\(attr(kAXTitleAttribute))")
                }
            }
            return
        }
        if command == "menudump" {
            guard let menu = statusItem?.menu else { log("menudump: no menu"); return }
            rebuildMenu()
            func walk(_ menu: NSMenu, depth: Int) {
                for item in menu.items {
                    let mods = item.keyEquivalentModifierMask
                    var glyphs = ""
                    if mods.contains(.control) { glyphs += "^" }
                    if mods.contains(.option)  { glyphs += "~" }
                    if mods.contains(.shift)   { glyphs += "S" }
                    if mods.contains(.command) { glyphs += "@" }
                    let key = item.keyEquivalent.isEmpty ? "" : " [\(glyphs)\(item.keyEquivalent)]"
                    log("  \(String(repeating: "  ", count: depth))\(item.title)\(key)")
                    if let sub = item.submenu { walk(sub, depth: depth + 1) }
                }
            }
            walk(menu, depth: 0)
            return
        }
        if command == "dump" { dumpState(); return }
        if command == "settings" { showSettings(); return }
        if command == "about" { showAboutPanel(); return }
        if command == "menu" {
            // Opens the status-item menu for screenshots. Enters menu tracking, so this call does
            // not return until the menu is dismissed.
            statusItem?.button?.performClick(nil)
            return
        }
        if command == "updateinstall" {
            Updater.check { result in
                guard case .available(let release) = result else {
                    log("updateinstall: nothing available")
                    return
                }
                log("updateinstall: installing \(release.version)")
                Updater.install(release) { error in
                    if let error { log("updateinstall failed: \(error)") }
                    else {
                        log("updateinstall: handing off to the swap script, quitting")
                        NSApp.terminate(nil)
                    }
                }
            }
            return
        }
        if command == "updatecheck" {
            Updater.check { result in
                switch result {
                case .upToDate(let v):  log("update check: up to date (\(v))")
                case .available(let r): log("update check: \(r.version) available, dmg=\(r.dmgURL != nil), notes=\(r.notes.count) chars")
                case .failed(let m):    log("update check failed: \(m)")
                }
            }
            return
        }
        if command == "back" { switchBack(from: "debug"); return }
        if command == "cheatsheet" { toggleCheatSheet(); return }
        if command == "help" { showHelp(); return }
        if command == "hoveron" {
            focusFollowsMouse = true
            UserDefaults.standard.set(true, forKey: "focusFollowsMouse")
            log("focus follows mouse: on")
            return
        }
        if command == "hoveroff" {
            focusFollowsMouse = false
            UserDefaults.standard.set(false, forKey: "focusFollowsMouse")
            log("focus follows mouse: off")
            return
        }
        if command == "hover" {
            // Warp the pointer over the second window and post a real mouseMoved event, so the
            // global monitor is exercised exactly as it would be by a hand on the trackpad.
            guard let screen = NSScreen.screens.first else { return }
            let windows = store.windows(store.current)
            guard windows.count > 1 else { log("hover: need 2+ windows"); return }
            let target = windows[1]
            let ax = CGPoint(x: target.frame.midX, y: target.frame.midY)
            let point = CGPoint(x: ax.x, y: screen.frame.height - ax.y)
            CGWarpMouseCursorPosition(point)
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                    mouseCursorPosition: point, mouseButton: .left)?
                .post(tap: .cghidEventTap)
            log("hover: pointer over \(target.title.prefix(24))")
            return
        }

        let parts = command.split(separator: "-", maxSplits: 1).map(String.init)
        guard parts.count == 2 else {
            if command == "orient" { toggleOrientation() }
            return
        }
        let (verb, arg) = (parts[0], parts[1])
        switch verb {
        case "probe": parkProbe(arg)
        case "gap":   setPaneGap(Int(arg) ?? 0)
        case "ignore": setIgnored(arg, true)
        case "manage": setIgnored(arg, false)
        case "ws":    switchWorkspace(arg, from: "debug")
        case "move":  moveToWorkspace(arg)
        case "maxes":
            // What the layout has learned about apps that refuse to grow.
            for win in store.windows(store.current) {
                let app = win.app.localizedName ?? "?"
                let mx = store.maxWidth[win.hash].map { String(Int($0)) } ?? "-"
                let pd = store.pendingMaxWidth[win.hash].map { String(Int($0)) } ?? "-"
                let w = Int(win.weight * 100)
                log("max \(app): width=\(mx) pending=\(pd) weight=\(w)")
            }
        case "plan":
            // The frames the layout would apply right now, before touching any window.
            let cur = store.windows(store.current)
            let mins = cur.map { store.orientation == .horizontal
                ? (store.minWidth[$0.hash] ?? Layout.unknownMinimum)
                : (store.minHeight[$0.hash] ?? Layout.unknownMinimum) }
            let maxes = cur.map { store.orientation == .horizontal
                ? (store.maxWidth[$0.hash] ?? .greatestFiniteMagnitude)
                : (store.maxHeight[$0.hash] ?? .greatestFiniteMagnitude) }
            log("plan inputs: mins=\(mins.map { Int($0) }) maxes=\(maxes.map { $0 > 1e9 ? -1 : Int($0) }) weights=\(cur.map { Int($0.weight * 100) })")
            let fs = Layout.frames(weights: cur.map(\.weight), minimums: mins,
                                   maximums: maxes, in: axVisibleFrame, orientation: store.orientation)
            for (win, f) in zip(cur, fs) {
                log("plan \(win.app.localizedName ?? "?") x=\(Int(f.minX)) w=\(Int(f.width))")
            }
        case "onb":
            // Drive the first-run tour without a mouse: "onb-next", "onb-skip", "onb-show".
            switch arg {
            case "next": advanceOnboarding()
            case "skip": skipOnboardingTutorial()
            case "show": showOnboarding(force: true)
            default: break
            }
        case "wake":  handleWake()
        case "blind":
            // Simulate an Accessibility outage: every app stops answering for N seconds. This is
            // what a phone call or a full-screen animation looks like to the scanner, and it is the
            // regression the placement map has to survive without collapsing onto one workspace.
            let seconds = Double(arg) ?? 3
            blindUntil = Date().addingTimeInterval(seconds)
            log("blind: simulating an AX outage for \(seconds)s")
            for i in 0..<Int(seconds / 0.3) {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.3) { [weak self] in
                    self?.refresh()
                }
            }
        case "forget":
            // Drop every window from the store without remembering any of them, then rescan: the
            // worst case for placement, because the only thing left to place windows by is the
            // saved map. They must come back to their own workspaces, not to the current one.
            let count = store.byHash.count
            for win in Array(store.byHash.values) {
                store.remove(win)
            }
            lastOutageAt = Date()
            log("forget: dropped \(count) windows from the store")
            refresh()
        case "focus":
            switch arg {
            case "left": focus(.left); case "right": focus(.right)
            case "up": focus(.up); case "down": focus(.down)
            default: break
            }
        default: break
        }
    }

    /// Print every AX window per app: subrole, title, frame, and whether we track it.
    /// This is the ground truth for "why is that window not tiled?".
    func dumpState() {
        let target = focused()
        log("=== DUMP ws=\(store.current) orientation=\(store.orientation) "
            + "tracked=\(store.byHash.count) trusted=\(AXIsProcessTrusted())")
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            let pid = app.processIdentifier
            let wins = AX.windows(of: pid)
            guard !wins.isEmpty else { continue }
            log("  app \(app.localizedName ?? "?") pid=\(pid) axWindows=\(wins.count)")
            for el in wins {
                let title = AX.string(el, kAXTitleAttribute as CFString) ?? ""
                let sub = AX.string(el, kAXSubroleAttribute as CFString) ?? "(no subrole)"
                let f = AX.currentFrame(el) ?? .zero
                let tracked = store.byHash[CFHash(el)] != nil
                // What a move or focus command would act on, not the window's own claim, which is
                // often false even for the key window.
                let focused = target != nil && store.byHash[CFHash(el)] === target
                log("    [\(sub)] \"\(title.prefix(36))\" "
                    + "\(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height)) "
                    + "tracked=\(tracked)"
                    + (store.byHash[CFHash(el)].map { " ws=\($0.workspace)" } ?? "")
                    + (focused ? " FOCUSED" : ""))
            }
        }
        log("=== END DUMP")
    }
}
