import SwiftUI
import Network
import Combine
import Sparkle

/// How the app presents itself. One bundle, switched at runtime via the
/// activation policy — like Raycast/Hammerspoon style background agents.
enum AppPresentation: String, CaseIterable {
    case menuBar, dock, background

    var label: String {
        switch self {
        case .menuBar: return L("菜单栏", "Menu bar")
        case .dock: return L("程序坞 (Dock)", "Dock")
        case .background: return L("仅后台运行", "Background only")
        }
    }
}

@main
struct OpenSidecarMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var controller = SenderController.shared

    var body: some Scene {
        MenuBarExtra(isInserted: Binding(
            get: { controller.presentation == .menuBar },
            set: { _ in }
        )) {
            ContentView(controller: controller)
        } label: {
            Image(systemName: controller.running
                  ? "rectangle.on.rectangle.fill" : "rectangle.on.rectangle")
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let presentation = SenderController.shared.presentation
        NSApp.setActivationPolicy(presentation == .dock ? .regular : .accessory)
        if presentation != .menuBar {
            MainWindow.show()
        }
    }

    // Background/Dock modes: opening the app again (Spotlight, Finder, Dock
    // click) brings up the control window — Hammerspoon-style.
    func applicationShouldHandleReopen(_ sender: NSApplication,
                                       hasVisibleWindows: Bool) -> Bool {
        MainWindow.show()
        return false
    }
}

/// The control panel as a regular window, for Dock/background presentation.
@MainActor
enum MainWindow {
    private static var window: NSWindow?

    static func show() {
        if window == nil {
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 424, height: 610),
                styleMask: [.titled, .closable, .miniaturizable],
                backing: .buffered, defer: false)
            w.title = "MacDuo"
            w.titlebarAppearsTransparent = true
            w.contentView = NSHostingView(
                rootView: ContentView(controller: SenderController.shared))
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

enum ConnectionTarget: Hashable {
    case usb(udid: String?)           // wired via built-in usbmuxd; nil = first device
    case wifi(NWBrowser.Result)       // discovered via Bonjour

    /// Stable identity for sessions and persistence — survives Bonjour
    /// re-discovery (fresh NWBrowser.Result) and USB replugs (new DeviceID).
    var sessionID: String {
        switch self {
        case .usb(let udid): return "usb:\(udid ?? "first")"
        case .wifi(let result):
            if case .service(let name, _, _, _) = result.endpoint { return "wifi:\(name)" }
            return "wifi:unknown"
        }
    }
}

/// One connected (or connecting) device: its target, its sender pipeline,
/// and the per-device status the UI shows. Each session owns a full pipeline
/// — virtual display, capture, encoder, socket — so devices are independent:
/// one disconnecting never stalls the others.
@MainActor
final class DeviceSession: ObservableObject, Identifiable {
    nonisolated let id: String
    let target: ConnectionTarget
    let name: String
    let sender: MacSender

    @Published var status = "Starting…"
    @Published var framesSent = 0
    // The sender's start() threw: the pipeline is freed, only this row's
    // error text remains. A failed session must never swallow a fresh
    // connect for its device the way a live one does.
    @Published var failed = false
    // Receiver's per-install identity (from hello) — the key for recognizing
    // the same physical device across USB and WiFi.
    var deviceID: String?
    // "iPhone" / "iPad" from hello — naming fallback while (or in case)
    // lockdown hasn't resolved the device's real name.
    var deviceKind: String?
    // Power actions the receiver offers on the live path (PROTOCOL.md 6.6).
    // Every hello replaces it, so it follows the session on and off the cable.
    @Published var powerActions: [PowerAction] = []
    // `target` names the identity the session was created for; the live
    // transport can migrate (cable-in upgrade, unplug failover) — these
    // track where the sender actually is right now.
    @Published var onUSB: Bool
    // The udid the session is (or was last) cabled through, so a usbmuxd
    // detach can be matched back to this session for failover.
    var usbUDID: String?
    // The Bonjour service name this session was started from or failed over
    // to. Kept because browse results routinely arrive without their TXT
    // record (no install id to match on) and the USB device is detached
    // after a failover — the name is then the only link between the session
    // and its service row.
    var wifiServiceName: String?

    // The live TCP path runs over a cable (Thunderbolt Bridge / Ethernet)
    // rather than WiFi — reported by the sender once connected.
    @Published var wired = false
    @Published var audioStreaming = false
    @Published var remoteAudioControlSupported = false
    @Published var remoteVolume: Double = 0.5
    @Published var remoteMuted: Bool = false
    @Published var remoteDisplayControlSupported = false
    @Published var remoteBrightness: Double = 0.7
    private var lastRemoteVolumeSend = Date.distantPast
    private var isDraggingVolume = false
    private var lastRemoteBrightnessSend = Date.distantPast
    private var isDraggingBrightness = false

    var transportLabel: String {
        let base = onUSB ? "USB" : wired ? "Cable" : "WiFi"
        return audioStreaming ? "\(base) · Audio" : base
    }

    func applyRemoteAudioControl(_ state: AudioControlState) {
        remoteAudioControlSupported = true
        guard !isDraggingVolume else { return }
        if abs(remoteVolume - state.volume) >= 0.005 {
            remoteVolume = state.volume
        }
        if remoteMuted != state.muted {
            remoteMuted = state.muted
        }
    }

    func setVolumeEditing(_ editing: Bool) {
        let wasEditing = isDraggingVolume
        isDraggingVolume = editing
        if wasEditing && !editing {
            lastRemoteVolumeSend = Date()
            sender.setRemoteAudio(volume: remoteVolume, muted: remoteMuted)
        }
    }

    func updateRemoteVolume(_ volume: Double) {
        let clamped = AudioControlState.clampVolume(volume)
        remoteVolume = clamped
        let shouldUnmute = remoteMuted && clamped > 0.001
        if shouldUnmute { remoteMuted = false }
        let now = Date()
        if shouldUnmute || now.timeIntervalSince(lastRemoteVolumeSend) >= 0.035 {
            lastRemoteVolumeSend = now
            sender.setRemoteAudio(volume: clamped, muted: shouldUnmute ? false : nil)
        }
    }

    func toggleRemoteMute() {
        remoteMuted.toggle()
        sender.setRemoteAudio(volume: nil, muted: remoteMuted)
    }

    func applyRemoteDisplayControl(_ state: DisplayControlState) {
        remoteDisplayControlSupported = true
        guard !isDraggingBrightness else { return }
        if abs(remoteBrightness - state.brightness) >= 0.008 {
            remoteBrightness = state.brightness
        }
    }

    func setBrightnessEditing(_ editing: Bool) {
        let wasEditing = isDraggingBrightness
        isDraggingBrightness = editing
        if wasEditing && !editing {
            lastRemoteBrightnessSend = Date()
            sender.setRemoteBrightness(remoteBrightness)
        }
    }

    func updateRemoteBrightness(_ brightness: Double) {
        let clamped = DisplayControlState.clampBrightness(brightness)
        remoteBrightness = clamped
        let now = Date()
        if now.timeIntervalSince(lastRemoteBrightnessSend) >= 0.04 {
            lastRemoteBrightnessSend = now
            sender.setRemoteBrightness(clamped)
        }
    }

    // The Display size control (extend only): the choice for this device
    // and what each choice gives on it, from the latest hello.
    private var lastHello: PhoneInfo?
    @Published private(set) var displaySize: DisplaySize = .default
    @Published private(set) var displaySizeOutcomes: [DisplaySizeOutcome] = []

    func helloArrived(_ info: PhoneInfo) {
        lastHello = info
        refreshDisplaySize()
    }

    func setDisplaySize(_ size: DisplaySize) {
        guard let info = lastHello else { return }
        sender.setDisplaySize(size, for: info)
        refreshDisplaySize()
    }

    /// Also called when the picker opens: the outcomes can change without a
    /// hello (an HEVC failure, a refused 2x mode).
    func refreshDisplaySize() {
        guard let info = lastHello else { return }
        displaySize = DisplaySizeStore.load(key: sender.displaySizeKey(for: info))
        let outcomes = sender.displaySizeOutcomes(for: info)
        if outcomes != displaySizeOutcomes { displaySizeOutcomes = outcomes }
    }

