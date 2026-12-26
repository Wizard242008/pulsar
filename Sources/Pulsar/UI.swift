import AppKit

// The visible surface of Pulsar: menu-bar glyph, menu, and About panel.
//
// Kept separate from Controller so the window-management logic stays readable. Everything here is
// built with native AppKit so it inherits the system look (vibrancy, dark mode, accessibility
// labels) instead of approximating it with custom drawing.

extension Controller: NSMenuDelegate {

    /// Monochrome template glyph: one tall pane, two stacked. Template images are tinted by the
    /// system, so this stays correct in light mode, dark mode, and when the menu bar is highlighted.
    static func statusGlyph() -> NSImage {
        let size = NSSize(width: 18, height: 16)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill()
            let centre = NSPoint(x: rect.midX, y: rect.midY)
            let outer = min(rect.width, rect.height) / 2
            let inner = outer * 0.30

            // Four-point star: alternating long and short radii read as a pulsar's beams and stay
            // legible at 16 px, where circles and gradients turn to mush.
            let star = NSBezierPath()
            for step in 0..<8 {
                let angle = CGFloat(step) * .pi / 4 + .pi / 2
                let r = step.isMultiple(of: 2) ? outer : inner
                let point = NSPoint(x: centre.x + cos(angle) * r, y: centre.y + sin(angle) * r)
                step == 0 ? star.move(to: point) : star.line(to: point)
            }
            star.close()
            star.fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Pulsar"
        return image
    }

    private func symbol(_ name: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
    }

    func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = Controller.statusGlyph()
        item.button?.imagePosition = .imageOnly
        item.button?.toolTip = "Pulsar — tiling window manager"

        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu

