import Foundation
import ServiceManagement

/// Starting at login.
///
/// Uses the system's own login-item list, so it also shows up in System Settings → General →
/// Login Items. Early installs used a hand-placed LaunchAgent instead; that one is honoured while
/// it exists, so nobody ends up with two copies being started.
enum LoginItem {

    private static let legacyAgent = URL(fileURLWithPath: NSHomeDirectory()
        + "/Library/LaunchAgents/com.devansh.pulsar.plist")

    private static var hasLegacyAgent: Bool {
        FileManager.default.fileExists(atPath: legacyAgent.path)
    }

    static var isEnabled: Bool { hasLegacyAgent || SMAppService.mainApp.status == .enabled }

    /// Returns a message when the change could not be made.
    static func set(_ on: Bool) -> String? {
        do {
            if on {
                if !isEnabled { try SMAppService.mainApp.register() }
                if !isEnabled { return "Allow Pulsar under System Settings → General → Login Items." }
            } else {
                if hasLegacyAgent { try FileManager.default.removeItem(at: legacyAgent) }
                if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
