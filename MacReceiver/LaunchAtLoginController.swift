// Launch-at-login manager for OpenDisplay Receiver (macOS 12+).
// Uses a per-user LaunchAgent plist in ~/Library/LaunchAgents so it works
// identically on macOS 12, 13, 14, and 15+ as well as ad-hoc Dev builds.

import Foundation

struct LaunchAtLoginController {
    let label: String
    let appBundlePath: String
    let launchAgentsDirectory: URL

    init(label: String = Bundle.main.bundleIdentifier ?? "com.peetzweg.opensidecar.mac.receiver",
         appBundlePath: String = Bundle.main.bundlePath,
         launchAgentsDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
             .appendingPathComponent("Library/LaunchAgents", isDirectory: true)) {
        self.label = label
        self.appBundlePath = appBundlePath
        self.launchAgentsDirectory = launchAgentsDirectory
    }

    var plistURL: URL {
        launchAgentsDirectory.appendingPathComponent("\(label).plist")
    }

    var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    @discardableResult
    func setEnabled(_ enabled: Bool) -> Bool {
        let fm = FileManager.default
        if enabled {
            do {
                try fm.createDirectory(at: launchAgentsDirectory,
                                       withIntermediateDirectories: true)
                let plist: [String: Any] = [
                    "Label": label,
                    "ProgramArguments": ["/usr/bin/open", "-a", appBundlePath],
                    "RunAtLoad": true,
                    "LimitLoadToSessionType": "Aqua",
                ]
                let data = try PropertyListSerialization.data(
                    fromPropertyList: plist, format: .xml, options: 0)
                try data.write(to: plistURL, options: .atomic)
                Log.info("launch at login enabled (\(plistURL.path))")
                return true
            } catch {
                Log.info("failed to enable launch at login: \(error)")
                return false
            }
        } else {
            guard fm.fileExists(atPath: plistURL.path) else { return true }
            do {
                try fm.removeItem(at: plistURL)
                Log.info("launch at login disabled")
                return true
            } catch {
                Log.info("failed to disable launch at login: \(error)")
                return false
            }
        }
    }
}
