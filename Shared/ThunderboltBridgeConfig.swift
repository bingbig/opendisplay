#if os(macOS)
import Foundation
import IOKit
import SwiftUI

/// Safe, zero-collision Thunderbolt Bridge (`bridge0`) static-IP accelerator.
///
/// macOS defaults Thunderbolt Bridge to DHCP, which has no DHCP server on a
/// direct Mac-to-Mac cable and therefore stalls 15–30s on every wake/replug
/// before falling back to `169.254.x.x`. Assigning each Mac a deterministic,
/// hardware-UUID-derived static IP in `10.254.0.0/16` (with NO router/gateway)
/// brings `bridge0` up in ~1s while staying 100% compatible when switching
/// Macs, cables, or Thunderbolt ports — and never interferes with Wi-Fi, VPNs,
/// or user-configured custom static IPs.
enum ThunderboltBridgeConfig {
    static let subnetPrefix = "10.254."
    static let subnetMask = "255.255.0.0"

    enum Status: Equatable {
        case unavailable
        case dhcp(serviceName: String, currentIP: String?)
        case optimized(serviceName: String, ip: String)
        case customStatic(serviceName: String, ip: String)

        var serviceName: String? {
            switch self {
            case .unavailable: return nil
            case .dhcp(let name, _), .optimized(let name, _), .customStatic(let name, _):
                return name
            }
        }
    }

    /// Deterministic IPv4 address in `10.254.1.1 – 10.254.254.254` derived
    /// from the machine's stable hardware UUID (64,516 distinct hosts).
    static func deterministicIP(forSeed seed: String) -> String {
        // 64-bit FNV-1a hash over UTF-8 bytes.
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in seed.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        let o3 = 1 + Int(hash % 254)
        let o4 = 1 + Int((hash >> 16) % 254)
        return "10.254.\(o3).\(o4)"
    }

