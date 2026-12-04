// Idle auto-screensaver controller for the Mac sender.
//
// Lifecycle:
// 1. After `idleMinutes` of global keyboard/mouse inactivity (default 5 min,
//    configurable) OR when the user triggers "Start Screensaver", receivers
//    switch to the pure-black drifting clock screensaver while
//    `.idleSystemSleepDisabled` keeps background tasks running uninterrupted.
// 2. Any keyboard or mouse input immediately exits the screensaver and resumes
//    the live desktop.
// 3. If the user locks macOS natively (Control+Command+Q), receivers switch to
//    the dark locked overlay until macOS unlocks.

import AppKit
import CoreGraphics
import Foundation
import SwiftUI

/// Pure, deterministic state machine for idle screensaver and native OS lock sync.
struct ScreensaverStateMachine: Equatable {
    enum Action: Equatable {
        case broadcastMode(ScreensaverMode?)
        case setLocalScreensaverVisible(Bool)
        case setSystemSleepDisabled(Bool)
    }

    var enabled: Bool = true
    var idleMinutes: Int = 5
    var wakeGraceSeconds: TimeInterval = 1.0

    private(set) var mode: ScreensaverMode?
    private(set) var systemLocked: Bool = false
    private(set) var sleepDisabled: Bool = false
    private var ignoreWakeInputUntil: Date?

    init(enabled: Bool = true,
         idleMinutes: Int = 5,
         wakeGraceSeconds: TimeInterval = 1.0) {
        self.enabled = enabled
        self.idleMinutes = idleMinutes
        self.wakeGraceSeconds = wakeGraceSeconds
    }

    mutating func tick(now: Date,
                       idleSeconds: TimeInterval,
                       hasSessions: Bool,
                       systemLockedNow: Bool) -> [Action] {
        if !systemLockedNow && systemLocked {
            return handleSystemUnlocked()
        }

        if mode == nil,
           enabled,
           hasSessions,
           !systemLocked,
           idleMinutes > 0,
           idleSeconds >= Double(idleMinutes * 60) {
            mode = .animate
            ignoreWakeInputUntil = now.addingTimeInterval(0.5)
            var actions: [Action] = []
            actions.append(contentsOf: setSleepDisabled(true))
            actions.append(.setLocalScreensaverVisible(true))
            actions.append(.broadcastMode(.animate))
            return actions
        }

        return []
    }

    mutating func startScreensaverNow(now: Date) -> [Action] {
        guard !systemLocked, mode != .locked else { return [] }
        var actions: [Action] = []
        let wasAnimate = (mode == .animate)
        mode = .animate
        ignoreWakeInputUntil = now.addingTimeInterval(wakeGraceSeconds)
        actions.append(contentsOf: setSleepDisabled(true))
        if !wasAnimate {
            actions.append(.setLocalScreensaverVisible(true))
            actions.append(.broadcastMode(.animate))
        }
        return actions
    }

    mutating func userInputDetected(now: Date) -> [Action] {
        guard mode == .animate else { return [] }
        if let until = ignoreWakeInputUntil, now < until {
            return []
        }
        ignoreWakeInputUntil = nil
        mode = nil
        var actions: [Action] = [.setLocalScreensaverVisible(false)]
        actions.append(contentsOf: setSleepDisabled(false))
        actions.append(.broadcastMode(nil))
        return actions
    }

    mutating func handleSystemLocked(hasSessions: Bool) -> [Action] {
        systemLocked = true
        ignoreWakeInputUntil = nil
        var actions: [Action] = []
        let wasAnimate = (mode == .animate)
        if wasAnimate {
            actions.append(.setLocalScreensaverVisible(false))
        }
        if mode != .locked {
            mode = .locked
            if hasSessions || wasAnimate {
                actions.append(contentsOf: setSleepDisabled(true))
            }
            actions.append(.broadcastMode(.locked))
        }
        return actions
    }

    mutating func handleSystemUnlocked() -> [Action] {
        systemLocked = false
        ignoreWakeInputUntil = nil
        var actions: [Action] = []
        if mode == .animate {
            actions.append(.setLocalScreensaverVisible(false))
        }
        let hadMode = (mode != nil)
        mode = nil
        actions.append(contentsOf: setSleepDisabled(false))
        if hadMode {
            actions.append(.broadcastMode(nil))
        }
        return actions
    }

    private mutating func setSleepDisabled(_ disabled: Bool) -> [Action] {
        guard sleepDisabled != disabled else { return [] }
        sleepDisabled = disabled
        return [.setSystemSleepDisabled(disabled)]
    }
}