        statusItem = item
        rebuildMenu()
    }

    /// Rebuilt every time the menu opens, so counts and states are always live.
    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu()
    }

    func rebuildMenu() {
        guard let menu = statusItem?.menu else { return }
        menu.removeAllItems()

        let modMask: NSEvent.ModifierFlags = {
            switch hotkeyModifierName {
            case "control": return .control
            case "command": return .command
            case "control-option": return [.control, .option]
            default:        return .option
            }
        }()

        let trusted = AXIsProcessTrusted()
        let total = store.byHash.count
        let here = store.windows(store.current).count

        // Header: name + a live one-line status, like Apple's own menu-bar utilities.
        let header = NSMenuItem()
        let title = NSMutableAttributedString(
            string: "Pulsar\n",
            attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold)]
        )
        let statusText = trusted && !enabled ? "Paused — shortcuts are off" : trusted
            ? "Workspace \(store.current.uppercased()) · \(total) window\(total == 1 ? "" : "s") managed"
            : "Accessibility permission needed"
        title.append(NSMutableAttributedString(
            string: statusText,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: trusted ? NSColor.secondaryLabelColor : NSColor.systemOrange,
            ]
        ))
        header.attributedTitle = title
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        func item(_ title: String, _ action: Selector?, icon: String? = nil, key: String = "",
                  mods: NSEvent.ModifierFlags = .command, represented: Any? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = self
            item.keyEquivalentModifierMask = mods
            item.representedObject = represented
            if let icon { item.image = symbol(icon) }
            return item
        }
        func submenu(_ title: String, icon: String? = nil, _ items: [NSMenuItem]) -> NSMenuItem {
            let parent = item(title, nil, icon: icon)
            let child = NSMenu()
            child.autoenablesItems = false
            items.forEach(child.addItem)
            parent.submenu = child
            return parent
        }

        if !trusted {
            menu.addItem(item("Grant Accessibility…", #selector(openAccessibilityPane), icon: "exclamationmark.triangle"))
            menu.addItem(.separator())
        }

        // What is where. Only workspaces in use, named by what they hold; each shows its shortcut.
        let used = orderedWorkspaceNames()
        for name in used {
            let apps = store.windows(name).map { $0.app.localizedName ?? "?" }
            var unique: [String] = []
            for app in apps where !unique.contains(app) { unique.append(app) }
            var contents = unique.prefix(3).joined(separator: ", ")
            if unique.count > 3 { contents += " +\(unique.count - 3)" }
            let entry = item("\(name.uppercased())   \(contents.isEmpty ? "Empty" : contents)",
                             #selector(selectWorkspace(_:)), key: name, mods: modMask, represented: name)
            entry.state = name == store.current ? .on : .off
            entry.isEnabled = enabled
            menu.addItem(entry)
        }
        menu.addItem(.separator())

        // The app in front stays in front while this menu is open, so it is the one meant.
        let front = NSWorkspace.shared.frontmostApplication
        let ignored = ignoredApps
        if enabled, here > 0 {
            let targets = (1...9).map(String.init) + used.filter { $0.first!.isLetter }
            menu.addItem(submenu("Send Window To", icon: "arrow.right.square",
                                 targets.filter { $0 != store.current }.map {
                item($0.uppercased(), #selector(menuSendToWorkspace(_:)), key: $0,
                     mods: modMask.union(.shift), represented: $0)
            }))
        }
        let sideBySide = store.orientation == .horizontal
        let layout = item(sideBySide ? "Stack Windows" : "Place Windows Side by Side",
                          #selector(toggleOrientationFromMenu),
                          icon: sideBySide ? "rectangle.split.1x2" : "rectangle.split.2x1", key: "/", mods: modMask)
        layout.isEnabled = enabled
        menu.addItem(layout)
        menu.addItem(submenu("Space Between Windows", icon: "squareshape.split.2x2", Self.gapChoices.map { choice in
            let entry = item(choice.title, #selector(menuSetGap(_:)), represented: choice.points)
            entry.state = CGFloat(choice.points) == paneGap ? .on : .off
            return entry
        }))
        if let front, front.activationPolicy == .regular, let id = front.bundleIdentifier, !ignored.contains(id) {
            menu.addItem(item("Leave “\(front.localizedName ?? id)” Alone", #selector(menuToggleIgnored(_:)),
                              icon: "hand.raised", represented: id))
        }
        if !ignored.isEmpty {
            let apps = ignored.map { (id: $0, name: Self.appName($0)) }.sorted { $0.name < $1.name }
            menu.addItem(submenu("Apps Left Alone", icon: "hand.raised.slash", apps.map {
                item("Tile “\($0.name)” Again", #selector(menuToggleIgnored(_:)), represented: $0.id)
            }))
        }
        menu.addItem(.separator())

        menu.addItem(item(enabled ? "Pause Tiling" : "Resume Tiling", #selector(toggleEnabled),
                          icon: enabled ? "pause.circle" : "play.circle"))
        menu.addItem(item("Shortcuts", #selector(toggleCheatSheet), icon: "keyboard", key: "/", mods: modMask.union(.shift)))
        menu.addItem(item("Settings…", #selector(showSettings), icon: "gearshape", key: ","))
        menu.addItem(submenu("Help", icon: "questionmark.circle", [
            item("Pulsar Help", #selector(showHelp)),
            item("Getting Started…", #selector(showGettingStarted)),
            item("Re-tile Now", #selector(reloadNow)),
            .separator(),
            item("Check for Updates…", #selector(settingsCheckForUpdates)),
            item("Report a Bug…", #selector(reportBug)),
            item("Request a Feature…", #selector(requestFeature)),
            .separator(),
            item("About Pulsar", #selector(showAboutPanel)),
        ]))
        menu.addItem(.separator())
        menu.addItem(item("Quit Pulsar", #selector(quit), key: "q"))
    }

    /// Numbers first, then letters — a stable, predictable order for the submenu.
    private func orderedWorkspaceNames() -> [String] {
        var names = Set(store.workspaces.filter { !$0.value.isEmpty }.keys)
        names.insert(store.current)
        let numbers = names.filter { $0.count == 1 && $0.first!.isNumber }.sorted()
        let letters = names.filter { $0.count == 1 && $0.first!.isLetter }.sorted()
        return numbers + letters
    }

    @objc func selectWorkspace(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        switchWorkspace(name, from: "menu")
    }

    @objc func menuSetGap(_ sender: NSMenuItem) {
        if let points = sender.representedObject as? Int { setPaneGap(points) }
    }

    @objc func menuSendToWorkspace(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        moveToWorkspace(name)
    }

    @objc func toggleOrientationFromMenu() {
        toggleOrientation()
    }

    // MARK: - About

    @objc func showAboutPanel() {
        if let existing = aboutWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let width: CGFloat = 340
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 24, left: 22, bottom: 18, right: 22)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView()
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 96),
            icon.heightAnchor.constraint(equalToConstant: 96),
        ])

        let name = NSTextField(labelWithString: "Pulsar")
        name.font = .systemFont(ofSize: 22, weight: .semibold)
        name.alignment = .center

        let version = NSTextField(labelWithString: "Version \(Updater.currentVersion)")
        version.font = .systemFont(ofSize: 11)
        version.textColor = .secondaryLabelColor
        version.alignment = .center

        let tagline = NSTextField(labelWithString: "A tiling window manager for macOS.")
        tagline.font = .systemFont(ofSize: 12)
        tagline.textColor = .secondaryLabelColor
        tagline.alignment = .center
        tagline.preferredMaxLayoutWidth = width - 44

        stack.addArrangedSubview(icon)
        stack.setCustomSpacing(16, after: icon)
        stack.addArrangedSubview(name)
        stack.setCustomSpacing(2, after: name)
        stack.addArrangedSubview(version)
        stack.setCustomSpacing(14, after: version)
        stack.addArrangedSubview(tagline)


        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 260),
                              styleMask: [.titled, .closable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "About Pulsar"
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.contentView = NSView()
        window.contentView?.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor),
            stack.topAnchor.constraint(equalTo: window.contentView!.topAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: window.contentView!.bottomAnchor),
        ])
        window.setContentSize(NSSize(width: width, height: stack.fittingSize.height))
        window.center()

        aboutWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

}
