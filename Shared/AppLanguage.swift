import Combine
import Foundation

/// User-selectable interface language for MacDuo (defaults to Simplified Chinese,
/// with instant switching to English without restarting the app).
enum AppLanguage: String, CaseIterable, Identifiable {
    case zhHans = "zh-Hans"
    case en = "en"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .zhHans: return "简体中文"
        case .en: return "English"
        }
    }
}

final class AppLocalization: ObservableObject {
    static let storageKey = "appLanguage"
    static let shared = AppLocalization()

    @Published var language: AppLanguage {
        didSet {
            UserDefaults.standard.set(language.rawValue, forKey: Self.storageKey)
        }
    }

    init(defaults: UserDefaults = .standard) {
        if let saved = defaults.string(forKey: Self.storageKey),
           let parsed = AppLanguage(rawValue: saved) {
            self.language = parsed
        } else {
            self.language = .zhHans
        }
    }

    var isChinese: Bool { language == .zhHans }

    func t(_ zh: String, _ en: String) -> String {
        isChinese ? zh : en
    }

    /// Translate dynamic sender/receiver status lines into Chinese while keeping
    /// the internal status strings stable for logs and status-color checks.
    func localizedStatus(_ raw: String) -> String {
        guard isChinese else { return raw }
        if raw.hasPrefix("Extending to Mac ") {
            return "扩展显示中 " + raw.dropFirst("Extending to Mac ".count)
        }
        if raw.hasPrefix("Mirroring ") {
            return "镜像显示中 " + raw.dropFirst("Mirroring ".count)
        }
        if raw.hasPrefix("Connected to ") {
            return "已连接到 " + raw.dropFirst("Connected to ".count)
        }
        if raw == "Connected" { return "已连接" }
        if raw == "Ready to connect" { return "等待连接" }
        if raw == "Waiting for the device to connect…" { return "正在等待设备连接…" }
        if raw == "Waiting for a device…" { return "正在等待设备…" }
        if raw == "Asleep — resumes on wake" { return "已休眠 — 唤醒后自动恢复" }
        if raw == "Closed" { return "已关闭" }
        if raw == "Stopped" { return "已停止" }
        if raw.hasPrefix("Receiving ") {
            return "正在接收 " + raw.dropFirst("Receiving ".count)
        }
        if raw.hasSuffix(" is asleep — reconnects when it wakes…") {
            let name = raw.dropLast(" is asleep — reconnects when it wakes…".count)
            return "\(name) 已休眠 — 唤醒后自动重连…"
        }
        if raw.hasPrefix("Capture stopped: ") {
            return "画面采集已停止：" + raw.dropFirst("Capture stopped: ".count)
        }
        if raw.hasPrefix("Failed: ") {
            return "连接失败：" + raw.dropFirst("Failed: ".count)
        }
        return raw
    }

    func localizedTransport(_ raw: String) -> String {
        guard isChinese else { return raw }
        switch raw {
        case "Cable": return "有线"
        case "WiFi": return "Wi-Fi"
        case "USB": return "USB 有线"
        case "USB · WiFi": return "USB · Wi-Fi"
        default: return raw
        }
    }
}

func L(_ zh: String, _ en: String) -> String {
    AppLocalization.shared.t(zh, en)
}
