import AppKit
import ApplicationServices

enum Orientation {
    case horizontal
    case vertical

    var opposite: Orientation { self == .horizontal ? .vertical : .horizontal }
}

/// One managed window.
///
/// Identity is the AXUIElement itself. We never compare titles (they change) and never rely on
/// indexes (they move), both of which are the usual source of "wrong window moved" bugs.
final class Win {
    let el: AXUIElement
    let pid: pid_t
    let app: NSRunningApplication
    var workspace: String
    var weight: CGFloat = 1
    var frame: CGRect = .zero
    /// When `frame` was last read from the window itself, so a layout pass that directly follows a
    /// sweep does not ask every window the same question twice.
    var frameReadAt: CFAbsoluteTime = 0
    /// Whether the window is on screen *here and now*. A hidden app (Cmd-H) or a utility that
    /// orders its window out keeps its entry and its workspace — but it must not hold a pane in
    /// the layout while it is invisible, or its neighbour stays stuck at part width.
    var visible = true

    /// What the last layout pass asked for, and what the app actually settled on. A width that
    /// matches neither was chosen by the user (a divider drag). `frame` cannot answer that: every
    /// sweep overwrites it with the current geometry, which erased the very difference being
    /// looked for, so a drag was undone by the next full refresh.
    var requested: CGRect?
    var achieved: CGRect?

    init(el: AXUIElement, pid: pid_t, app: NSRunningApplication, workspace: String) {
        self.el = el
        self.hash = CFHash(el)
        self.pid = pid
        self.app = app
        self.workspace = workspace
    }

    let hash: CFHashCode

    /// Title as of the last sweep. Reading it live is a round trip into the app, and it is wanted
    /// for every window on every save.
    var storedTitle = ""

    /// Window title, falling back to the app name.
    var title: String { storedTitle.isEmpty ? (app.localizedName ?? "untitled") : storedTitle }

    func refreshTitle() {
        if let t = AX.string(el, kAXTitleAttribute as CFString) { storedTitle = t }
    }
}

/// Window bookkeeping per workspace, plus the tiny bit of state a tiling WM needs.
final class Store {
    /// ordered windows per workspace name ("1"…"8", "a"…"z")
    private(set) var workspaces: [String: [Win]] = [:]
    var current: String = "1"
    var orientation: Orientation = .horizontal

    /// Smallest width each window has been observed to accept. Apps clamp their own size, and a
    /// window that cannot fit its cell overruns it into its neighbour. Remembering the clamps lets
    /// the layout pick a column count that fits instead of re-learning it on every pass.
    var minWidth: [CFHashCode: CGFloat] = [:]
    var minHeight: [CFHashCode: CGFloat] = [:]

    /// Largest width a window has been seen to accept, for apps that refuse to grow — System
    /// Settings stops at 757 pt whatever it is given, and the leftover space showed up as a gap at
    /// the trailing edge of the screen. Deliberately not persisted: a maximum can be a property of
    /// the pane the app is showing, so it is rediscovered in one pass per window instead of being
    /// remembered across launches where it might be wrong.
    var maxWidth: [CFHashCode: CGFloat] = [:]
    var maxHeight: [CFHashCode: CGFloat] = [:]

    /// A narrower-than-requested frame seen once. Committing to a maximum on a single observation
    /// would catch a window mid-animation, so it takes two agreeing sightings.
    var pendingMinWidth: [CFHashCode: CGFloat] = [:]
    var pendingMinHeight: [CFHashCode: CGFloat] = [:]
    var pendingMaxWidth: [CFHashCode: CGFloat] = [:]
    var pendingMaxHeight: [CFHashCode: CGFloat] = [:]

    /// A limit has been seen once and still needs its second, confirming sighting.
    func isLearning(_ hash: CFHashCode) -> Bool {
        pendingMinWidth[hash] != nil || pendingMinHeight[hash] != nil
            || pendingMaxWidth[hash] != nil || pendingMaxHeight[hash] != nil
    }

    /// Compare what a window settled on with the cell it was offered. Returns whether anything new
    /// was learned, i.e. whether laying out again could improve matters.
    ///
    /// Bigger than the cell means the app has a minimum; smaller means it has a maximum. Either can
    /// also be an animation in flight or a write that silently did nothing, so it takes two
    /// agreeing sightings. Believing a single one poisoned Helium's minimum at 1655 pt, which
    /// over-subscribed the screen and forced the even-split fallback.
    func learnLimits(_ hash: CFHashCode, cell: CGSize, got: CGSize) -> Bool {
        let w = Self.learn(hash, cell: cell.width, got: got.width,
                           min: &minWidth, pendingMin: &pendingMinWidth,
                           max: &maxWidth, pendingMax: &pendingMaxWidth)
        let h = Self.learn(hash, cell: cell.height, got: got.height,
                           min: &minHeight, pendingMin: &pendingMinHeight,
                           max: &maxHeight, pendingMax: &pendingMaxHeight)
        return w || h
    }