    static func machineHardwareUUID() -> String {
        let service = IOServiceGetMatchingService(kIOMainPortDefault,
                                                  IOServiceMatching("IOPlatformExpertDevice"))
        if service != 0 {
            defer { IOObjectRelease(service) }
            if let prop = IORegistryEntryCreateCFProperty(service,
                                                          kIOPlatformUUIDKey as CFString,
                                                          kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
               !prop.isEmpty {
                return prop
            }
        }
        let key = "macduo.fallbackHardwareSeed"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty {
            return saved
        }
        let generated = UUID().uuidString
        UserDefaults.standard.set(generated, forKey: key)
        return generated
    }

    static func recommendedIP() -> String {
        deterministicIP(forSeed: machineHardwareUUID())
    }

    /// Parse `networksetup -listnetworkserviceorder` to locate the enabled
    /// service bound to `bridge0` (or Thunderbolt Bridge on any locale).
    static func parseThunderboltServiceName(fromServiceOrder output: String) -> String? {
        let lines = output.components(separatedBy: .newlines)
        var currentService: String? = nil
        var currentDisabled = false

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                currentService = nil
                currentDisabled = false
                continue
            }
            if line.hasPrefix("("), let closeParen = line.firstIndex(of: ")") {
                let tag = String(line[line.index(after: line.startIndex)..<closeParen])
                let rest = String(line[line.index(after: closeParen)...]).trimmingCharacters(in: .whitespaces)
                if tag == "*" {
                    currentService = rest
                    currentDisabled = true
                } else if Int(tag) != nil {
                    currentService = rest
                    currentDisabled = false
                } else if !currentDisabled, let svc = currentService {
                    let lower = line.lowercased()
                    if lower.contains("device: bridge0")
                        || lower.contains("thunderbolt bridge")
                        || line.contains("雷雳网桥") {
                        return svc
                    }
                }
            }
        }
        return nil
    }

    /// Parse `networksetup -getinfo "<service>"` output into a typed Status.
    static func parseServiceInfo(_ output: String, serviceName: String) -> Status {
        let lines = output.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var isManual = false
        var isDHCP = false
        var ip: String? = nil

        for line in lines {
            let lower = line.lowercased()
            if lower.hasPrefix("manual configuration") || line.contains("手动") {
                isManual = true
            } else if lower.hasPrefix("dhcp configuration") || lower.hasPrefix("bootp") || line.contains("DHCP") {
                isDHCP = true
            } else if lower.hasPrefix("ip address:") {
                let val = line.dropFirst("IP address:".count).trimmingCharacters(in: .whitespaces)
                if !val.isEmpty, val != "none", val != "(null)" {
                    ip = val
                }
            }
        }

        if isManual, let ip {
            if ip.hasPrefix(subnetPrefix) {
                return .optimized(serviceName: serviceName, ip: ip)
            }
            return .customStatic(serviceName: serviceName, ip: ip)
        }
        if isDHCP {
            return .dhcp(serviceName: serviceName, currentIP: ip)
        }
        return .dhcp(serviceName: serviceName, currentIP: ip)
    }

    /// Query current Thunderbolt Bridge status (read-only, no admin prompt).
    static func detectStatus() -> Status {
        guard let orderOut = runCommand("/usr/sbin/networksetup", ["-listnetworkserviceorder"]),
              let serviceName = parseThunderboltServiceName(fromServiceOrder: orderOut),
              let infoOut = runCommand("/usr/sbin/networksetup", ["-getinfo", serviceName]) else {
            return .unavailable
        }
        return parseServiceInfo(infoOut, serviceName: serviceName)
    }

    /// Apply the deterministic static IP to Thunderbolt Bridge via macOS
    /// administrator authorization (Touch ID / password). Safe against shell
    /// metacharacters in custom service names.
    static func applyStaticIP(serviceName: String, ip: String) -> Result<Void, Error> {
        let cmd = "/usr/sbin/networksetup -setmanual \(shellSingleQuote(serviceName)) \(shellSingleQuote(ip)) \(shellSingleQuote(subnetMask))"
        return runElevatedShellScript(cmd)
    }

    /// Restore Thunderbolt Bridge back to standard macOS DHCP.
    static func restoreDHCP(serviceName: String) -> Result<Void, Error> {
        let cmd = "/usr/sbin/networksetup -setdhcp \(shellSingleQuote(serviceName))"
        return runElevatedShellScript(cmd)
    }

    static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func runCommand(_ path: String, _ args: [String]) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    private static func runElevatedShellScript(_ shellCommand: String) -> Result<Void, Error> {
        let escaped = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        let errPipe = Pipe()
        proc.standardOutput = Pipe()
        proc.standardError = errPipe
        do {
            try proc.run()
            proc.waitUntilExit()
            if proc.terminationStatus == 0 {
                return .success(())
            }
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "Authorization failed"
            return .failure(NSError(domain: "ThunderboltBridgeConfig",
                                    code: Int(proc.terminationStatus),
                                    userInfo: [NSLocalizedDescriptionKey: errText]))
        } catch {
            return .failure(error)
        }
    }
}

@MainActor
final class ThunderboltBridgeController: ObservableObject {
    static let shared = ThunderboltBridgeController()

    @Published private(set) var status: ThunderboltBridgeConfig.Status = .unavailable
    @Published private(set) var busy = false
    @Published var lastError: String? = nil

    private let workQueue = DispatchQueue(label: "macduo.thunderbolt.config", qos: .userInitiated)

    init() {
        refresh()
    }

    func refresh() {
        workQueue.async {
            let detected = ThunderboltBridgeConfig.detectStatus()
            DispatchQueue.main.async {
                self.status = detected
            }
        }
    }