    init(id: String, target: ConnectionTarget, name: String, sender: MacSender) {
        self.id = id
        self.target = target
        self.name = name
        self.sender = sender
        if case .usb(let udid) = target {
            onUSB = true
            usbUDID = udid
        } else {
            onUSB = false
        }
    }
}

@MainActor
final class SenderController: ObservableObject {
    static let shared = SenderController()

    @Published var presentation = AppPresentation(
        rawValue: UserDefaults.standard.string(forKey: "presentation") ?? "") ?? .menuBar {
        didSet {
            UserDefaults.standard.set(presentation.rawValue, forKey: "presentation")
            NSApp.setActivationPolicy(presentation == .dock ? .regular : .accessory)
            // Never strand the user without UI: leaving menu-bar mode opens
            // the window immediately.
            if presentation != .menuBar { MainWindow.show() }
        }
    }

    @Published var sessions: [DeviceSession] = []
    @Published var discovered: [NWBrowser.Result] = []
    // Every cabled device: usbmuxd's iPhones and iPads plus Android devices
    // in accessory mode (udid `aoa:<serial>`). The connection policy treats
    // them alike.
    @Published var usbDevices: [UsbmuxDevice] = []
    private var usbmuxDevices: [UsbmuxDevice] = []
    private var accessoryDevices: [UsbmuxDevice] = []
    // `-host x.x.x.x` / `-port n` bypass usbmuxd with a manual TCP endpoint
    // (debugging escape hatch, e.g. an iproxy or SSH tunnel).
    @Published var host = UserDefaults.standard.string(forKey: "host") ?? "127.0.0.1"
    @Published var port = UserDefaults.standard.string(forKey: "port") ?? "9000"
    // `-mode mirror` / `-mode extend` launch argument also works.
    @Published var mode = CaptureMode(rawValue: UserDefaults.standard.string(forKey: "mode") ?? "") ?? .extend
    @Published var quality = StreamQuality(rawValue: UserDefaults.standard.string(forKey: "quality") ?? "") ?? .best {
        didSet { UserDefaults.standard.set(quality.rawValue, forKey: "quality") }
    }
    @Published var streamAudio: Bool = UserDefaults.standard.object(forKey: "streamAudio") == nil
        ? true : UserDefaults.standard.bool(forKey: "streamAudio") {
        didSet {
            UserDefaults.standard.set(streamAudio, forKey: "streamAudio")
            sessions.forEach { $0.sender.setStreamAudio(streamAudio) }
        }
    }
    @Published var muteLocalAudio: Bool = UserDefaults.standard.object(forKey: "muteLocalAudio") == nil
        ? true : UserDefaults.standard.bool(forKey: "muteLocalAudio") {
        didSet {
            UserDefaults.standard.set(muteLocalAudio, forKey: "muteLocalAudio")
            LocalAudioMuteController.shared.setMuteEnabled(muteLocalAudio)
        }
    }
    let screensaver = IdleScreensaverController()

    var running: Bool { !sessions.isEmpty }

    private var browser: NWBrowser?
    /// Local Network access is off for this app. macOS has no API to ask,
    /// but a browse it blocks waits with a policy-denied error.
    @Published private(set) var localNetworkDenied = false
    private var browserRestart: Task<Void, Never>?
    private var browserRestartDelay = Duration.seconds(2)
    private var lastLoggedBrowserState = ""
    private var lastLoggedReceivers: [String]?
    private var usbWatcher: UsbmuxDeviceWatcher?
    private var accessoryWatcher: AccessoryDeviceWatcher?