    private static func learn(_ hash: CFHashCode, cell: CGFloat, got: CGFloat,
                              min: inout [CFHashCode: CGFloat], pendingMin: inout [CFHashCode: CGFloat],
                              max: inout [CFHashCode: CGFloat], pendingMax: inout [CFHashCode: CGFloat]) -> Bool {
        guard got > 1 else { return false }
        if got > cell + 2 {
            pendingMax[hash] = nil
            if let known = max[hash], got > known + 2 { max[hash] = nil }   // it grew after all
            if let known = min[hash], known >= got - 2 { pendingMin[hash] = nil; return false }
            if let seen = pendingMin[hash], abs(seen - got) <= 2 {
                min[hash] = got
                pendingMin[hash] = nil
            } else {
                pendingMin[hash] = got
            }
            return true
        }
        pendingMin[hash] = nil
        // Proof that a recorded minimum was wrong: the window is demonstrably smaller.
        if let known = min[hash], got < known - 2 { min[hash] = got }
        guard got < cell - 2 else { pendingMax[hash] = nil; return false }
        if let known = max[hash], abs(known - got) <= 2 { pendingMax[hash] = nil; return false }
        if let seen = pendingMax[hash], abs(seen - got) <= 2 {
            max[hash] = got
            pendingMax[hash] = nil
        } else {
            pendingMax[hash] = got
        }
        return true
    }

    /// Drop limits that the window's present size disproves.
    ///
    /// The layout never offers more than a known maximum or less than a known minimum, so a value
    /// learned from a bad reading could otherwise not be unlearned while the window lived.
    func correctLimits(_ hash: CFHashCode, seen size: CGSize) {
        if let limit = maxWidth[hash], size.width > limit + 2 { maxWidth[hash] = nil }
        if let limit = maxHeight[hash], size.height > limit + 2 { maxHeight[hash] = nil }
        if let limit = minWidth[hash], size.width > 1, size.width < limit - 2 { minWidth[hash] = size.width }
        if let limit = minHeight[hash], size.height > 1, size.height < limit - 2 { minHeight[hash] = size.height }
    }

    /// All windows, keyed for O(1) lookup during refresh.
    private(set) var byHash: [CFHashCode: Win] = [:]

    func windows(_ name: String) -> [Win] { workspaces[name] ?? [] }

    /// The windows that hold a pane: everything on the workspace except hidden apps.
    func panes(_ name: String) -> [Win] { windows(name).filter { $0.visible } }

    /// `1`–`9` and `a`–`z` without the focus keys. Anything else in the saved map (a hand-edited
    /// or corrupted plist) names a workspace no shortcut can reach.
    static func isWorkspaceName(_ name: String) -> Bool {
        guard name.count == 1, let c = name.first else { return false }
        return ("1"..."9").contains(c) || (("a"..."z").contains(c) && !"hjkl".contains(c))
    }

    func add(_ win: Win, to name: String) {
        workspaces[name, default: []].append(win)
        byHash[win.hash] = win
    }

    func remove(_ win: Win) {
        byHash.removeValue(forKey: win.hash)
        for key in workspaces.keys {
            workspaces[key]?.removeAll { $0 === win }
        }
        // Element hashes are reused by the system, so stale limits would be inherited by an
        // unrelated window later on.
        let hash = win.hash
        minWidth[hash] = nil; minHeight[hash] = nil
        maxWidth[hash] = nil; maxHeight[hash] = nil
        pendingMinWidth[hash] = nil; pendingMinHeight[hash] = nil
        pendingMaxWidth[hash] = nil; pendingMaxHeight[hash] = nil
    }

    func move(_ win: Win, to name: String, at index: Int? = nil) {
        for key in workspaces.keys {
            workspaces[key]?.removeAll { $0 === win }
        }
        win.workspace = name
        var list = workspaces[name, default: []]
        let i = min(max(index ?? list.count, 0), list.count)
        list.insert(win, at: i)
        workspaces[name] = list
    }

    /// Exchange two windows' slots on the same workspace. Used by directional move, where the
    /// target can be any pane in the grid, not just the adjacent list entry.
    func swap(_ a: Win, _ b: Win) {
        guard a !== b, a.workspace == b.workspace,
              var list = workspaces[a.workspace],
              let i = list.firstIndex(where: { $0 === a }),
              let j = list.firstIndex(where: { $0 === b }) else { return }
        list.swapAt(i, j)
        workspaces[a.workspace] = list
    }
}
