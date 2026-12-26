import AppKit

// Pulsar's Settings and Help windows.
//
// Kept in AppKit rather than SwiftUI: the rest of the app is AppKit, the windows are small, and a
// plain stack view of native controls inherits the system look without a second UI framework.

extension Controller {

    // MARK: - Settings

    @objc func showSettings() {
        if let existing = settingsWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        // A scroll view, because this window now has enough rows to outgrow a laptop screen, and the
        // previous fixed-height stack simply clipped whatever did not fit. Width is fixed so the
        // wrapping descriptions stay readable; height is capped to the screen it opens on.
        let width: CGFloat = 560
        let margin: CGFloat = 22

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 520),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Pulsar Settings"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 520, height: 360)

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder

        let content = FlippedView()
        content.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: margin),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -margin),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),
        ])

        // Rows are pinned to both margins by hand: the stack's own alignment produced three
        // different left edges, and a centered popup is easier to constrain directly.
        @discardableResult
        func add(_ view: NSView, spacingAfter: CGFloat) -> NSView {
            stack.addArrangedSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            ])
            stack.setCustomSpacing(spacingAfter, after: view)
            return view
        }

        func heading(_ text: String) -> NSView {
            let label = NSTextField(labelWithString: text)
            label.font = .systemFont(ofSize: 11, weight: .semibold)
            label.textColor = .secondaryLabelColor
            return label
        }

        /// A checkbox with its explanation indented to the label, not to the checkbox box.
        func option(_ title: String, on: Bool, action: Selector, note: String) -> NSView {
            let container = NSView()
            let box = NSButton(checkboxWithTitle: title, target: self, action: action)
            box.state = on ? .on : .off
            let detail = NSTextField(wrappingLabelWithString: note)
            detail.font = .systemFont(ofSize: 11)
            detail.textColor = .secondaryLabelColor

            for view in [box, detail] as [NSView] {
                view.translatesAutoresizingMaskIntoConstraints = false
                container.addSubview(view)
            }
            NSLayoutConstraint.activate([
                box.topAnchor.constraint(equalTo: container.topAnchor),
                box.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                box.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor),
                detail.topAnchor.constraint(equalTo: box.bottomAnchor, constant: 2),
                detail.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
                detail.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                detail.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
            return container
        }

        /// A horizontal row of buttons that wraps by shrinking its titles rather than clipping.
        func buttonRow(_ items: [(String, Selector)]) -> NSView {
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 8
            row.alignment = .centerY
            row.distribution = .fillProportionally
            for (title, action) in items {
                let button = NSButton(title: title, target: self, action: action)
                button.bezelStyle = .rounded
                button.setContentHuggingPriority(.defaultLow, for: .horizontal)
                button.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
                row.addArrangedSubview(button)
            }
            return row
        }

        /// A label on the left and a popup on the right.
        func popupRow(_ title: String, _ choices: [String], selected: Int, action: Selector) -> NSView {
            let row = NSView()
            let label = NSTextField(labelWithString: title)
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            popup.addItems(withTitles: choices)
            popup.selectItem(at: selected)
            popup.target = self
            popup.action = action
            for view in [label, popup] as [NSView] {
                view.translatesAutoresizingMaskIntoConstraints = false
                row.addSubview(view)
            }
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                label.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                popup.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                popup.topAnchor.constraint(equalTo: row.topAnchor),
                popup.bottomAnchor.constraint(equalTo: row.bottomAnchor),
                popup.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 12),
            ])
            return row
        }

        // MARK: LAYOUT

        add(heading("LAYOUT"), spacingAfter: 8)
        add(popupRow("Space between windows", Self.gapChoices.map(\.title),
                     selected: Self.gapChoices.firstIndex { CGFloat($0.points) == paneGap } ?? 0,
                     action: #selector(settingsGapChanged(_:))), spacingAfter: 8)
        let ignoredNote = NSTextField(wrappingLabelWithString: ignoredApps.isEmpty
            ? "To keep an app out of the layout, bring it to the front and choose “Leave … Alone” in the Pulsar menu."
            : "Left alone: " + ignoredApps.map(Self.appName).sorted().joined(separator: ", ")
                + ". Change this in the Pulsar menu.")
        ignoredNote.font = .systemFont(ofSize: 11)
        ignoredNote.textColor = .secondaryLabelColor
        add(ignoredNote, spacingAfter: 22)

        // MARK: BEHAVIOUR

        add(heading("BEHAVIOUR"), spacingAfter: 8)
        add(option("Follow an app to its workspace", on: followAppAcrossWorkspaces,
                   action: #selector(settingsToggleFollow),
                   note: "Clicking an app in the Dock, or reaching it with Cmd-Tab, jumps to the workspace holding its window."), spacingAfter: 10)
        add(option("Focus follows mouse", on: focusFollowsMouse,
                   action: #selector(settingsToggleHover),
                   note: "Moving the pointer over a window focuses it. Costs nothing while the mouse is still; each focus change costs about 10 ms."), spacingAfter: 10)
        add(option("Restore my layout at launch", on: restoreOnLaunch,
                   action: #selector(settingsToggleRestore),
                   note: "Puts windows back on their workspaces and reopens the workspace you were using."), spacingAfter: 10)
        add(option("Open Pulsar at login", on: LoginItem.isEnabled,
                   action: #selector(settingsToggleLogin(_:)),
                   note: "Starts tiling as soon as you log in."), spacingAfter: 10)
        let whatsNewOn = UserDefaults.standard.object(forKey: "showWhatsNew") == nil
            || UserDefaults.standard.bool(forKey: "showWhatsNew")
        add(option("Show what's new after an update", on: whatsNewOn,
                   action: #selector(settingsToggleWhatsNew),
                   note: "A short note listing the fixes in the version you just installed. Never shown on an ordinary launch."), spacingAfter: 22)

        // MARK: KEYS

        add(heading("KEYS"), spacingAfter: 8)
        add(popupRow("Modifier for all shortcuts",
                     ["Option ⌥", "Control ⌃", "Command ⌘", "Control + Option ⌃⌥"],
                     selected: Self.modifierNames.firstIndex(of: hotkeyModifierName) ?? 0,
                     action: #selector(settingsModifierChanged(_:))), spacingAfter: 6)

        let modifierNote = NSTextField(wrappingLabelWithString:
            "Applies to focus, move, resize, layout and workspace shortcuts. Shift is added for the “move” variants. Command replaces everyday shortcuts such as ⌘C, ⌘V and ⌘Q in every app; Control + Option conflicts with the least.")
        modifierNote.font = .systemFont(ofSize: 11)
        modifierNote.textColor = .secondaryLabelColor
        add(modifierNote, spacingAfter: 8)

        add(buttonRow([("Show the Guided Tour…", #selector(settingsShowTour)),
                       ("Shortcut Card", #selector(toggleCheatSheet)),
                       ("Pulsar Help", #selector(showHelp))]), spacingAfter: 22)

        // MARK: PERMISSIONS

        add(heading("PERMISSIONS"), spacingAfter: 8)
        let trusted = AXIsProcessTrusted()
        let status = NSTextField(wrappingLabelWithString: trusted
            ? "✓  Accessibility granted — Pulsar can read and arrange windows."
            : "●  Accessibility is not granted. Pulsar cannot see windows, so nothing will tile.")
        status.font = .systemFont(ofSize: 12, weight: .medium)
        status.textColor = trusted ? .systemGreen : .systemOrange
        add(status, spacingAfter: 8)

        if trusted {
            add(buttonRow([("Re-tile Now", #selector(settingsRetile)),
                           ("Relaunch Pulsar", #selector(relaunchApp))]), spacingAfter: 6)
            let note = NSTextField(wrappingLabelWithString:
                "Tiling starts by itself once the permission is on. If it has not, relaunch.")
            note.font = .systemFont(ofSize: 11)
            note.textColor = .secondaryLabelColor
            add(note, spacingAfter: 22)
        } else {
            add(buttonRow([("Open Accessibility Settings…", #selector(openAccessibilityPane)),
                           ("Check Again", #selector(settingsCheckPermission))]), spacingAfter: 6)
            let note = NSTextField(wrappingLabelWithString:
                "In System Settings, switch Pulsar on under Privacy & Security → Accessibility. Tiling starts by itself.")
            note.font = .systemFont(ofSize: 11)
            note.textColor = .secondaryLabelColor
            add(note, spacingAfter: 22)
        }

        // MARK: GENERAL

        add(heading("GENERAL"), spacingAfter: 8)
        add(buttonRow([("Check for Updates…", #selector(settingsCheckForUpdates)),
                       ("Show Log", #selector(settingsShowLog))]), spacingAfter: 8)
        add(buttonRow([("Report a Bug…", #selector(reportBug)),
                       ("Request a Feature…", #selector(requestFeature))]), spacingAfter: 12)

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let footer = NSTextField(wrappingLabelWithString:
            "Pulsar \(version) (build \(build)) · settings are stored in com.devansh.pulsar.plist and apply immediately.")
        footer.font = .systemFont(ofSize: 11)
        footer.textColor = .tertiaryLabelColor
        add(footer, spacingAfter: 0)

        scroll.documentView = content
        window.contentView = scroll
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: width - 2),
            scroll.documentView!.topAnchor.constraint(equalTo: scroll.contentView.topAnchor, constant: 0),
        ])

        // Size to the content when it is shorter than the screen, otherwise fill the screen.
        content.layoutSubtreeIfNeeded()
        let needed = stack.fittingSize.height + 36
        let visible = (NSScreen.main?.visibleFrame.height ?? 800) - 80
        window.setContentSize(NSSize(width: width, height: min(needed, visible)))
        window.center()

        settingsWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func settingsShowTour() { showOnboarding(force: true) }

    @objc func settingsToggleWhatsNew(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "showWhatsNew")
    }

    @objc func settingsToggleLogin(_ sender: NSButton) {
        if let problem = LoginItem.set(sender.state == .on) {
            alert("Couldn’t change the login item", problem)
        }
        sender.state = LoginItem.isEnabled ? .on : .off
    }

    @objc func settingsCheckPermission() {
        // Rebuild the window so the status line and buttons reflect the current answer.
        settingsWindow?.close()
        settingsWindow = nil
        showSettings()
    }

    @objc func settingsToggleFollow(_ sender: NSButton) {
        followAppAcrossWorkspaces = (sender.state == .on)
        UserDefaults.standard.set(followAppAcrossWorkspaces, forKey: "followAppAcrossWorkspaces")
    }

    @objc func settingsToggleHover(_ sender: NSButton) {
        focusFollowsMouse = (sender.state == .on)
        UserDefaults.standard.set(focusFollowsMouse, forKey: "focusFollowsMouse")
    }

    @objc func settingsToggleRestore(_ sender: NSButton) {
        restoreOnLaunch = (sender.state == .on)
        UserDefaults.standard.set(restoreOnLaunch, forKey: "restoreOnLaunch")
    }

    @objc func settingsModifierChanged(_ sender: NSPopUpButton) {
        let name = Self.modifierNames[max(0, min(sender.indexOfSelectedItem, Self.modifierNames.count - 1))]
        UserDefaults.standard.set(name, forKey: "hotkeyModifier")
        reRegisterHotkeys()
        closeCheatSheet()
        if onboardingWindow != nil { renderOnboardingStep() }
    }

    static let modifierNames = ["option", "control", "command", "control-option"]

    @objc func settingsGapChanged(_ sender: NSPopUpButton) {
        setPaneGap(Self.gapChoices[max(0, min(sender.indexOfSelectedItem, Self.gapChoices.count - 1))].points)
    }

    @objc func settingsRetile() { refresh() }

    @objc func settingsShowLog() {
        NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/Pulsar.log"))
    }

    // MARK: - Updates

    func checkForUpdates(userInitiated: Bool) {
        Updater.check { [weak self] result in
            guard let self else { return }
            switch result {
            case .upToDate(let current):
                if userInitiated {
                    self.alert("You’re up to date", "Pulsar \(current) is the latest version.")
                }
            case .available(let release):
                self.present(release)
            case .failed(let message):
                if userInitiated { self.alert("Couldn’t check for updates", message) }
            }
        }
    }

    /// Checked once a day in the background; never blocks launch.
    ///
    /// Checking only at launch meant an app that stays open for weeks never checked again. The
    /// system scheduler picks a quiet moment, so this adds no timer of our own.
    func startUpdateSchedule() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            self?.autoCheckForUpdates()
        }
        let activity = NSBackgroundActivityScheduler(identifier: "com.devansh.pulsar.updatecheck")
        activity.repeats = true
        activity.interval = 6 * 60 * 60
        activity.qualityOfService = .background
        activity.schedule { [weak self] done in
            DispatchQueue.main.async { self?.autoCheckForUpdates() }
            done(.finished)
        }
        updateActivity = activity
    }

    func autoCheckForUpdates() {
        let defaults = UserDefaults.standard
        let last = defaults.double(forKey: "lastUpdateCheck")
        guard Date().timeIntervalSince1970 - last > 86_400 else { return }
        Updater.check { [weak self] result in
            // Being offline is not a check; leave the date alone so the next chance is taken.
            if case .failed = result { return }
            defaults.set(Date().timeIntervalSince1970, forKey: "lastUpdateCheck")
            if case .available(let release) = result { self?.present(release) }
        }
    }

    private func alert(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func present(_ release: Updater.Release) {
        let alert = NSAlert()
        alert.messageText = "Pulsar \(release.version) is available"
        alert.informativeText = release.notes.isEmpty
            ? "You’re running \(Updater.currentVersion)."
            : String(release.notes.prefix(700))
        alert.addButton(withTitle: "Install Update")
        alert.addButton(withTitle: "Release Notes")
        alert.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            Updater.install(release) { [weak self] error in
                if let error {
                    self?.alert("Update failed", error)
                } else {
                    // The installer waits for this process before it swaps the app and reopens it.
                    log("update: installing \(release.version), quitting")
                    NSApp.terminate(nil)
                }
            }
        case .alertSecondButtonReturn:
            if let url = release.pageURL { NSWorkspace.shared.open(url) }
        default:
            break
        }
    }

    @objc func settingsCheckForUpdates() { checkForUpdates(userInitiated: true) }

    // MARK: - Help

    @objc func showHelp() {
        if let existing = helpWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 660),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Pulsar Help"
        window.isReleasedWhenClosed = false
        window.center()

        // Built explicitly: storage → layout manager → container → view. The convenience
        // initialisers are convenient right up until one of them lays out against a nil manager.
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 680, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 680, height: 620),
                                  textContainer: container)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 18, height: 18)
        textView.autoresizingMask = NSView.AutoresizingMask.width
        container.widthTracksTextView = true
        container.containerSize = NSSize(width: 680, height: CGFloat.greatestFiniteMagnitude)

        let markdown = (Bundle.main.url(forResource: "README", withExtension: "md")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) })
            ?? Self.fallbackHelp

        storage.setAttributedString(Self.render(markdown))

        let scroll = NSScrollView(frame: window.contentView!.bounds)
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.autoresizingMask = [.width, .height]
        window.contentView?.addSubview(scroll)

        helpWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Renders the bundled README for display.
    ///
    /// A small, purpose-built Markdown renderer: headings, bullets, fenced code, aligned tables and
    /// inline bold / code / links. Deliberately not `NSAttributedString(markdown:)` — the document
    /// is ours, so a predictable subset beats a general parser that can fail at runtime.
    static func render(_ markdown: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let bodyFont = NSFont.systemFont(ofSize: 13)
        let codeFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        let boldBody = NSFont.systemFont(ofSize: 13, weight: .semibold)

        func style(before: CGFloat, after: CGFloat, indent: CGFloat = 0) -> NSParagraphStyle {
            let p = NSMutableParagraphStyle()
            p.paragraphSpacingBefore = before
            p.paragraphSpacing = after
            p.headIndent = indent
            p.firstLineHeadIndent = indent
            p.lineSpacing = 1.5
            return p
        }

        /// Handles **bold**, `code` and [label](url) inside a line.
        func inline(_ text: String, font: NSFont, color: NSColor = .labelColor) -> NSAttributedString {
            let result = NSMutableAttributedString()
            let pattern = try! NSRegularExpression(pattern: #"(\*\*[^*]+\*\*)|(`[^`]+`)|(\[[^\]]+\]\([^)]+\))"#)
            let ns = text as NSString
            var cursor = 0
            let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]

            for match in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                if match.range.location > cursor {
                    result.append(NSAttributedString(string: ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)), attributes: base))
                }
                let token = ns.substring(with: match.range)
                if token.hasPrefix("**") {
                    let inner = token.dropFirst(2).dropLast(2)
                    result.append(NSAttributedString(string: String(inner), attributes: [
                        .font: NSFont.systemFont(ofSize: font.pointSize, weight: .semibold),
                        .foregroundColor: color,
                    ]))
                } else if token.hasPrefix("`") {
                    let inner = token.dropFirst().dropLast()
                    result.append(NSAttributedString(string: String(inner), attributes: [
                        .font: codeFont,
                        .foregroundColor: NSColor.labelColor,
                        .backgroundColor: NSColor.labelColor.withAlphaComponent(0.07),
                    ]))
                } else if let open = token.firstIndex(of: "["),
                          let close = token.firstIndex(of: "]"),
                          let urlStart = token.firstIndex(of: "(") {
                    let label = String(token[token.index(after: open)..<close])
                    let url = String(token[token.index(after: urlStart)..<token.index(before: token.endIndex)])
                    var attributes = base
                    attributes[.foregroundColor] = NSColor.linkColor
                    if let link = URL(string: url) { attributes[.link] = link }
                    result.append(NSAttributedString(string: label, attributes: attributes))
                } else {
                    result.append(NSAttributedString(string: token, attributes: base))
                }
                cursor = match.range.location + match.range.length
            }
            if cursor < ns.length {
                result.append(NSAttributedString(string: ns.substring(from: cursor), attributes: base))
            }
            return result
        }

        /// Visible length of a cell, ignoring markdown punctuation.
        func visibleLength(_ text: String) -> Int {
            text.replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "`", with: "")
                .count
        }

        func append(_ string: NSAttributedString, spacing: NSParagraphStyle) {
            let mutable = NSMutableAttributedString(attributedString: string)
            mutable.addAttribute(.paragraphStyle, value: spacing,
                                 range: NSRange(location: 0, length: mutable.length))
            out.append(mutable)
            out.append(NSAttributedString(string: "\n"))
        }

        // Collect lines first: tables need a pass to size their columns.
        // The README carries a little HTML for its GitHub header; strip the tags, keep the text.
        var prepared = markdown
        for (pattern, replacement) in [("<h1[^>]*>", "# "), ("</h1>", ""),
                                       ("<h2[^>]*>", "## "), ("</h2>", ""),
                                       ("<br\\s*/?>", "\n")] {
            prepared = prepared.replacingOccurrences(of: pattern, with: replacement,
                                                     options: .regularExpression)
        }
        let sanitised = prepared.replacingOccurrences(of: "<[^>]+>", with: "",
                                                      options: .regularExpression)
        let lines = sanitised.components(separatedBy: .newlines)
        var index = 0
        var inCode = false
        var lastWasBlank = false

        while index < lines.count {
            let line = inCode ? lines[index] : lines[index].trimmingCharacters(in: .whitespaces)

            // The README uses a little HTML for its header (centred title, badges, <details>).
            // In the Help window those tags are noise, so they are skipped and their markdown
            // contents render normally.
            let trimmedLine = line.trimmingCharacters(in: .whitespaces)
            if trimmedLine.hasPrefix("<") { index += 1; continue }
            if line.hasPrefix("![") { index += 1; continue }      // images have nothing to show here
            if line.hasPrefix("```") { inCode.toggle(); index += 1; continue }

            if inCode {
                append(inline(line.isEmpty ? " " : line, font: codeFont), spacing: style(before: 0, after: 0))
                index += 1
                continue
            }

            // Table block: consecutive lines starting with |
            if line.hasPrefix("|") {
                var rows: [[String]] = []
                while index < lines.count, lines[index].hasPrefix("|") {
                    var cells = lines[index].split(separator: "|", omittingEmptySubsequences: false)
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                    // The leading and trailing entries are the delimiters; interior empties are
                    // real cells (an unlabelled first column), so they must be kept.
                    if cells.first?.isEmpty == true { cells.removeFirst() }
                    if cells.last?.isEmpty == true { cells.removeLast() }
                    if !cells.allSatisfy({ $0.allSatisfy { $0 == "-" || $0 == ":" } }) {
                        rows.append(cells)
                    }
                    index += 1
                }
                let columnCount = rows.map(\.count).max() ?? 0
                var widths = [Int](repeating: 0, count: columnCount)
                for row in rows {
                    for (column, cell) in row.enumerated() where column < columnCount {
                        widths[column] = max(widths[column], visibleLength(cell))
                    }
                }
                for (rowIndex, row) in rows.enumerated() {
                    let font = rowIndex == 0
                        ? NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold)
                        : NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
                    let color: NSColor = rowIndex == 0 ? .labelColor : .secondaryLabelColor

                    let line = NSMutableAttributedString()
                    for column in 0..<columnCount {
                        let cell = column < row.count ? row[column] : ""
                        line.append(inline(cell, font: font, color: color))
                        let padding = max(0, widths[column] - visibleLength(cell)) + (column < columnCount - 1 ? 2 : 0)
                        line.append(NSAttributedString(string: String(repeating: " ", count: padding),
                                                       attributes: [.font: font]))
                    }
                    append(line, spacing: style(before: 0, after: rowIndex == rows.count - 1 ? 8 : 0))
                }
                continue
            }

            if line.hasPrefix("# ") {
                append(inline(String(line.dropFirst(2)), font: .systemFont(ofSize: 24, weight: .bold)),
                       spacing: style(before: 4, after: 10))
            } else if line.hasPrefix("## ") {
                append(inline(String(line.dropFirst(3)), font: .systemFont(ofSize: 15, weight: .bold)),
                       spacing: style(before: 16, after: 4))
            } else if line.hasPrefix("### ") {
                append(inline(String(line.dropFirst(4)), font: boldBody), spacing: style(before: 12, after: 2))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                append(inline("•  " + String(line.dropFirst(2)), font: bodyFont),
                       spacing: style(before: 1, after: 1, indent: 12))
            } else if line.hasPrefix("> ") {
                append(inline(String(line.dropFirst(2)), font: bodyFont, color: .secondaryLabelColor),
                       spacing: style(before: 2, after: 6, indent: 12))
            } else if line == "---" {
                append(NSAttributedString(string: String(repeating: "─", count: 56),
                                          attributes: [.font: codeFont, .foregroundColor: NSColor.tertiaryLabelColor]),
                       spacing: style(before: 6, after: 6))
            } else if line.isEmpty {
                if !lastWasBlank { out.append(NSAttributedString(string: "\n")) }
                lastWasBlank = true
                index += 1
                continue
            } else {
                append(inline(line, font: bodyFont), spacing: style(before: 0, after: 3))
            }
            if !line.isEmpty { lastWasBlank = false }
            index += 1
        }
        while out.string.hasPrefix("\n") {
            out.deleteCharacters(in: NSRange(location: 0, length: 1))
        }
        return out
    }

    static let fallbackHelp = """
    # Pulsar

    A tiling window manager for macOS.

    ## Keys
    alt + h / j / k / l      focus left / down / up / right
    alt + shift + h j k l    move the focused window
    alt + -  /  alt + =      shrink / grow
    alt + /                  toggle horizontal / vertical
    alt + `                  back to the last workspace
    alt + shift + /          shortcut card
    alt + 1…9                switch workspace
    alt + shift + 1…9        send window to workspace
    alt + a…z                lettered workspaces

    Settings are in the menu bar under “Settings…”.
    """

}

/// Scroll-view document view that lays out from the top instead of the bottom.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
