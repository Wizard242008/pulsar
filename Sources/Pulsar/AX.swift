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

    static func point(_ el: AXUIElement, _ name: CFString) -> CGPoint? {
        guard let v = copy(el, name), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var out = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &out) ? out : nil
    }

    static func size(_ el: AXUIElement, _ name: CFString) -> CGSize? {
        guard let v = copy(el, name), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var out = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &out) ? out : nil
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
    static func setFrame(_ el: AXUIElement, _ frame: CGRect) {
        setPosition(el, frame.origin)
        setSize(el, frame.size)
        if let actual = currentFrame(el), actual != frame {
            setSize(el, frame.size)
            setPosition(el, frame.origin)
        }
    }

    // MARK: - windows

    static func appElement(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        // A hung app blocks the caller for the default two seconds on every attribute read, and a
        // sweep touches twenty-odd apps: one unresponsive app made a whole refresh take 3.9 s.
        // Failing fast is the better trade — a window that cannot answer is left alone and retried
        // on the next pass, instead of freezing the window manager.
        AXUIElementSetMessagingTimeout(app, 1.0)
        return app
    }

    /// Same bound, applied to an element obtained from another process.
    static func boundMessaging(_ el: AXUIElement, seconds: Float = 1.0) {
        AXUIElementSetMessagingTimeout(el, seconds)
    }

    /// Standard, visible, resizable-ish windows of one app.
    ///
    /// Filtering happens once per refresh instead of per layout pass, because the only expensive
    /// part is crossing the process boundary — and that we cannot avoid, only amortise.
    static func windows(of pid: pid_t) -> [AXUIElement] {
        windowsAnswered(of: pid) ?? []
    }

    /// The same list, but nil when the app never answered.
    ///
    /// The difference matters more than it looks. An empty answer from an app that *did* respond
    /// means its windows are closed. A failed `AXUIElementCopyAttributeValue` means the
    /// Accessibility system is not answering at all — which is what happens for a moment on every
    /// Space change, on every full-screen animation, and when a phone call takes over the display.
    /// Reading that silence as "every window closed" emptied the store, and every window was then
    /// re-adopted onto whichever workspace was current: all desktops collapsed into one.
    static func windowsAnswered(of pid: pid_t) -> [AXUIElement]? {
        let app = appElement(pid)
        guard let raw = elements(app, kAXWindowsAttribute as CFString) else { return nil }
        var out: [AXUIElement] = []
        out.reserveCapacity(raw.count)
        for w in raw {
            // Role, subrole and minimised state in one exchange. Only the settability check
            // below still needs a call of its own (it is not an attribute value).
            let wanted = [kAXRoleAttribute, kAXSubroleAttribute, kAXMinimizedAttribute] as CFArray
            var rawAttrs: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(w, wanted, AXCopyMultipleAttributeOptions(), &rawAttrs) == .success,
                  let attrs = rawAttrs as? [CFTypeRef], attrs.count == 3 else { continue }
            guard (attrs[0] as? String) == kAXWindowRole as String else { continue }
            if let sub = attrs[1] as? String, sub != kAXStandardWindowSubrole as String { continue }
            if let mini = attrs[2] as? NSNumber, mini.boolValue { continue }
            // A window we cannot move is a window we should not tile.
            var settable: DarwinBoolean = false
            if AXUIElementIsAttributeSettable(w, kAXPositionAttribute as CFString, &settable) == .success,
               !settable.boolValue { continue }
            out.append(w)
        }
        return out
    }

    static func title(_ el: AXUIElement) -> String {
        string(el, kAXTitleAttribute as CFString) ?? ""
    }

    static func isMinimized(_ el: AXUIElement) -> Bool {
        bool(el, kAXMinimizedAttribute as CFString) ?? false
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

    /// True when the window covers the entire screen, menu bar included. Used only to decide
    /// whether it is safe to move a window off-screen — never to decide whether to manage it.
    static func coversWholeScreen(_ el: AXUIElement, screen: CGRect) -> Bool {
        guard let frame = currentFrame(el) else { return false }
        return frame.width >= screen.width - 1 && frame.height >= screen.height - 1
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
              let values = raw as? [CFTypeRef], values.count == 2,
              CFGetTypeID(values[0]) == AXValueGetTypeID(),
              CFGetTypeID(values[1]) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        var s = CGSize.zero
        guard AXValueGetValue(values[0] as! AXValue, .cgPoint, &p),
              AXValueGetValue(values[1] as! AXValue, .cgSize, &s) else { return nil }
        return CGRect(origin: p, size: s)
    }

}
