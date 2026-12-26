import AppKit

/// A panel that takes Escape without pulling focus away from the app in front.
private final class CheatSheetPanel: NSPanel {
    var onDismiss: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onDismiss?() }
    override func mouseDown(with event: NSEvent) { onDismiss?() }
}

// Every shortcut on one card, for the moment you forget one.
extension Controller {

    /// One table for the card and the tour, always written with the modifier in use.
    func shortcutTable() -> [(keys: String, does: String)] {
        let m = modifierGlyph
        return [
            ("\(m) H J K L", "focus left / down / up / right"),
            ("\(m) ⇧ H J K L", "move the window that way"),
            ("\(m) 1 … 9,  A … Z", "go to a workspace"),
            ("\(m) ⇧ 1 … 9,  A … Z", "send the window there"),
            ("\(m) `", "back to the last workspace"),
            ("\(m) −   \(m) =", "shrink / grow the window"),
            ("\(m) /", "side by side or stacked"),
            ("\(m) ⇧ /", "show or hide this card"),
        ]
    }

    @objc func toggleCheatSheet() {
        if cheatSheet != nil { closeCheatSheet(); return }

        let title = NSTextField(labelWithString: "Pulsar shortcuts")
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        let hint = NSTextField(labelWithString: "Esc or click to close. H, J, K and L are not workspaces.")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor

        let stack = NSStackView(views: [title, shortcutGrid(size: 14), hint])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 26, bottom: 20, right: 26)

        let background = NSVisualEffectView()
        background.material = .popover
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 14
        background.layer?.masksToBounds = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            stack.topAnchor.constraint(equalTo: background.topAnchor),
            stack.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])

        let panel = CheatSheetPanel(contentRect: NSRect(origin: .zero, size: stack.fittingSize),
                                    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Pulsar Shortcuts"
        panel.contentView = background
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.onDismiss = { [weak self] in self?.closeCheatSheet() }
        panel.center()
        cheatSheet = panel
        panel.makeKeyAndOrderFront(nil)
    }

    func closeCheatSheet() {
        cheatSheet?.orderOut(nil)
        cheatSheet = nil
    }

    func shortcutGrid(size: CGFloat) -> NSGridView {
        let grid = NSGridView(views: shortcutTable().map { row in
            let keys = NSTextField(labelWithString: row.keys)
            keys.font = .monospacedSystemFont(ofSize: size, weight: .medium)
            let does = NSTextField(labelWithString: row.does)
            does.font = .systemFont(ofSize: size)
            does.textColor = .secondaryLabelColor
            return [keys, does]
        })
        grid.rowSpacing = 6
        grid.columnSpacing = 16
        grid.column(at: 0).xPlacement = .trailing
        return grid
    }
}
