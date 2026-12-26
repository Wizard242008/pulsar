import AppKit
import Carbon.HIToolbox

// Choices that shape the layout: the space between panes, apps to leave alone, and the shortcut
// modifier as it is shown to people.

extension Controller {

    static let gapChoices: [(title: String, points: Int)] = [("None", 0), ("Small", 6), ("Medium", 12), ("Large", 20)]

    /// Space between panes and around them, in points.
    var paneGap: CGFloat {
        CGFloat(min(max(UserDefaults.standard.integer(forKey: "paneGap"), 0), 60))
    }

    func setPaneGap(_ points: Int) {
        UserDefaults.standard.set(points, forKey: "paneGap")
        // Every pane is about to change size because of the gap, not because the user dragged it.
        for win in store.byHash.values { win.requested = nil; win.achieved = nil }
        apply()
    }

    // MARK: - apps to leave alone

    /// Bundle identifiers Pulsar never tiles, moves or hides.
    var ignoredApps: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: "ignoredApps") ?? [])
    }

    func setIgnored(_ bundleId: String, _ ignored: Bool) {
        var apps = ignoredApps
        if ignored { apps.insert(bundleId) } else { apps.remove(bundleId) }
        UserDefaults.standard.set(apps.sorted(), forKey: "ignoredApps")
        log("\(ignored ? "ignoring" : "managing") \(bundleId)")
        if ignored { release(bundleId) }
        refresh()
    }

    /// Stop managing an app's windows, bringing back any that were hidden on other workspaces:
    /// nothing would ever move them again.
    private func release(_ bundleId: String) {
        stopHiding()
        let area = axVisibleFrame
        for win in store.byHash.values where win.app.bundleIdentifier == bundleId {
            if win.workspace != store.current {
                AX.setPosition(win.el, CGPoint(x: area.minX + 40, y: area.minY + 40))
            }
            store.remove(win)
        }
        apply()
    }

    static func appName(_ bundleId: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) else { return bundleId }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    @objc func menuToggleIgnored(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        setIgnored(id, !ignoredApps.contains(id))
    }

    // MARK: - the modifier, as shown to people

    var modifierGlyph: String {
        switch hotkeyModifierName {
        case "control":        return "⌃"
        case "command":        return "⌘"
        case "control-option": return "⌃⌥"
        default:               return "⌥"
        }
    }
}
