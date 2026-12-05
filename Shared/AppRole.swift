import Foundation

/// Operating role of the unified MacDuo app, persisted across launches so each
/// Mac automatically resumes as either the primary Sender or the Receiver display.
enum AppRole: String, CaseIterable, Identifiable {
    case sender
    case receiver

    var id: String { rawValue }

    static let storageKey = "macduo.appRole"

    static var senderSupportedOnCurrentOS: Bool {
        if #available(macOS 14.0, *) { return true }
        return false
    }

    static func loadSaved(from defaults: UserDefaults = .standard) -> AppRole? {
        if let raw = defaults.string(forKey: "role"), let parsed = AppRole(rawValue: raw) {
            return effectiveRole(parsed)
        }
        guard let raw = defaults.string(forKey: storageKey),
              let parsed = AppRole(rawValue: raw) else {
            return nil
        }
        return effectiveRole(parsed)
    }

    static func save(_ role: AppRole, to defaults: UserDefaults = .standard) {
        defaults.set(role.rawValue, forKey: storageKey)
    }

    /// On macOS 12–13 (where ScreenCaptureKit virtual-display capture is
    /// unavailable), clamp any saved `.sender` role gracefully to `.receiver`.
    static func effectiveRole(_ role: AppRole, senderSupported: Bool = senderSupportedOnCurrentOS) -> AppRole {
        if role == .sender && !senderSupported {
            return .receiver
        }
        return role
    }
}