@MainActor
final class IdleScreensaverController: ObservableObject {
    static let idleMinuteOptions: [Int] = [1, 3, 5, 10, 15, 30]
    private static let anyInputEventType = CGEventType(rawValue: ~0)!

    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "idleScreensaverEnabled")
            machine.enabled = enabled
        }
    }

    @Published var idleMinutes: Int {
        didSet {
            UserDefaults.standard.set(idleMinutes, forKey: "idleScreensaverMinutes")
            machine.idleMinutes = idleMinutes
        }
    }

    @Published private(set) var activeMode: ScreensaverMode?

    /// Provides whether at least one receiver session is currently connected.
    var hasActiveSessions: () -> Bool = { false }
    /// Virtual display IDs owned by OpenDisplay (excluded from local overlay
    /// windows because receivers render their own screensaver locally).
    var virtualDisplayIDs: () -> Set<CGDirectDisplayID> = { [] }
    /// Broadcasts screensaver mode changes to all connected receivers.
    var onBroadcastMode: ((ScreensaverMode?) -> Void)?

    private var machine: ScreensaverStateMachine
    private var pollTimer: Timer?
    private var wakePollTimer: Timer?
    private var lockDebounceWork: DispatchWorkItem?
    private var sleepActivity: NSObjectProtocol?
    private var overlayWindows: [ScreensaverOverlayWindow] = []
    private var localEventMonitor: Any?
    private var initialMouseLocation: NSPoint?
    private var cursorHiddenByUs = false
    private var lockObservers: [NSObjectProtocol] = []
    private var terminationObserver: NSObjectProtocol?

    init() {
        let savedEnabled = UserDefaults.standard.object(forKey: "idleScreensaverEnabled") == nil
            ? true : UserDefaults.standard.bool(forKey: "idleScreensaverEnabled")
        let savedMinutesRaw = UserDefaults.standard.integer(forKey: "idleScreensaverMinutes")
        let savedMinutes = Self.idleMinuteOptions.contains(savedMinutesRaw) ? savedMinutesRaw : 5

        self.enabled = savedEnabled
        self.idleMinutes = savedMinutes
        self.machine = ScreensaverStateMachine(enabled: savedEnabled, idleMinutes: savedMinutes)

        installObservers()
        startPolling()
    }

    deinit {
        pollTimer?.invalidate()
        wakePollTimer?.invalidate()
    }

    /// Immediately enter the screensaver animation; any subsequent keyboard or
    /// mouse input (after a short grace period) wakes straight back to desktop.
    func startScreensaverNow() {
        Log.info("manual screensaver requested")
        let actions = machine.startScreensaverNow(now: Date())
        apply(actions)
    }

    // MARK: - Observers & timers

    private static func isSystemScreenLocked() -> Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return info["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    private func installObservers() {
        let dnc = DistributedNotificationCenter.default()
        lockObservers = [
            dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"),
                            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    // Debounce transient lock flashes during virtual display creation/resize.
                    self.lockDebounceWork?.cancel()
                    let work = DispatchWorkItem { [weak self] in
                        Task { @MainActor in
                            guard let self, Self.isSystemScreenLocked() else { return }
                            let actions = self.machine.handleSystemLocked(hasSessions: self.hasActiveSessions())
                            self.apply(actions)
                        }
                    }
                    self.lockDebounceWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
                }
            },
            dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"),
                            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.lockDebounceWork?.cancel()
                    self.lockDebounceWork = nil
                    let actions = self.machine.handleSystemUnlocked()
                    self.apply(actions)
                }
            },
        ]
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cleanupOnTerminate()
            }
        }
    }

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.handlePollTick()
            }
        }
    }

    private func handlePollTick() {
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState,
                                                           eventType: Self.anyInputEventType)
        let actions = machine.tick(now: Date(),
                                   idleSeconds: idle,
                                   hasSessions: hasActiveSessions(),
                                   systemLockedNow: Self.isSystemScreenLocked())
        apply(actions)
    }

    private func handleWakeInput() {
        let actions = machine.userInputDetected(now: Date())
        apply(actions)
    }

    private func physicalScreens() -> [NSScreen] {
        let virtualIDs = virtualDisplayIDs()
        return NSScreen.screens.filter { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
                return true
            }
            return !virtualIDs.contains(id)
        }
    }

    // MARK: - Action execution

    private func apply(_ actions: [ScreensaverStateMachine.Action]) {
        if activeMode != machine.mode {
            activeMode = machine.mode
        }
        for action in actions {
            switch action {
            case .broadcastMode(let mode):
                Log.info("screensaver state -> \(mode?.rawValue ?? "off")")
                onBroadcastMode?(mode)
            case .setLocalScreensaverVisible(let visible):
                if visible {
                    showLocalScreensaver()
                } else {
                    hideLocalScreensaver()
                }
            case .setSystemSleepDisabled(let disabled):
                updateSleepAssertion(disabled)
            }
        }
    }

    private func updateSleepAssertion(_ disabled: Bool) {
        if disabled, sleepActivity == nil {
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled],
                reason: "OpenDisplay screensaver active — keeping background tasks running")
        } else if !disabled, let activity = sleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            sleepActivity = nil
        }
    }

    // MARK: - Local screensaver overlay & wake detection

    private func showLocalScreensaver() {
        hideLocalScreensaver()

        for screen in physicalScreens() {
            let win = ScreensaverOverlayWindow(screen: screen) { [weak self] in
                self?.handleWakeInput()
            }
            win.orderFrontRegardless()
            overlayWindows.append(win)
        }
        if let primary = overlayWindows.first {
            NSApp.activate(ignoringOtherApps: true)
            primary.makeKeyAndOrderFront(nil)
        }

        if !cursorHiddenByUs, !overlayWindows.isEmpty {
            NSCursor.hide()
            cursorHiddenByUs = true
        }

        initialMouseLocation = NSEvent.mouseLocation
        localEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown,
                       .otherMouseDown, .mouseMoved, .scrollWheel]
        ) { [weak self] event in
            guard let self else { return event }
            if event.type == .mouseMoved {
                let loc = NSEvent.mouseLocation
                if let start = self.initialMouseLocation {
                    let dx = loc.x - start.x
                    let dy = loc.y - start.y
                    if dx * dx + dy * dy < 16 { return nil }
                }
            }
            self.handleWakeInput()
            return nil
        }

        wakePollTimer?.invalidate()
        wakePollTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.machine.mode == .animate else { return }
                let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState,
                                                                   eventType: Self.anyInputEventType)
                if idle < 0.35 {
                    self.handleWakeInput()
                }
            }
        }
    }

    private func hideLocalScreensaver() {
        wakePollTimer?.invalidate()
        wakePollTimer = nil
        if let monitor = localEventMonitor {
            NSEvent.removeMonitor(monitor)
            localEventMonitor = nil
        }
        initialMouseLocation = nil
        for win in overlayWindows {
            win.orderOut(nil)
            win.close()
        }
        overlayWindows.removeAll()
        if cursorHiddenByUs {
            NSCursor.unhide()
            cursorHiddenByUs = false
        }
    }

    private func cleanupOnTerminate() {
        pollTimer?.invalidate()
        pollTimer = nil
        lockDebounceWork?.cancel()
        lockDebounceWork = nil
        hideLocalScreensaver()
        updateSleepAssertion(false)
        let dnc = DistributedNotificationCenter.default()
        lockObservers.forEach { dnc.removeObserver($0) }
        lockObservers.removeAll()
        if let obs = terminationObserver {
            NotificationCenter.default.removeObserver(obs)
            terminationObserver = nil
        }
    }
}

/// Fullscreen borderless pure-black screensaver window for the sender's
/// physical display(s).
private final class ScreensaverOverlayWindow: NSWindow {
    private let onWakeInput: () -> Void

    init(screen: NSScreen, onWakeInput: @escaping () -> Void) {
        self.onWakeInput = onWakeInput
        super.init(contentRect: screen.frame,
                   styleMask: [.borderless],
                   backing: .buffered,
                   defer: false)
        setFrame(screen.frame, display: true)
        level = .screenSaver
        isOpaque = true
        backgroundColor = .black
        hasShadow = false
        isReleasedWhenClosed = false
        ignoresMouseEvents = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        contentView = NSHostingView(rootView: ScreensaverView(mode: .animate))
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func keyDown(with event: NSEvent) { onWakeInput() }
    override func flagsChanged(with event: NSEvent) { onWakeInput() }
    override func mouseDown(with event: NSEvent) { onWakeInput() }
    override func rightMouseDown(with event: NSEvent) { onWakeInput() }
    override func otherMouseDown(with event: NSEvent) { onWakeInput() }
    override func scrollWheel(with event: NSEvent) { onWakeInput() }
}
