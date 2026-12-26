import AppKit

// Feedback entry points: one click to a bug report or a feature idea, with the boring
// diagnostic facts already on the clipboard so a report can be useful without an interrogation.

extension Controller {

    static let issueChooserURL = "https://github.com/Wizard242008/pulsar/issues/new/choose"
    static let bugReportURL = "https://github.com/Wizard242008/pulsar/issues/new?template=bug_report.yml"
    static let featureRequestURL = "https://github.com/Wizard242008/pulsar/issues/new?template=feature_request.yml"

    static func sysctlString(_ name: String) -> String {
        var size: size_t = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return "unknown" }
        return String(cString: buffer)
    }

    /// A short, pasteable snapshot for an issue. Deliberately no window titles or file paths;
    /// the reporter can add whatever else is relevant.
    static func diagnosticsText() -> String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let model = sysctlString("hw.model")
        let chip = sysctlString("machdep.cpu.brand_string")
        let memoryGB = String(format: "%.0f", Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824)
        let display: String
        if let screen = NSScreen.main {
            display = "\(Int(screen.frame.width))x\(Int(screen.frame.height)) @\(String(format: "%.1f", screen.backingScaleFactor))x"
        } else {
            display = "none"
        }
        let defaults = UserDefaults.standard
        let follow = defaults.object(forKey: "followAppAcrossWorkspaces") as? Bool ?? true
        let hover = defaults.bool(forKey: "focusFollowsMouse")
        let restore = defaults.object(forKey: "restoreOnLaunch") as? Bool ?? true
        let modifier = defaults.string(forKey: "hotkeyModifier") ?? "option"
        let chipPart = chip == "unknown" ? "" : " · \(chip)"
        return """
        Pulsar \(version) (build \(build))
        macOS \(os)
        Mac: \(model)\(chipPart)
        Memory: \(memoryGB) GB
        Display: \(display)
        Accessibility: \(AXIsProcessTrusted() ? "granted" : "not granted")
        Settings: follow=\(follow) hover=\(hover) restore=\(restore) modifier=\(modifier) gap=\(defaults.integer(forKey: "paneGap")) ignored=\((defaults.stringArray(forKey: "ignoredApps") ?? []).count)
        """
    }

    private func copyDiagnosticsToClipboard() -> String {
        let text = Controller.diagnosticsText()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        return text
    }

    private func openGitHub(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        NSWorkspace.shared.open(url)
    }

    @objc func reportBug() {
        _ = copyDiagnosticsToClipboard()
        let alert = NSAlert()
        alert.messageText = "Report a Bug"
        alert.informativeText = """
        Pulsar copied a diagnostic summary to your clipboard (version, macOS, Mac model, display, permissions and settings).

        The bug report form will open on GitHub — paste the details with ⌘V into the Diagnostics field and describe what happened.
        """
        alert.addButton(withTitle: "Open GitHub")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            openGitHub(Controller.bugReportURL)
        }
    }

    @objc func requestFeature() {
        openGitHub(Controller.featureRequestURL)
    }

    @objc func copyDiagnostics() {
        _ = copyDiagnosticsToClipboard()
        let alert = NSAlert()
        alert.messageText = "Diagnostics Copied"
        alert.informativeText = "Pulsar version, macOS, hardware, display and settings are on your clipboard."
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