    // Connection policy — one session per physical device, and the cable
    // wins whenever it's available (lower, steadier latency than WiFi):
    //
    //  - USB devices connect on attach ("plug in and go") unless the user
    //    explicitly disconnected them once (usbDisabled).
    //  - Plugging the cable in while the device streams over WiFi migrates
    //    the live session onto USB; unplugging it fails over to WiFi when
    //    the device's service is visible — otherwise the session ends after
    //    the usual grace. Migrations swap only the socket (switchTransport):
    //    the virtual display survives, so no screen flash, no window
    //    reshuffle — the earlier no-switching policy existed because
    //    migration used to mean destroying and recreating the session.
    //  - WiFi devices the user connected before (wifiRemembered) reconnect
    //    in a short window at LAUNCH only — never mid-session.
    // `-autostart NO` disables all auto-connecting, including migrations.
    private var usbDisabled = Set(UserDefaults.standard.stringArray(forKey: "usbDisabled") ?? []) {
        didSet { UserDefaults.standard.set(Array(usbDisabled), forKey: "usbDisabled") }
    }
    private var wifiRemembered = Set(UserDefaults.standard.stringArray(forKey: "wifiRemembered") ?? []) {
        didSet { UserDefaults.standard.set(Array(wifiRemembered), forKey: "wifiRemembered") }
    }
    // Install id learned from each USB device's hello, persisted, so the
    // same hardware is recognized across transports even when the user
    // renamed the advertised service. @Published so the device list regroups
    // the moment an identity is learned.
    @Published private var installIDByUDID: [String: String] =
        UserDefaults.standard.dictionary(forKey: "installIDByUDID") as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(installIDByUDID, forKey: "installIDByUDID") }
    }
    private let autoConnectEnabled = UserDefaults.standard.object(forKey: "autostart") == nil
        || UserDefaults.standard.bool(forKey: "autostart")

    // Bonjour usually reports devices before usbmuxd does — WiFi reconnects
    // wait out this window so a cabled device is dialed over USB first. The
    // deadline closes the window for good: a remembered WiFi device that
    // appears later was brought near the Mac mid-session, which is a user
    // action to confirm, not auto-grab.
    private var wifiAutoConnectArmed = false
    private let wifiAutoConnectDeadline = Date().addingTimeInterval(12)
    // Services whose Bonjour record is currently seen over the direct
    // host-to-host cable. Plugging that cable in is a deliberate act, so a
    // record newly gaining such an interface connects like a cabled iPhone
    // does; plain WiFi discovery never grabs a (possibly shared) receiver
    // after the launch window. Transition-based, so a record that stays on
    // the cable connects once, not on every browse update.
    private var onDirectCable: Set<String> = []
    private var seenWiFiServices: Set<String> = []
    // Service names the user disconnected while cabled. The record can
    // vanish and return without a replug (the receiver's display sleeps and
    // wakes, it restarts), and a cable-only receiver's unplug looks the
    // same, so the opt-out simply holds until the user connects by hand.
    // In memory: a relaunched sender starts fresh.
    private var cableOptOut: Set<String> = []
    // Accessory-mode devices whose receiver app quit (`closing`). Dialing one
    // opens the app again, so the next wired-list change must not redial it:
    // the opt-out holds until the device is unplugged or the user connects it.
    // In memory, like cableOptOut.
    private var receiverClosedOnCable: Set<String> = []
    // Every service seen on the cable this run: a Disconnect counts as a
    // cable opt-out even while the record is briefly gone (receiver asleep).
    private var everOnCable: Set<String> = []

    init() {
        LocalAudioMuteController.shared.setMuteEnabled(muteLocalAudio)
        screensaver.hasActiveSessions = { [weak self] in
            !(self?.sessions.isEmpty ?? true)
        }
        screensaver.virtualDisplayIDs = { [weak self] in
            Set(self?.sessions.compactMap { $0.sender.currentVirtualDisplayID } ?? [])
        }
        screensaver.onBroadcastMode = { [weak self] mode in
            self?.sessions.forEach { $0.sender.setScreensaverMode(mode) }
        }
        startBrowsing()
        usbWatcher = UsbmuxDeviceWatcher { [weak self] devices in
            self?.usbmuxDevices = devices
            self?.wiredDevicesChanged()
        }
        accessoryWatcher = AccessoryDeviceWatcher { [weak self] devices in
            self?.accessoryDevices = devices
            self?.wiredDevicesChanged()
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            self.wifiAutoConnectArmed = true
            self.autoConnect()
        }
    }

    private func startBrowsing() {
        // TXT records carry the receiver's install id (new receivers).
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_opensidecar._tcp", domain: nil), using: .tcp)
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            DispatchQueue.main.async {
                guard let self, let browser, self.browser === browser else { return }
                self.browserStateChanged(state)
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.discovered = Array(results)
                self.logDiscoveredReceivers()
                self.wakeSessionsWhoseServiceAppeared()
                self.endSessionsWhoseServiceVanished()
                self.autoConnect()
                self.connectNewlyCabled()
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    /// A browse that fails or is blocked shows no devices and logged nothing
    /// (#463): say why, and start over after a failure, which is final.
    private func browserStateChanged(_ state: NWBrowser.State) {
        let line: String
        switch state {
        case .ready:
            localNetworkDenied = false
            browserRestartDelay = .seconds(2)
            line = "WiFi discovery: browsing for receivers"
        case .waiting(let error):
            localNetworkDenied = Self.isPolicyDenied(error)
            line = localNetworkDenied
                ? "WiFi discovery: blocked, Local Network access is off for this app"
                    + " (System Settings > Privacy & Security > Local Network)"
                : "WiFi discovery: waiting (\(error))"
        case .failed(let error):
            localNetworkDenied = Self.isPolicyDenied(error)
            let delay = browserRestartDelay
            browserRestartDelay = min(delay * 2, .seconds(60))
            browser?.cancel()
            browserRestart?.cancel()
            browserRestart = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard let self, !Task.isCancelled else { return }
                self.startBrowsing()
            }
            line = "WiFi discovery: failed (\(error)), restarting in \(delay.components.seconds)s"
        default:
            return
        }
        // A browser can flap between the same states; log only a change.
        guard line != lastLoggedBrowserState else { return }
        lastLoggedBrowserState = line
        Log.info(line)
    }

    private static func isPolicyDenied(_ error: NWError) -> Bool {
        if case .dns(let code) = error { return code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) }
        return false
    }

    /// Which receivers the browse sees, logged when the set changes, so a
    /// report with an empty device list shows whether anything answered.
    private func logDiscoveredReceivers() {
        let names = discovered.compactMap { serviceName(of: $0) }.sorted()
        guard names != lastLoggedReceivers else { return }
        lastLoggedReceivers = names
        Log.info(names.isEmpty
                 ? "WiFi discovery: no receivers found"
                 : "WiFi discovery: found \(names.joined(separator: ", "))")
    }

    // MARK: - Physical-device identity

    private func serviceName(of result: NWBrowser.Result) -> String? {
        if case .service(let name, _, _, _) = result.endpoint { return name }
        return nil
    }

    private func txtID(of result: NWBrowser.Result) -> String? {
        if case .bonjour(let txt) = result.metadata { return txt["id"] }
        return nil
    }

    /// Same hardware? Strong match: the service's install id equals the id
    /// this USB device announced in a (past or present) hello. Fallback for
    /// old receivers: lockdown device name equals the service name.
    private func sameDevice(_ result: NWBrowser.Result, _ device: UsbmuxDevice) -> Bool {
        if let id = txtID(of: result), installIDByUDID[device.udid] == id { return true }
        if let name = serviceName(of: result), let usbName = device.name,
           usbName == name { return true }
        return false
    }

    /// The session (over either transport) already serving this USB device.
    /// A failed session serves nothing — it must not block auto-connecting
    /// the same physical device over the other transport.
    private func activeSession(coveringUSB device: UsbmuxDevice) -> DeviceSession? {
        if let direct = session(for: "usb:\(device.udid)"), !direct.failed { return direct }
        return sessions.first { s in
            guard !s.failed, case .wifi(let result) = s.target else { return false }
            if let id = installIDByUDID[device.udid],
               s.deviceID == id || txtID(of: result) == id { return true }
            return serviceName(of: result) != nil && device.name == serviceName(of: result)
        }
    }

    /// The session (over either transport) already serving this WiFi service.
    /// Failed sessions are excluded for the same reason as above.
    private func activeSession(coveringWiFi result: NWBrowser.Result) -> DeviceSession? {
        if let name = serviceName(of: result), let direct = session(for: "wifi:\(name)"),
           !direct.failed {
            return direct
        }
        return sessions.first { s in
            guard !s.failed, case .usb(let udid) = s.target else { return false }
            if let id = txtID(of: result), s.deviceID == id { return true }
            if let udid, let device = usbDevices.first(where: { $0.udid == udid }),
               sameDevice(result, device) { return true }
            // Browse results routinely lack their TXT record and the USB
            // device is gone after a failover — the service name is then
            // the only remaining link to the session.
            let name = serviceName(of: result)
            return name != nil && (name == s.wifiServiceName || name == s.name)
        }
    }

    // MARK: - Connection policy

    private func autoConnect() {
        guard autoConnectEnabled else { return }
        dedupeSessions()
        // The -host/-port escape hatch is an explicit choice — dial it like
        // the wired devices (it joins them, not replaces them).
        if UserDefaults.standard.object(forKey: "host") != nil,
           !usbDisabled.contains("usb:first"), session(for: "usb:first") == nil {
            connect(to: .usb(udid: nil))
        }
        for device in usbDevices {
            // Not even a cable upgrade: the dial would reopen the app.
            guard !receiverClosedOnCable.contains(device.udid) else { continue }
            if let covering = activeSession(coveringUSB: device) {
                // usbDisabled gates auto-connecting a device, not the
                // transport of a session the user deliberately has running —
                // however it was started, the cable is better: take it.
                upgradeToUSB(covering, device: device)
            } else if !usbDisabled.contains("usb:\(device.udid)"), connectsOnAttach(device) {
                connect(to: .usb(udid: device.udid))
            }
        }
        guard wifiAutoConnectArmed, Date() < wifiAutoConnectDeadline else { return }
        for result in discovered {
            let target = ConnectionTarget.wifi(result)
            if wifiRemembered.contains(target.sessionID),
               activeSession(coveringWiFi: result) == nil,
               !cabled(result) {
                connect(to: target)
            }
        }
    }

    /// An attached, auto-connectable USB device is (about to be) dialed over
    /// the cable — its WiFi service must not be grabbed in the launch race.
    private func cabled(_ result: NWBrowser.Result) -> Bool {
        usbDevices.contains {
            sameDevice(result, $0) && !usbDisabled.contains("usb:\($0.udid)") && connectsOnAttach($0)
        }
    }

    /// Dialing an Android device in accessory mode switches its USB mode and
    /// opens the receiver app on it, so plugging in only connects a device
    /// that streamed over the cable before (its install id is known).
    /// Anything else is any Android phone plugged in to charge: the first
    /// connect is a click in the device list.
    private func connectsOnAttach(_ device: UsbmuxDevice) -> Bool {
        guard AOA.serial(fromUDID: device.udid) != nil else { return true }
        return !receiverClosedOnCable.contains(device.udid) && installIDByUDID[device.udid] != nil
    }

    /// A Mac receiver just appeared on the direct cable: connect to it unless
    /// a session already covers it (a live WiFi session moves onto the cable
    /// through the sender's own upgrade probe instead).
    private func connectNewlyCabled() {
        let nowOnCable = Set(discovered.compactMap { result in
            result.interfaces.contains(where: DirectCable.isDirectLink) ? serviceName(of: result) : nil
        })
        let plugged = nowOnCable.subtracting(onDirectCable)
        onDirectCable = nowOnCable
        everOnCable.formUnion(nowOnCable)
        guard autoConnectEnabled, !plugged.isEmpty else { return }
        for result in discovered {
            guard let name = serviceName(of: result), plugged.contains(name),
                  !cableOptOut.contains(name),
                  activeSession(coveringWiFi: result) == nil,
                  !alreadyServedOnCable(result),
                  // A USB-attached phone belongs to the usbmux path and its
                  // own opt-out, never this one.
                  !usbDevices.contains(where: { sameDevice(result, $0) }) else { continue }
            Log.info("\(name) appeared on the direct cable — connecting")
            connect(to: .wifi(result))
        }
    }

    /// A live session may already talk to this receiver under another
    /// service name (renamed while streaming). Match the install id when the
    /// browse result carries TXT; it often does not, so also treat any live
    /// session already on the cable as covering it: a second cabled Mac
    /// receiver at the same time is rare, and a click still connects it.
    private func alreadyServedOnCable(_ result: NWBrowser.Result) -> Bool {
        let id = txtID(of: result)
        return sessions.contains { s in
            guard !s.failed else { return false }
            if let id, s.deviceID == id { return true }
            return s.wired && s.deviceKind == "Mac"
        }
    }

    private func wiredDevicesChanged() {
        let devices = usbmuxDevices + accessoryDevices
        let detached = Set(usbDevices.map(\.udid)).subtracting(devices.map(\.udid))
        usbDevices = devices
        receiverClosedOnCable.subtract(detached)
        failover(detachedUDIDs: detached)
        autoConnect()
    }

    /// How to dial a cabled device: usbmuxd, or accessory mode for Android.
    private func wiredTransport(udid: String?, port: UInt16) -> SenderTransport {
        if let serial = udid.flatMap(AOA.serial(fromUDID:)) {
            return .accessory(serial: serial)
        }
        return .usb(udid: udid, port: port)
    }

    /// Cable plugged in while the device streams over WiFi: migrate the live
    /// session onto USB. No-op when the session is already cabled.
    private func upgradeToUSB(_ session: DeviceSession, device: UsbmuxDevice) {
        guard !session.onUSB, let portNum = UInt16(port) else { return }
        Log.info("cable attached for \(session.id) — migrating to USB")
        session.onUSB = true
        session.usbUDID = device.udid
        // The match may have been by name only — pin the strong identity so
        // future matching (and the next launch) recognizes the pair.
        if let id = session.deviceID { installIDByUDID[device.udid] = id }
        session.sender.switchTransport(to: wiredTransport(udid: device.udid, port: portNum))
    }

    /// Cable unplugged under a live session: fail over to the device's WiFi
    /// service if one is visible. Without one the session keeps its normal
    /// fate — retry over USB through the grace period, then end.
    private func failover(detachedUDIDs: Set<String>) {
        guard autoConnectEnabled, !detachedUDIDs.isEmpty else { return }
        for session in sessions where session.onUSB {
            guard let udid = session.usbUDID, detachedUDIDs.contains(udid),
                  let result = wifiService(for: session) else { continue }
            Log.info("cable detached for \(session.id) — failing over to WiFi")
            session.onUSB = false
            session.wifiServiceName = serviceName(of: result)
            session.sender.switchTransport(to: .tcp(result.endpoint))
        }
    }

    /// A receiver that previously announced `sleeping` reappeared on Bonjour:
    /// nudge its wake-waiting session to redial immediately instead of waiting
    /// for the current 5s `.preparing` deadline. Transition-based so back-to-back
    /// TXT updates don't cancel a fresh handshake that is already in flight.
    private func wakeSessionsWhoseServiceAppeared() {
        let nowSeen = Set(discovered.compactMap(serviceName(of:)))
        let appeared = nowSeen.subtracting(seenWiFiServices)
        seenWiFiServices = nowSeen
        guard !appeared.isEmpty else { return }
        for session in sessions where !session.onUSB {
            guard let result = wifiService(for: session),
                  let name = serviceName(of: result),
                  appeared.contains(name) else { continue }
            session.sender.peerServiceAppeared()
        }
    }

    /// A quit receiver app loses its Bonjour advertisement within ~1s, far
    /// faster than WiFi dial timeouts can notice (dials to a withdrawn
    /// service stall rather than getting refused). Report the withdrawal to
    /// each live WiFi session's sender; it only acts if its connection is
    /// already down too, which together proves the app is gone. Debounced
    /// 3s: an mDNS record can drop briefly during a WiFi roam — only a
    /// withdrawal that persists counts. One-shot, guarded re-check, so
    /// overlapping browse events at worst repeat an idempotent call.
    private func endSessionsWhoseServiceVanished() {
        for session in sessions where !session.onUSB {
            guard wifiService(for: session) == nil else { continue }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self, weak session] in
                guard let self, let session,
                      self.sessions.contains(where: { $0 === session }),
                      self.wifiService(for: session) == nil else { return }
                session.sender.peerServiceWithdrawn()
            }
        }
    }

    /// The discovered WiFi service belonging to this session's device.
    private func wifiService(for session: DeviceSession) -> NWBrowser.Result? {
        discovered.first { result in
            if let id = txtID(of: result), let deviceID = session.deviceID {
                return id == deviceID
            }
            let name = serviceName(of: result)
            return name != nil && (name == session.wifiServiceName || name == session.name)
        }
    }

    /// Safety net, not a feature: if identity was learned too late (old
    /// receiver, renamed service) and one physical device ended up with two
    /// sessions, the transports steal the receiver's single connection from
    /// each other forever. Keep the cable, drop the WiFi twin.
    private func dedupeSessions() {
        // Failed sessions hold no pipeline: a USB corpse must never win the
        // "keep the cable" rule against a working WiFi session.
        let usbSessionIDs = Set(sessions.compactMap { s -> String? in
            if case .usb = s.target, !s.failed { return s.deviceID }
            return nil
        })
        let cabledNames = Set(usbDevices.compactMap { device -> String? in
            guard let s = session(for: "usb:\(device.udid)"), !s.failed else { return nil }
            return device.name
        })
        for s in sessions {
            guard case .wifi(let result) = s.target else { continue }
            let duplicate = (s.deviceID.map { usbSessionIDs.contains($0) } ?? false)
                || (txtID(of: result).map { usbSessionIDs.contains($0) } ?? false)
                || (serviceName(of: result).map { cabledNames.contains($0) } ?? false)
            if duplicate {
                Log.info("two sessions for one device — keeping the cable, dropping \(s.id)")
                end(s)
            }
        }
    }

    /// Human-readable device name for a target (no transport suffix — the
    /// UI shows transports separately).
    func label(for target: ConnectionTarget) -> String {
        switch target {
        case .usb(let udid):
            if let device = usbDevices.first(where: { $0.udid == udid }), let name = device.name {
                return name
            }
            if udid == nil { return "Manual (\(host):\(port))" }
            return udid.flatMap(AOA.serial(fromUDID:)) == nil ? "iPhone / iPad" : "Android device"
        case .wifi(let result):
            return serviceName(of: result) ?? "WiFi device"
        }
    }

    func session(for id: String) -> DeviceSession? {
        sessions.first { $0.id == id }
    }

    /// Derive a stable, per-device display serial from the session identity.
    /// FNV-1a over the id string; macOS keys saved display arrangement on
    /// vendor/product/serial, so each device keeps its screen position.
    private static func displaySerial(for id: String) -> UInt32 {
        var hash: UInt32 = 2_166_136_261
        for byte in id.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
        return hash == 0 ? 1 : hash
    }

    // A display identity macOS saved hostile state for (see
    // MacSender.setupExtend) is abandoned permanently: the validated offset
    // from the device's base identity is persisted per session id and every
    // future session starts from it.
    private static func identityOffsetKey(for id: String) -> String { "displaySerialBump.\(id)" }
    private func identityOffset(for id: String) -> UInt32 {
        UInt32(clamping: UserDefaults.standard.integer(forKey: Self.identityOffsetKey(for: id)))
    }

    func connect(to target: ConnectionTarget, userInitiated: Bool = false,
                 awaitingWake: Bool = false) {
        let id = target.sessionID
        if let existing = session(for: id) {
            // A failed session holds no pipeline — replace the corpse
            // instead of letting it swallow the fresh attempt.
            guard existing.failed else { return }
            end(existing)
        }

        // Never create a second session for the same physical device — the
        // receiver holds one connection, so a twin would steal it. But an
        // explicit user click overrides: e.g. right after unplugging the
        // cable, the dying USB session sits in its 10s reconnect grace and
        // would otherwise swallow the tap on the WiFi row.
        let covering: DeviceSession?
        switch target {
        case .usb(let udid?):
            covering = usbDevices.first(where: { $0.udid == udid })
                .flatMap { activeSession(coveringUSB: $0) }
        case .wifi(let result):
            covering = activeSession(coveringWiFi: result)
        default:
            covering = nil
        }
        if let covering {
            guard userInitiated else { return }
            Log.info("user chose \(id) — taking over from \(covering.id)")
            end(covering)
        }

        // Connecting a device clears its "don't auto-connect" state.
        switch target {
        case .usb(let udid):
            usbDisabled.remove(id)
            if userInitiated, let udid { receiverClosedOnCable.remove(udid) }
        case .wifi(let result):
            wifiRemembered.insert(id)
            if userInitiated, let name = serviceName(of: result) { cableOptOut.remove(name) }
        }

        let transport: SenderTransport
        switch target {
        case .usb(let udid):
            guard let portNum = UInt16(port) else { return }
            if UserDefaults.standard.object(forKey: "host") != nil, udid == nil {
                // Manual override: dial a plain TCP endpoint instead of usbmuxd.
                transport = .tcp(.hostPort(host: NWEndpoint.Host(host),
                                           port: NWEndpoint.Port(rawValue: portNum)!))
            } else {
                transport = wiredTransport(udid: udid, port: portNum)
            }
        case .wifi(let result):
            transport = .tcp(result.endpoint)
        }

        let name = label(for: target)
        let sender = MacSender(transport: transport, name: name, mode: mode,
                               quality: quality, displaySerial: Self.displaySerial(for: id),
                               identityOffset: identityOffset(for: id),
                               awaitingWake: awaitingWake,
                               streamAudio: streamAudio)
        let session = DeviceSession(id: id, target: target, name: name, sender: sender)
        if case .wifi(let result) = target {
            session.wifiServiceName = serviceName(of: result)
        }
        sender.onStatus = { [weak session] text in
            // Retry loops re-announce the same status every second (e.g. the
            // asleep wait) — only a change is worth the UI churn and the log line.
            guard let session, session.status != text else { return }
            session.status = text
            Log.info("status[\(id)]: \(text)")
        }
        sender.onHello = { [weak self, weak session] info in
            guard let self, let session else { return }
            session.deviceID = info.id
            session.deviceKind = info.device
            session.helloArrived(info)
            let power = (info.power ?? []).compactMap(PowerAction.init(rawValue:))
            if power != session.powerActions {
                Log.info("session \(session.id) power actions: "
                    + (power.isEmpty ? "none" : power.map(\.rawValue).joined(separator: ",")))
                session.powerActions = power
            }
            if let audioControl = info.audioControlState {
                session.applyRemoteAudioControl(audioControl)
            } else {
                session.remoteAudioControlSupported = false
            }
            if let displayControl = info.displayControlState {
                session.applyRemoteDisplayControl(displayControl)
            } else {
                session.remoteDisplayControlSupported = false
            }
            if case .usb(let udid?) = session.target, let installID = info.id {
                self.installIDByUDID[udid] = installID
            }
            self.dedupeSessions()
            // The learned identity may reveal that this WiFi session's device
            // is cabled — take the upgrade opportunity right away.
            self.autoConnect()
        }
        sender.onStats = { [weak session] frames, _ in
            session?.framesSent = frames
        }
        sender.onDisconnected = { [weak self, weak session] in
            // Device unplugged / left the network and stayed gone: end this
            // session fully (virtual display + capture + indicator). No
            // transport fallback — reconnecting is the user's call.
            guard let self, let session,
                  self.sessions.contains(where: { $0 === session }) else { return }
            Log.info("device disconnected — session \(session.id) stopped")
            self.end(session)
        }
        sender.onPeerSleeping = { [weak self, weak session] in
            // The device locked. Unlike a plain disconnect this is a
            // known-temporary state announced by the receiver, so ending
            // the session (which frees the cursor from the now-invisible
            // display) is paired with a replacement session that dials
            // patiently until the device wakes and accepts again.
            guard let self, let session,
                  self.sessions.contains(where: { $0 === session }) else { return }
            let target = session.target
            Log.info("session \(session.id) asleep — display down, waiting for wake")
            self.end(session)
            self.connect(to: target, awaitingWake: true)
        }
        sender.onCaptureStoppedByUser = { [weak self, weak session] in
            // The user stopped the capture in the system UI — same intent as
            // the in-app Disconnect, so it also opts the device out of
            // auto-connect (or the next browse event would resurrect it).
            guard let self, let session,
                  self.sessions.contains(where: { $0 === session }) else { return }
            Log.info("session \(session.id) capture stopped via the system UI — honoring as disconnect")
            self.disconnect(session)
        }
        sender.onDisplayIdentityBumped = { [weak session] totalOffset in
            // The sender reports the validated absolute offset — store it
            // as-is. Adding would double-count when a rotation rebuild
            // re-discovers the same poisoned identity within one session.
            guard let session else { return }
            UserDefaults.standard.set(Int(totalOffset), forKey: Self.identityOffsetKey(for: session.id))
            Log.info("display identity for \(session.id) moved to offset \(totalOffset) — "
                + "macOS saved hostile state for the old one")
        }
        sender.onTransportPath = { [weak session] wired in
            session?.wired = wired
        }
        sender.onAudioStreaming = { [weak session] active in
            guard let session else { return }
            session.audioStreaming = active
            LocalAudioMuteController.shared.setSessionAudioActive(sessionID: session.id, active: active)
        }
        sender.onAudioControl = { [weak session] state in
            session?.applyRemoteAudioControl(state)
        }
        sender.onDisplayControl = { [weak session] state in
            session?.applyRemoteDisplayControl(state)
        }
        if let activeScreensaver = screensaver.activeMode {
            sender.setScreensaverMode(activeScreensaver)
        }
        sender.onPeerClosed = { [weak self, weak session] in
            // The receiver app quit — a deliberate goodbye, so no reconnect
            // waits around. Reopening the app is a fresh start handled by
            // the normal discovery/auto-connect paths.
            guard let self, let session,
                  self.sessions.contains(where: { $0 === session }) else { return }
            Log.info("session \(session.id) closed by the receiver — ending")
            if session.onUSB, let udid = session.usbUDID, AOA.serial(fromUDID: udid) != nil {
                self.receiverClosedOnCable.insert(udid)
            }
            self.end(session)
        }
        sessions.append(session)
        Task {
            do {
                try await sender.start()
            } catch is CancellationError {
                // stopped by the user while waiting — nothing to report
            } catch {
                Log.info("sender failed to start: \(error)")
                session.status = "Failed: \(error.localizedDescription)"
                // Free the half-built pipeline: a leaked virtual display
                // would keep holding this device's serial, and a parked
                // live-looking session would swallow every future connect.
                session.failed = true
                sender.stop()
            }
        }
    }

    /// User-initiated disconnect: also opt the device out of auto-connect.
    func disconnect(_ session: DeviceSession) {
        switch session.target {
        case .usb: usbDisabled.insert(session.id)
        case .wifi:
            wifiRemembered.remove(session.id)
            if let name = session.wifiServiceName, everOnCable.contains(name) {
                cableOptOut.insert(name)
            }
        }
        // A migrated session is also reachable the other way — opt that side
        // out too, or auto-connect resurrects the device moments later.
        if session.onUSB, let udid = session.usbUDID { usbDisabled.insert("usb:\(udid)") }
        if let name = session.wifiServiceName { wifiRemembered.remove("wifi:\(name)") }
        end(session)
    }

    func disconnectAll() {
        sessions.forEach { disconnect($0) }
    }

    /// Restart a session that failed to start (its pipeline is already
    /// freed): tear the corpse out and dial the same target fresh. The
    /// socket-only Reconnect can't help there — nothing was ever built.
    func retry(_ session: DeviceSession) {
        let target = session.target
        end(session)
        connect(to: target, userInitiated: true)
    }

    private func end(_ session: DeviceSession) {
        session.sender.stop()
        // Match by object identity, not session.id: a stale callback from a
        // retiring session (e.g. direct-cable disconnect racing onPeerSleeping)
        // must never remove the replacement session that shares the same id.
        guard let index = sessions.firstIndex(where: { $0 === session }) else { return }
        sessions.remove(at: index)
        if !sessions.contains(where: { $0.id == session.id }) {
            LocalAudioMuteController.shared.removeSession(sessionID: session.id)
        }
    }

    /// Mode/quality apply per-pipeline at construction — rebuild every session.
    func restartAll() {
        guard running else { return }
        let targets = sessions.map(\.target)
        sessions.forEach {
            LocalAudioMuteController.shared.removeSession(sessionID: $0.id)
            $0.sender.stop()
        }
        sessions.removeAll()
        targets.forEach { connect(to: $0) }
        autoConnect()   // a rebuilt WiFi session may deserve its cable back
    }

    // MARK: - Device list (one row per physical device)

    struct DeviceEntry: Identifiable {
        let id: String
        let name: String
        let usbTarget: ConnectionTarget?
        let wifiTarget: ConnectionTarget?

        var transportLabel: String {
            switch (usbTarget != nil, wifiTarget != nil) {
            case (true, true): return "USB · WiFi"
            case (true, false): return "USB"
            case (false, true): return "WiFi"
            default: return ""
            }
        }
        /// Lowest latency first.
        var preferredTarget: ConnectionTarget? { usbTarget ?? wifiTarget }
    }

    var deviceEntries: [DeviceEntry] {
        var entries: [DeviceEntry] = []
        var mergedServices = Set<String>()
        var coveredSessionIDs = Set<String>()

        for device in usbDevices {
            // A discovered WiFi service for the same hardware folds into
            // this row instead of appearing as a second device.
            let twin = discovered.first { sameDevice($0, device) }
            if let twin, let name = serviceName(of: twin) { mergedServices.insert(name) }
            let usbTarget = ConnectionTarget.usb(udid: device.udid)
            coveredSessionIDs.insert(usbTarget.sessionID)
            if let twin { coveredSessionIDs.insert(ConnectionTarget.wifi(twin).sessionID) }
            // A WiFi-identity session migrated onto this cable serves the
            // device even when its service is no longer advertised.
            if let covering = activeSession(coveringUSB: device) {
                coveredSessionIDs.insert(covering.id)
            }
            entries.append(DeviceEntry(
                id: "device:\(device.udid)",
                name: device.name
                    ?? twin.flatMap(serviceName)
                    ?? session(for: usbTarget.sessionID)?.deviceKind
                    ?? label(for: usbTarget),
                usbTarget: usbTarget,
                wifiTarget: twin.map { .wifi($0) }))
        }
        if UserDefaults.standard.object(forKey: "host") != nil {
            let target = ConnectionTarget.usb(udid: nil)
            coveredSessionIDs.insert(target.sessionID)
            entries.append(DeviceEntry(id: target.sessionID, name: label(for: target),
                                       usbTarget: target, wifiTarget: nil))
        }
        for result in discovered {
            guard let name = serviceName(of: result), !mergedServices.contains(name)
            else { continue }
            let target = ConnectionTarget.wifi(result)
            coveredSessionIDs.insert(target.sessionID)
            // A USB-identity session that failed over to WiFi serves this
            // service — claim it, or it would dangle as a second row and
            // this one would offer a Connect that steals the receiver.
            if let covering = activeSession(coveringWiFi: result) {
                coveredSessionIDs.insert(covering.id)
            }
            entries.append(DeviceEntry(id: "service:\(name)", name: name,
                                       usbTarget: nil, wifiTarget: target))
        }
        // Sessions whose device vanished from discovery (e.g. Bonjour record
        // gone while the stream is still alive) keep a row to disconnect.
        for session in sessions where !coveredSessionIDs.contains(session.id) {
            entries.append(DeviceEntry(id: session.id, name: session.name,
                                       usbTarget: nil, wifiTarget: nil))
        }
        return entries
    }

    func session(for entry: DeviceEntry) -> DeviceSession? {
        if let target = entry.usbTarget {
            if let s = session(for: target.sessionID) { return s }
            if case .usb(let udid?) = target,
               let device = usbDevices.first(where: { $0.udid == udid }),
               let s = activeSession(coveringUSB: device) { return s }
        }
        if let target = entry.wifiTarget {
            if let s = session(for: target.sessionID) { return s }
            // Transport-migrated sessions keep their original identity — a
            // USB-identity session failed over to WiFi still owns this row.
            if case .wifi(let result) = target,
               let s = activeSession(coveringWiFi: result) { return s }
        }
        return session(for: entry.id)   // dangling-session rows
    }
}