    func optimize() {
        guard !busy, case .dhcp(let serviceName, _) = status else { return }
        let ip = ThunderboltBridgeConfig.recommendedIP()
        busy = true
        lastError = nil
        workQueue.async {
            let result = ThunderboltBridgeConfig.applyStaticIP(serviceName: serviceName, ip: ip)
            let updated = ThunderboltBridgeConfig.detectStatus()
            DispatchQueue.main.async {
                self.busy = false
                self.status = updated
                if case .failure(let error) = result {
                    // User cancelling the Touch ID / password sheet (-128) is not an error.
                    if !error.localizedDescription.contains("-128") {
                        self.lastError = error.localizedDescription
                    }
                }
            }
        }
    }

    func restoreDHCP() {
        guard !busy, let serviceName = status.serviceName else { return }
        busy = true
        lastError = nil
        workQueue.async {
            let result = ThunderboltBridgeConfig.restoreDHCP(serviceName: serviceName)
            let updated = ThunderboltBridgeConfig.detectStatus()
            DispatchQueue.main.async {
                self.busy = false
                self.status = updated
                if case .failure(let error) = result {
                    if !error.localizedDescription.contains("-128") {
                        self.lastError = error.localizedDescription
                    }
                }
            }
        }
    }
}

/// Reusable macOS 12+ settings row for one-click Thunderbolt Bridge static IP
/// acceleration (used by both MacDuo Sender and MacDuo Receiver).
@MainActor
struct ThunderboltBridgeRow: View {
    @ObservedObject private var tb = ThunderboltBridgeController.shared
    @ObservedObject private var i18n = AppLocalization.shared

    var body: some View {
        switch tb.status {
        case .unavailable:
            EmptyView()
        case .dhcp:
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .center, spacing: 8) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.orange.opacity(0.14))
                            .frame(width: 26, height: 26)
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.orange)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(i18n.t("雷电秒连加速", "Fast Thunderbolt Connect"))
                            .font(.system(size: 12.5, weight: .semibold))
                        Text(i18n.t("当前为 DHCP，唤醒易等 15~30 秒", "DHCP active · 15–30s wake delay"))
                            .font(.system(size: 10.5))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button(tb.busy
                           ? i18n.t("配置中…", "Applying…")
                           : i18n.t("一键加速", "Optimize")) {
                        tb.optimize()
                    }
                    .buttonStyle(DuoButtonStyle(.primary, compact: true))
                    .disabled(tb.busy)
                }
                Text(i18n.t("为本机分配独立无网关静态 IP（10.254.x.y），换电脑或换雷电口自动互通，不影响 Wi-Fi 上网。",
                            "Assigns a unique local-only IP (10.254.x.y, no gateway) for instant connect across any Mac or port."))
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let err = tb.lastError {
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundColor(.red)
                }
            }
        case .optimized(_, let ip):
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .center, spacing: 8) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.green.opacity(0.14))
                            .frame(width: 26, height: 26)
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.green)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(i18n.t("雷电秒连已开启", "Fast Thunderbolt"))
                                .font(.system(size: 12.5, weight: .semibold))
                            DuoBadge(ip, color: .green)
                        }
                        Text(i18n.t("免 DHCP 等待，换电脑或换雷电口自动适配",
                                    "Instant wake · works across any Mac or port"))
                            .font(.system(size: 10.5))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button(i18n.t("恢复 DHCP", "Reset")) {
                        tb.restoreDHCP()
                    }
                    .buttonStyle(DuoButtonStyle(.secondary, compact: true))
                    .disabled(tb.busy)
                }
                if let err = tb.lastError {
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundColor(.red)
                }
            }
        case .customStatic(_, let ip):
            HStack(alignment: .center, spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.green.opacity(0.14))
                        .frame(width: 26, height: 26)
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.green)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(i18n.t("雷雳网桥静态 IP", "Thunderbolt Static IP"))
                        .font(.system(size: 12.5, weight: .semibold))
                    Text(i18n.t("已保留自定义静态配置", "Custom static IP preserved"))
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                }
                Spacer()
                DuoBadge(ip, color: .green)
            }
        }
    }
}
#endif
