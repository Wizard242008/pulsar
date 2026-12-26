import AppKit
import ApplicationServices

/// Thin, allocation-light wrappers over the AX API.
///
/// Every AX call is synchronous IPC into another process, so the whole design here is:
/// read as little as possible, cache aggressively, and write geometry in one batch.
enum AX {

    // MARK: - attribute reads

    @inline(__always)
    static func copy(_ el: AXUIElement, _ name: CFString) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name, &value) == .success else { return nil }
        return value
    }

    static func string(_ el: AXUIElement, _ name: CFString) -> String? {
        copy(el, name) as? String
    }

    static func element(_ el: AXUIElement, _ attribute: CFString) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attribute, &value) == .success,
              let v = value, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func bool(_ el: AXUIElement, _ name: CFString) -> Bool? {
        (copy(el, name) as? NSNumber)?.boolValue
    }

    static func elements(_ el: AXUIElement, _ name: CFString) -> [AXUIElement]? {
        copy(el, name) as? [AXUIElement]
    }

    // MARK: - attribute writes

    @discardableResult
    static func setPosition(_ el: AXUIElement, _ p: CGPoint) -> Bool {
        var p = p
        guard let v = AXValueCreate(.cgPoint, &p) else { return false }
        return AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, v) == .success
    }

    @discardableResult
    static func setSize(_ el: AXUIElement, _ s: CGSize) -> Bool {
        var s = s
        guard let v = AXValueCreate(.cgSize, &s) else { return false }
        return AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, v) == .success
    }

    /// Bring a window to the front of its app's window stack without activating the app.
    static func raise(_ el: AXUIElement) {
        AXUIElementPerformAction(el, kAXRaiseAction as CFString)
    }

    @discardableResult
    static func setBool(_ el: AXUIElement, _ name: CFString, _ value: Bool) -> Bool {
        AXUIElementSetAttributeValue(el, name, value as CFBoolean) == .success
    }

    /// Position then size, in that order, because a window whose new size would push it
    /// past the screen edge gets clamped if you resize first.
    ///
    /// Some apps (notably ones with their own layout engines) only accept one order, so if the
    /// first attempt doesn't take, the opposite order is tried once before giving up.
    ///
    /// A window coming back from its parking spot already has the right size. Resizing makes the
    /// app lay out and redraw itself, so the size is only written when it differs: that is most of
    /// the cost of a workspace switch.
    ///
    /// Returns where the window ended up, so the caller does not have to ask again.
    @discardableResult
    static func setFrame(_ el: AXUIElement, _ frame: CGRect, from current: CGRect? = nil) -> CGRect? {
        setPosition(el, frame.origin)
        if let current, sameSize(current.size, frame.size) {
            let actual = currentFrame(el)
            if let actual, sameSize(actual.size, frame.size), sameOrigin(actual.origin, frame.origin) { return actual }
        }
        setSize(el, frame.size)
        let actual = currentFrame(el)
        // Within a point is a match: fractional panes are always rounded by the window server.
        if let actual, sameSize(actual.size, frame.size), sameOrigin(actual.origin, frame.origin) { return actual }
        setSize(el, frame.size)
        setPosition(el, frame.origin)
        return currentFrame(el) ?? actual
    }

    private static func sameSize(_ a: CGSize, _ b: CGSize) -> Bool {
        abs(a.width - b.width) <= 1 && abs(a.height - b.height) <= 1
    }
    private static func sameOrigin(_ a: CGPoint, _ b: CGPoint) -> Bool {
        abs(a.x - b.x) <= 1 && abs(a.y - b.y) <= 1
    }

    // MARK: - running queries side by side

    /// Run `body` for every index at once and return the results in order.
    ///
    /// Accessibility calls spend their time waiting for another process, so asking twenty apps one
    /// after another costs the sum of their delays while asking them together costs only the
    /// slowest. `body` must touch nothing but the element it is given: all bookkeeping stays on the
    /// main thread.
    static func concurrently<T>(_ count: Int, _ body: (Int) -> T) -> [T] {
        if count < 2 { return (0..<count).map(body) }
        var results = [T?](repeating: nil, count: count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: count) { i in
            let value = body(i)
            lock.lock()
            results[i] = value
            lock.unlock()
        }
        return results.map { $0! }
    }

    // MARK: - windows

    /// How long one query may block. The default is several seconds; a sweep touches every app, so
    /// a hung one would freeze the window manager. Failing fast is safe because silence is never
    /// read as "the windows are gone" (see `scan`).
    static let timeout: Float = 0.5

    static func appElement(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        return app
    }

    /// Everything a sweep wants to know about one window.
    struct Snapshot {
        let el: AXUIElement
        let title: String
        let frame: CGRect?
        let focused: Bool
        let fullScreen: Bool
    }

    /// Standard windows of one app. Unanswered counts as none; for diagnostics only.
    static func windows(of pid: pid_t) -> [AXUIElement] {
        (scan(pid) ?? []).map(\.el)
    }

    /// The app's standard, movable, un-minimised windows — or nil when the app never answered.
    ///
    /// The difference matters more than it looks. An empty answer from an app that *did* respond
    /// means its windows are closed. A failed `AXUIElementCopyAttributeValue` means the
    /// Accessibility system is not answering at all — which is what happens for a moment on every
    /// Space change, on every full-screen animation, and when a phone call takes over the display.
    /// Reading that silence as "every window closed" emptied the store, and every window was then
    /// re-adopted onto whichever workspace was current: all desktops collapsed into one.
    ///
    /// All attributes come back in one exchange per window. Asking for them separately was five
    /// round trips per window on every sweep. Safe to call off the main thread.
    ///
    /// `known` holds the windows already managed: they passed the movability check once, and that
    /// check is a round trip of its own.
    static func scan(_ pid: pid_t, known: Set<CFHashCode> = []) -> [Snapshot]? {
        guard let raw = elements(appElement(pid), kAXWindowsAttribute as CFString) else { return nil }
        let wanted = [kAXRoleAttribute, kAXSubroleAttribute, kAXMinimizedAttribute, kAXTitleAttribute,
                      kAXPositionAttribute, kAXSizeAttribute, kAXFocusedAttribute, "AXFullScreen"] as CFArray
        var out: [Snapshot] = []
        out.reserveCapacity(raw.count)
        for w in raw {
            AXUIElementSetMessagingTimeout(w, timeout)
            var rawAttrs: CFArray?
            let status = AXUIElementCopyMultipleAttributeValues(w, wanted, AXCopyMultipleAttributeOptions(), &rawAttrs)
            // The app stopped answering half way through. A partial list would read as "the other
            // windows closed", so the whole answer is withdrawn.
            if status == .cannotComplete { return nil }
            guard status == .success, let attrs = rawAttrs as? [CFTypeRef], attrs.count == 8 else { continue }
            guard (attrs[0] as? String) == kAXWindowRole as String else { continue }
            if let sub = attrs[1] as? String, sub != kAXStandardWindowSubrole as String { continue }
            if (attrs[2] as? NSNumber)?.boolValue == true { continue }
            // A window we cannot move is a window we should not tile.
            if !known.contains(CFHash(w)) {
                var settable: DarwinBoolean = false
                if AXUIElementIsAttributeSettable(w, kAXPositionAttribute as CFString, &settable) == .success,
                   !settable.boolValue { continue }
            }
            out.append(Snapshot(el: w,
                                title: attrs[3] as? String ?? "",
                                frame: rect(attrs[4], attrs[5]),
                                focused: (attrs[6] as? NSNumber)?.boolValue ?? false,
                                fullScreen: (attrs[7] as? NSNumber)?.boolValue ?? false))
        }
        return out
    }

    /// Whether a window its app no longer lists is still there and not minimised.
    static func stillExists(_ el: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXMinimizedAttribute as CFString, &value) == .success else { return false }
        return (value as? NSNumber)?.boolValue != true
    }

    /// Native full-screen detection.
    ///
    /// A full-screen window is a trap for a tiling WM: macOS moves it to its own Space, so writing
    /// geometry to it either does nothing or drags the user out of full screen. Such windows are
    /// left completely alone.
    ///
    /// This deliberately trusts the `AXFullScreen` attribute and *not* geometry. An earlier version
    /// also excluded anything sitting above the menu bar, which wrongly excluded ordinary windows
    /// that happened to open at y = 0 — they then floated over the tiled panes as apparent overlaps.
    /// Geometry is still used as a safety check before *parking* (see Controller.parkOtherWorkspaces).
    static func isFullScreen(_ el: AXUIElement) -> Bool {
        bool(el, "AXFullScreen" as CFString) ?? false
    }

    /// Position and size in ONE round trip.
    ///
    /// This is the hottest read in the manager: every sweep, every layout pass and every park
    /// check asks a window where it is. Reading the two attributes separately doubled the IPC
    /// cost of all of them; `AXUIElementCopyMultipleAttributeValues` fetches both in one
    /// exchange. An attribute the app refuses comes back as an AXValue wrapping an AXError, so
    /// both entries are type-checked before they are unwrapped.
    static func currentFrame(_ el: AXUIElement) -> CGRect? {
        let wanted = [kAXPositionAttribute, kAXSizeAttribute] as CFArray
        var raw: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(el, wanted, AXCopyMultipleAttributeOptions(), &raw) == .success,
              let values = raw as? [CFTypeRef], values.count == 2 else { return nil }
        return rect(values[0], values[1])
    }

    private static func rect(_ position: CFTypeRef, _ size: CFTypeRef) -> CGRect? {
        guard CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        var s = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &p),
              AXValueGetValue(size as! AXValue, .cgSize, &s) else { return nil }
        return CGRect(origin: p, size: s)
    }

}