/// Polls the permission states the app depends on so the UI can surface
/// exactly what's missing instead of failing silently.
@MainActor
final class PermissionMonitor: ObservableObject {
    @Published var screenRecording = false
    @Published var accessibility = false
    private var timer: Timer?

    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            Task { @MainActor in self.refresh() }
        }
    }

    func refresh() {
        screenRecording = CGPreflightScreenCaptureAccess()
        accessibility = AXIsProcessTrusted()
    }

    /// Fire the system permission dialog on demand. macOS only shows each
    /// dialog once per reset — after that the call just (re)registers the
    /// app in System Settings, so the row exists to toggle manually.
    func requestScreenRecording() {
        CGRequestScreenCaptureAccess()
        refresh()
    }

    func requestAccessibility() {
        _ = InputInjector.ensureAccessibilityPermission()
        refresh()
    }

    static func openPrivacyPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct ContentView: View {
    @ObservedObject var controller: SenderController
    @ObservedObject private var i18n = AppLocalization.shared
    @ObservedObject private var tb = ThunderboltBridgeController.shared
    @StateObject private var permissions = PermissionMonitor()
    @State private var showPermissionsDetail = false

    private var allPermissionsReady: Bool {
        permissions.screenRecording && permissions.accessibility && !controller.localNetworkDenied
    }

    var body: some View {
        VStack(spacing: 0) {
            // Hero Header
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 44, height: 44)
                    .shadow(color: DuoTheme.accentStart.opacity(0.22), radius: 6, x: 0, y: 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text("MacDuo")
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                    Text(i18n.t("将闲置 Mac、iPad、iPhone 变成扩展副屏",
                                "Turn spare Macs, iPads & iPhones into displays"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                DuoLanguagePill()
                if controller.running {
                    Button(i18n.t("全部断开", "Stop All")) { controller.disconnectAll() }
                        .buttonStyle(DuoButtonStyle(.destructive, compact: true))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)

            DuoDivider()

            // Modern Card Scroll Canvas
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
                    // 1. Devices
                    DuoSectionTitle(i18n.t("可用设备", "Devices"), systemImage: "display.2")
                    DuoCard(padding: 12) {
                        if controller.deviceEntries.isEmpty {
                            HStack(spacing: 10) {
                                Image(systemName: "dot.radiowaves.left.and.right")
                                    .font(.system(size: 18))
                                    .foregroundStyle(DuoTheme.horizontalBrandGradient)
                                Text(i18n.t("暂未发现设备 — 请用数据线连接，或在同一 Wi-Fi 下打开副屏端 MacDuo。",
                                            "No devices found — plug in via cable, or open MacDuo on a device on the same Wi-Fi."))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.vertical, 4)
                        } else {
                            ForEach(Array(controller.deviceEntries.enumerated()), id: \.element.id) { idx, entry in
                                if idx > 0 { DuoDivider() }
                                if let session = controller.session(for: entry) {
                                    SessionRow(title: entry.name, session: session, controller: controller)
                                } else {
                                    HStack(spacing: 10) {
                                        Circle()
                                            .fill(Color.secondary.opacity(0.35))
                                            .frame(width: 8, height: 8)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(entry.name)
                                                .font(.system(size: 13, weight: .semibold))
                                            Text(i18n.localizedTransport(entry.transportLabel))
                                                .font(.system(size: 11))
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if let target = entry.preferredTarget {
                                            Button(i18n.t("连接", "Connect")) {
                                                controller.connect(to: target, userInitiated: true)
                                            }
                                            .buttonStyle(DuoButtonStyle(.primary, compact: true))
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // 2. Display & Quality
                    DuoSectionTitle(i18n.t("显示与画质", "Display & Quality"), systemImage: "sparkles")
                    DuoCard {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(i18n.t("显示模式", "Display Mode"))
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                            DuoSegmentedPicker(
                                selection: $controller.mode,
                                options: [
                                    .init(.extend, title: i18n.t("扩展屏幕", "Extend"), icon: "rectangle.split.2x1"),
                                    .init(.mirror, title: i18n.t("镜像同步", "Mirror"), icon: "rectangle.on.rectangle"),
                                ]
                            )
                            .onChange(of: controller.mode) { controller.restartAll() }
                        }

                        DuoDivider()

                        VStack(alignment: .leading, spacing: 6) {
                            Text(i18n.t("画质档位", "Quality"))
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                            DuoSegmentedPicker(
                                selection: $controller.quality,
                                options: StreamQuality.allCases.map { q in
                                    .init(q, title: q.label)
                                }
                            )
                            .onChange(of: controller.quality) { controller.restartAll() }
                            Text(controller.quality.explanation)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        DuoDivider()

                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(i18n.t("显示器排布", "Display Arrangement"))
                                    .font(.system(size: 12.5, weight: .medium))
                                Text(i18n.t("在系统设置中调整主副屏位置", "Position screens in System Settings"))
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
                                    NSWorkspace.shared.open(url)
                                }
                            } label: {
                                Label(i18n.t("排列显示器", "Arrange"), systemImage: "macwindow.on.rectangle")
                            }
                            .buttonStyle(DuoButtonStyle(.secondary, compact: true))
                        }
                    }

                    // 3. Audio & Thunderbolt
                    DuoSectionTitle(i18n.t("音频与雷电加速", "Audio & Thunderbolt"), systemImage: "bolt.horizontal")
                    DuoCard {
                        DuoToggleRow(
                            i18n.t("传输系统音频", "Stream System Audio"),
                            subtitle: i18n.t("通过副屏 Mac 扬声器播放主电脑声音",
                                             "Play system sound through MacDuo Receiver"),
                            isOn: $controller.streamAudio
                        )
                        if controller.streamAudio {
                            DuoToggleRow(
                                i18n.t("传输时静音本机", "Mute This Mac While Streaming"),
                                isOn: $controller.muteLocalAudio
                            )
                            .padding(.leading, 8)
                        }
                        if tb.status != .unavailable {
                            DuoDivider()
                            ThunderboltBridgeRow()
                        }
                    }

                    // 4. Preferences & Screensaver
                    DuoSectionTitle(i18n.t("偏好设置", "Preferences"), systemImage: "slider.horizontal.3")
                    DuoCard {
                        ScreensaverSettingsView(screensaver: controller.screensaver)
                        DuoDivider()
                        VStack(alignment: .leading, spacing: 6) {
                            Text(i18n.t("应用图标位置", "App Visibility"))
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                            DuoSegmentedPicker(
                                selection: $controller.presentation,
                                options: AppPresentation.allCases.map { p in
                                    .init(p, title: p.label)
                                }
                            )
                            if controller.presentation == .background {
                                Text(i18n.t("隐藏菜单栏与程序坞图标，副屏保持运行。从聚焦搜索重新打开 MacDuo 可呼出窗口。",
                                            "Hidden from menu bar and Dock while streaming. Open MacDuo from Spotlight to show this window."))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }

                    // 5. Permissions (compact when all granted)
                    DuoSectionTitle(i18n.t("系统权限", "Permissions"), systemImage: "lock.shield")
                    DuoCard(padding: 12) {
                        if allPermissionsReady && !showPermissionsDetail {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.seal.fill")
                                    .foregroundStyle(.green)
                                Text(i18n.t("录屏、辅助功能与本地网络权限已就绪",
                                            "Screen Recording, Accessibility & Local Network ready"))
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button(i18n.t("详情", "Details")) {
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        showPermissionsDetail = true
                                    }
                                }
                                .buttonStyle(DuoButtonStyle(.ghost, compact: true))
                            }
                        } else {
                            permissionRow(
                                i18n.t("录屏与系统录音", "Screen Recording"),
                                granted: permissions.screenRecording,
                                help: i18n.t("用于采集扩展屏幕画面。", "Required to capture the display."),
                                anchor: "Privacy_ScreenCapture",
                                request: { permissions.requestScreenRecording() }
                            )
                            DuoDivider()
                            permissionRow(
                                i18n.t("辅助功能", "Accessibility"),
                                granted: permissions.accessibility,
                                help: i18n.t("用于响应来自副屏设备的触控与滚动操作。", "Required for touch input from the device."),
                                anchor: "Privacy_Accessibility",
                                request: { permissions.requestAccessibility() }
                            )
                            DuoDivider()
                            permissionRow(
                                i18n.t("本地网络", "Local Network"),
                                granted: !controller.discovered.isEmpty,
                                uncertain: controller.discovered.isEmpty && !controller.localNetworkDenied,
                                help: controller.localNetworkDenied
                                    ? i18n.t("本机未允许 MacDuo 访问本地网络，Wi-Fi 模式将无法发现设备。",
                                             "Local Network is off for MacDuo — Wi-Fi discovery is blocked.")
                                    : i18n.t("Wi-Fi 自动发现需要此权限；请确保两端均已开启。",
                                             "Needed for Wi-Fi discovery on both devices."),
                                anchor: "Privacy_LocalNetwork"
                            )
                            if allPermissionsReady {
                                HStack {
                                    Spacer()
                                    Button(i18n.t("收起", "Hide")) {
                                        withAnimation(.easeInOut(duration: 0.18)) {
                                            showPermissionsDetail = false
                                        }
                                    }
                                    .buttonStyle(DuoButtonStyle(.ghost, compact: true))
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }

            DuoDivider()

            // Clean Footer Status Bar (no software update clutter)
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(controller.running ? Color.green : Color.secondary.opacity(0.45))
                        .frame(width: 8, height: 8)
                        .shadow(color: controller.running ? Color.green.opacity(0.55) : .clear, radius: 4)
                    Text(controller.running
                         ? i18n.t("已连接 \(controller.sessions.count) 台设备",
                                  "\(controller.sessions.count) connected")
                         : i18n.t("空闲待机", "Idle"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    controller.screensaver.startScreensaverNow()
                } label: {
                    Image(systemName: "moon.stars.fill")
                }
                .buttonStyle(DuoIconButtonStyle(size: 26))
                .help(i18n.t("立即启动低功耗屏保", "Start low-power screensaver"))

                Button(i18n.t("日志", "Logs")) { Log.revealInFinder() }
                    .buttonStyle(DuoButtonStyle(.secondary, compact: true))
                    .help(i18n.t("在访达中显示日志文件", "Reveal logs in Finder"))

                Button(i18n.t("退出", "Quit")) { NSApp.terminate(nil) }
                    .buttonStyle(DuoButtonStyle(.secondary, compact: true))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .frame(width: 424, height: 610)
        .background(DuoTheme.windowBackground)
    }

    @ViewBuilder
    private func permissionRow(_ title: String, granted: Bool, uncertain: Bool = false,
                               help: String, anchor: String,
                               request: (() -> Void)? = nil) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: uncertain ? "questionmark.circle.fill"
                            : granted ? "checkmark.circle.fill" : "xmark.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(uncertain ? .orange : granted ? .green : .red)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                if uncertain || !granted {
                    Text(help)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            if uncertain || !granted {
                if let request {
                    Button(i18n.t("授权", "Grant")) { request() }
                        .buttonStyle(DuoButtonStyle(.primary, compact: true))
                }
                Button(i18n.t("设置", "Settings")) {
                    PermissionMonitor.openPrivacyPane(anchor)
                }
                .buttonStyle(DuoButtonStyle(.secondary, compact: true))
            }
        }
    }
}

/// One connected device: live status, transport pill, modern Control Center sliders.
@MainActor
struct SessionRow: View {
    let title: String
    @ObservedObject var session: DeviceSession
    @ObservedObject private var i18n = AppLocalization.shared
    let controller: SenderController
    @State private var confirmingShutdown = false
    @State private var choosingDisplaySize = false

    private var statusColor: Color {
        if session.status.hasPrefix("Extending") || session.status.hasPrefix("Mirroring")
            || session.status.hasPrefix("Connected") {
            return .green
        }
        if session.status.hasPrefix("Failed") || session.status.contains("stopped") {
            return .red
        }
        return .orange
    }

    private var isWired: Bool {
        session.transportLabel == "Cable" || session.transportLabel == "USB"
    }

    private var volumeIconName: String {
        if session.remoteMuted || session.remoteVolume <= 0.001 {
            return "speaker.slash.fill"
        }
        if session.remoteVolume < 0.34 { return "speaker.wave.1.fill" }
        if session.remoteVolume < 0.67 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 9) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 9, height: 9)
                    .shadow(color: statusColor.opacity(0.55), radius: 4)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.system(size: 13.5, weight: .semibold))
                        DuoBadge(
                            i18n.localizedTransport(session.transportLabel),
                            icon: isWired ? "bolt.fill" : "wifi",
                            color: isWired ? DuoTheme.accentStart : .secondary
                        )
                    }
                    Text(i18n.localizedStatus(session.status))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 4)
                if session.failed {
                    Button(i18n.t("重试", "Retry")) { controller.retry(session) }
                        .buttonStyle(DuoButtonStyle(.primary, compact: true))
                }
                if session.powerActions.contains(.shutdown) {
                    Button {
                        confirmingShutdown = true
                    } label: {
                        Image(systemName: "power")
                    }
                    .buttonStyle(DuoIconButtonStyle(size: 26))
                    .help(i18n.t("关闭 \(title)", "Shut down \(title)"))
                    .confirmationDialog(i18n.t("立即关闭 \(title)？", "Shut down \(title) now?"),
                                        isPresented: $confirmingShutdown) {
                        Button(i18n.t("关机", "Shut Down"), role: .destructive) { session.sender.requestPower(.shutdown) }
                    } message: {
                        Text(i18n.t("对方电脑上若有未保存的应用，仍可取消本次关机。",
                                    "Apps on it with unsaved changes can still stop the shutdown."))
                    }
                }
                if !session.displaySizeOutcomes.isEmpty {
                    Button {
                        choosingDisplaySize = true
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                    }
                    .buttonStyle(DuoIconButtonStyle(size: 26))
                    .help(i18n.t("调节 \(title) 的显示缩放", "Display size of \(title)"))
                    .popover(isPresented: $choosingDisplaySize, arrowEdge: .bottom) {
                        DisplaySizePicker(session: session)
                    }
                }
                Button(i18n.t("断开", "Disconnect")) { controller.disconnect(session) }
                    .buttonStyle(DuoButtonStyle(.destructive, compact: true))
            }

            if session.remoteAudioControlSupported || session.remoteDisplayControlSupported {
                VStack(spacing: 8) {
                    if session.remoteAudioControlSupported {
                        HStack(spacing: 10) {
                            Button {
                                session.toggleRemoteMute()
                            } label: {
                                Image(systemName: volumeIconName)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(session.remoteMuted ? .secondary : DuoTheme.accentStart)
                                    .frame(width: 18)
                            }
                            .buttonStyle(.plain)
                            .help(session.remoteMuted
                                  ? i18n.t("取消静音 \(title)", "Unmute \(title)")
                                  : i18n.t("静音 \(title)", "Mute \(title)"))

                            DuoSlider(
                                value: Binding(
                                    get: { session.remoteMuted ? 0 : session.remoteVolume },
                                    set: { session.updateRemoteVolume($0) }),
                                onEditingChanged: { editing in
                                    session.setVolumeEditing(editing)
                                }
                            )
                            .help(i18n.t("\(title) 的系统音量", "System volume on \(title)"))

                            Text("\(Int((session.remoteMuted ? 0 : session.remoteVolume * 100).rounded()))%")
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 34, alignment: .trailing)
                        }
                    }

                    if session.remoteDisplayControlSupported {
                        HStack(spacing: 10) {
                            Image(systemName: session.remoteBrightness < 0.5 ? "sun.min.fill" : "sun.max.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(DuoTheme.accentEnd)
                                .frame(width: 18)

                            DuoSlider(
                                value: Binding(
                                    get: { session.remoteBrightness },
                                    set: { session.updateRemoteBrightness($0) }),
                                onEditingChanged: { editing in
                                    session.setBrightnessEditing(editing)
                                }
                            )
                            .help(i18n.t("\(title) 的屏幕亮度", "Screen brightness on \(title)"))

                            Text("\(Int((session.remoteBrightness * 100).rounded()))%")
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 34, alignment: .trailing)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(DuoTheme.subtleFill)
                )
            }
        }
    }
}

@MainActor
private struct ScreensaverSettingsView: View {
    @ObservedObject var screensaver: IdleScreensaverController
    @ObservedObject private var i18n = AppLocalization.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            DuoToggleRow(
                i18n.t("空闲低功耗屏保", "Idle Screensaver"),
                subtitle: i18n.t("暗色悬浮时钟省电且保持后台运行，任意键鼠唤醒",
                                 "Dark floating clock keeps tasks awake; any input wakes"),
                isOn: $screensaver.enabled
            )
            HStack(spacing: 8) {
                if screensaver.enabled {
                    Menu {
                        ForEach(IdleScreensaverController.idleMinuteOptions, id: \.self) { mins in
                            Button {
                                screensaver.idleMinutes = mins
                            } label: {
                                if screensaver.idleMinutes == mins {
                                    Label(i18n.t("\(mins) 分钟后启动", "After \(mins) min"), systemImage: "checkmark")
                                } else {
                                    Text(i18n.t("\(mins) 分钟后启动", "After \(mins) min"))
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "clock")
                                .font(.system(size: 10.5))
                            Text(i18n.t("\(screensaver.idleMinutes) 分钟", "\(screensaver.idleMinutes) min"))
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4.5)
                        .background(Capsule().fill(DuoTheme.subtleFill))
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
                Button {
                    screensaver.startScreensaverNow()
                } label: {
                    Label(i18n.t("立即启动屏保", "Start Now"), systemImage: "moon.stars.fill")
                }
                .buttonStyle(DuoButtonStyle(.secondary, compact: true))
                Spacer()
            }
        }
    }
}

/// The per-device desktop size, macOS Displays style: each choice with the
/// exact desktop it gives underneath, and the stream when it is not 1:1.
@MainActor
struct DisplaySizePicker: View {
    @ObservedObject var session: DeviceSession
    @ObservedObject private var i18n = AppLocalization.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(i18n.t("显示缩放", "Display Size"))
                .font(.system(size: 13, weight: .semibold))
                .padding(.bottom, 2)
            ForEach(session.displaySizeOutcomes, id: \.choice) { outcome in
                let selected = session.displaySize == outcome.choice
                Button {
                    session.setDisplaySize(outcome.choice)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selected ? DuoTheme.accentStart : .secondary.opacity(0.5))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(outcome.choice.title)
                                .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                                .foregroundStyle(.primary)
                            Text(caption(for: outcome))
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(selected ? DuoTheme.accentStart.opacity(0.11) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .frame(minWidth: 230)
        .onAppear { session.refreshDisplaySize() }
    }

    private func caption(for outcome: DisplaySizeOutcome) -> String {
        let sameAsDefault = outcome.choice != .default
            && outcome.desktop == session.displaySizeOutcomes.first(where: { $0.choice == .default })?.desktop
        return outcome.caption + (sameAsDefault ? i18n.t("（与默认相同）", " (same as Default)") : "")
    }
}

