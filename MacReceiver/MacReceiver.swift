// The receiver (issues #82/#17): this Mac listens exactly like the iPhone
// does — Bonjour-advertised TCP listener, hello with its own panel size — and
// renders the incoming stream, so a spare Mac becomes a display for another
// Mac. The pipeline is the shared StreamReceiver core; this file is only the
// AppKit shell around it: lifecycle, the video window, cursor drawing, and
// keeping the machine awake while it serves as a screen. It ships as its own
// app (OpenSidecarMacReceiver target, macOS 12+) so old Macs can be displays.
//
// Display-only for now: the receiving Mac's keyboard/trackpad are not
// forwarded to the sender (KVM-style input is a follow-up).

import AppKit
import AVFoundation
import VideoToolbox
import Combine
import IOKit.pwr_mgt
import SwiftUI

@MainActor
final class ReceiverController: ObservableObject {
    static let shared = ReceiverController()

    // A fresh StreamReceiver per activation: stop() tears the old one down
    // and drops it, so listener/decoder state can't leak across mode flips.
    // Nil whenever receiver mode is off.
    @Published private(set) var receiver: StreamReceiver?
    // Summaries for views that don't observe the receiver itself (menu bar
    // icon, status bar): a sender is connected / frames are on screen.
    @Published private(set) var connected = false
    @Published private(set) var streaming = false
    @Published var playAudio: Bool = UserDefaults.standard.object(forKey: "playAudio") == nil
        ? true : UserDefaults.standard.bool(forKey: "playAudio") {
        didSet {
            UserDefaults.standard.set(playAudio, forKey: "playAudio")
            receiver?.setAudioEnabled(playAudio)
        }
    }
    @Published var autoFullscreen: Bool = FullscreenPreference().wantsFullscreen {
        didSet {
            fullscreenPreference.wantsFullscreen = autoFullscreen
        }
    }
    @Published var launchAtLogin: Bool = LaunchAtLoginController().isEnabled {
        didSet {
            guard launchAtLogin != launchAtLoginController.isEnabled else { return }
            if !launchAtLoginController.setEnabled(launchAtLogin) {
                launchAtLogin = launchAtLoginController.isEnabled
            }
        }
    }

    var active: Bool { receiver != nil }

    private var window: NSWindow?
    private var cancellables = Set<AnyCancellable>()
    private var sleepActivity: NSObjectProtocol?
    private var systemAudioController: SystemAudioController?
    private var displayBrightnessController: DisplayBrightnessController?
    private var screenObserver: NSObjectProtocol?
    private var screenSleepObservers: [NSObjectProtocol] = []
    private var lockObservers: [NSObjectProtocol] = []
    private var sleepGate = ReceiverSleepGate()
    private let fullscreenPreference = FullscreenPreference()
    private let launchAtLoginController = LaunchAtLoginController()
    private var windowObservers: [NSObjectProtocol] = []
    private var windowCloseTimer: DispatchWorkItem?

    private var fallbackName: String { Host.current().localizedName ?? "Mac" }

    func start() {
        guard receiver == nil else { return }
        // Legacy senders understand only this rectangle; new senders also
        // receive it as an H.264 capability and intersect it with their own
        // codec constraints. 4096x2304 is the practical H.264 hardware-decode
        // ceiling measured across Intel and Apple-silicon Macs, rather than an
        // iMac-model exception.
        //
        // With a hardware HEVC decoder we also offer HEVC up to 5120x2880, so
        // 4K and 5K panels can be sent 1:1 (the sender prefers HEVC). 5K is the
        // largest raster measured live, on the oldest such Mac tested (a 2017
        // Intel iMac); larger panels get a 5K stream scaled to fit.
        //
        // Both are landscape limits; `announcePanel` swaps them for a portrait
        // panel (PROTOCOL.md 6.5), so a rotated 5K is not shrunk (#324).
        let receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(),
                                      deviceKind: "Mac",
                                      fallbackServiceName: fallbackName,
                                      maxEncodeWide: Self.h264Limit.width,
                                      maxEncodeHigh: Self.h264Limit.height,
                                      hevcCapability: Self.hevcLimit.map {
                                          VideoCapability(codec: "hevc", maxWidth: $0.width,
                                                          maxHeight: $0.height, maxFrameRate: 60)
                                      },
                                      tileCapability: VideoCapability(
                                          codec: TileWire.codecName,
                                          maxWidth: Self.tileLimit.width,
                                          maxHeight: Self.tileLimit.height,
                                          maxFrameRate: 60))
        let saved = UserDefaults.standard.string(forKey: "receiverName")
        receiver.serviceName = (saved?.isEmpty == false) ? saved! : fallbackName
        announcePanel(to: receiver)
        receiver.setAudioEnabled(playAudio)
        let audioControl = SystemAudioController()
        audioControl.onSoftwareGainChange = { [weak receiver] volume, muted in
            receiver?.audioPlayer.setSoftwareGain(volume: volume, muted: muted)
        }
        audioControl.onStateChanged = { [weak receiver] state in
            receiver?.notifyAudioControlChanged(state)
        }
        audioControl.start()
        self.systemAudioController = audioControl
        receiver.audioControlProvider = { [weak audioControl] in
            audioControl?.currentState()
        }
        receiver.onAudioControlRequest = { [weak audioControl] volume, muted in
            audioControl?.apply(volume: volume, muted: muted)
        }
        let brightnessControl = DisplayBrightnessController()
        brightnessControl.onStateChanged = { [weak receiver] state in
            receiver?.notifyDisplayControlChanged(state)
        }
        brightnessControl.start()
        self.displayBrightnessController = brightnessControl
        receiver.displayControlProvider = { [weak brightnessControl] in
            brightnessControl?.currentState()
        }
        receiver.onDisplayControlRequest = { [weak brightnessControl] brightness in
            brightnessControl?.apply(brightness: brightness)
        }
        receiver.powerActions = PowerControl.supported
        receiver.onPowerAction = { [weak self] action in self?.perform(action) }
        self.receiver = receiver
        receiver.start(port: 9000)

        receiver.$connected
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] connected in
                self?.connected = connected
            }
            .store(in: &cancellables)
        // Streaming = connected and the video format is known — that's when
        // the window has something to show (and when to take it down again).
        receiver.$connected.combineLatest(receiver.$videoSize)
            .map { $0 && $1 != .zero }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] streaming in
                self?.streaming = streaming
                self?.updateSleepAssertion(streaming)
                if streaming { self?.showWindow() } else { self?.scheduleCloseWindow() }
            }
            .store(in: &cancellables)

        // The receiving Mac locked, its display went dark, or the machine is
        // going to sleep — nobody can see the stream, so tell the sender
        // immediately (before the display or Thunderbolt link drops) and stay
        // dormant until the screen is actually unlocked and awake.
        sleepGate = ReceiverSleepGate()
        let workspace = NSWorkspace.shared.notificationCenter
        screenSleepObservers = [
            workspace.addObserver(forName: NSWorkspace.screensDidSleepNotification,
                                  object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.applySleepAction(self.sleepGate.handleScreensDidSleep(),
                                          reason: "screens slept")
                }
            },
            workspace.addObserver(forName: NSWorkspace.screensDidWakeNotification,
                                  object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    let locked = Self.isSystemScreenLocked()
                    self.applySleepAction(self.sleepGate.handleScreensDidWake(isSystemScreenLocked: locked),
                                          reason: locked ? "screens woke while locked" : "screens woke")
                }
            },
            workspace.addObserver(forName: NSWorkspace.willSleepNotification,
                                  object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.applySleepAction(self.sleepGate.handleSystemWillSleep(),
                                          reason: "system will sleep")
                }
            },
            workspace.addObserver(forName: NSWorkspace.didWakeNotification,
                                  object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    let locked = Self.isSystemScreenLocked()
                    let displayAsleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
                    self.applySleepAction(
                        self.sleepGate.handleSystemDidWake(isSystemScreenLocked: locked,
                                                           displayAsleepNow: displayAsleep),
                        reason: locked ? "system woke while locked" : "system woke")
                }
            },
        ]
        let dnc = DistributedNotificationCenter.default()
        lockObservers = [
            dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"),
                            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.applySleepAction(self.sleepGate.handleScreenLocked(),
                                          reason: "screen locked")
                }
            },
            dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"),
                            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.applySleepAction(self.sleepGate.handleScreenUnlocked(),
                                          reason: "screen unlocked")
                }
            },
        ]

        // Display-mode changes move the goalposts mid-session (the announced
        // panel is the sender's virtual-display size) — re-announce, the
        // sender rebuilds. The Mac analogue of iPhone rotation.
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, let receiver = self.receiver else { return }
                self.announcePanel(to: receiver)
            }
        }
        Log.info("receiver mode started (advertising \"\(receiver.serviceName)\")")
    }

    /// Leave receiver mode. `completion` fires once "closing" has gone out
    /// to a live sender (or a second has passed) — the quit path waits on it
    /// so the sender ends its session instead of retrying a dead peer.
    func stop(completion: (() -> Void)? = nil) {
        guard let receiver else { completion?(); return }
        cancellables.removeAll()
        windowCloseTimer?.cancel()
        windowCloseTimer = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        let workspace = NSWorkspace.shared.notificationCenter
        screenSleepObservers.forEach { workspace.removeObserver($0) }
        screenSleepObservers = []
        let dnc = DistributedNotificationCenter.default()
        lockObservers.forEach { dnc.removeObserver($0) }
        lockObservers = []
        sleepGate = ReceiverSleepGate()
        receiver.stop(completion: completion)
        self.receiver = nil
        systemAudioController?.stop()
        systemAudioController = nil
        displayBrightnessController?.stop()
        displayBrightnessController = nil
        connected = false
        streaming = false
        closeWindow()
        updateSleepAssertion(false)
        Log.info("receiver mode stopped")
    }

    private func applySleepAction(_ action: ReceiverSleepGate.Action?, reason: String) {
        switch action {
        case .enterSleep:
            Log.info("\(reason) — announcing sleeping to the sender")
            receiver?.enterSleep()
        case .ensureListening:
            Log.info("\(reason) — resuming receiver listener")
            receiver?.ensureListening()
        case nil:
            break
        }
    }

    private static func isSystemScreenLocked() -> Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return info["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    /// The sender asked this Mac to power off (PROTOCOL.md 6.6). Say
    /// "closing" first, so the sender ends the session instead of redialing
    /// a Mac that is going away.
    private func perform(_ action: PowerAction) {
        guard let receiver else { return }
        Log.info("power \(action.rawValue): saying goodbye to the sender")
        switch action {
        case .shutdown:
            receiver.shutDown {
                DispatchQueue.main.async {
                    PowerControl.perform(.shutdown)
                    // An app with unsaved changes can cancel the shutdown:
                    // take the listener back so this Mac is a display again.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                        self?.receiver?.ensureListening()
                    }
                }
            }
        }
    }

    /// Re-published name from the panel's text field. Empty falls back to the
    /// computer name (mirrors the iOS Settings behavior).
    func setAdvertisedName(_ name: String) {
        UserDefaults.standard.set(name, forKey: "receiverName")
        receiver?.setServiceName(name)
    }

    /// The panel this Mac offers as a display: the primary screen's current
    /// framebuffer. A Retina panel announces its @2x pixels, which maps 1:1
    /// onto the sender's @2x HiDPI virtual display.
    ///
    /// Minus the menu-bar/notch strip: native full screen never covers it on
    /// notched panels (the fullscreen window is the screen shrunk by
    /// safeAreaInsets.top — zero on notch-less displays). Announcing the
    /// full panel would letterbox full screen on every side AND render the
    /// remote menu bar physically behind the notch; announcing the safe
    /// rect makes full screen exactly 1:1.
    ///
    /// Legacy fields (deprecated, read by older senders): the panel's
    /// *point* size at 2x, so a non-Retina panel still gets its point
    /// geometry from a sender that only builds 2x displays.
    ///
    /// `hello.panel` (PROTOCOL.md 6.7) carries the facts instead: physical
    /// pixels of the native mode (minus the notch strip), the real backing
    /// scale, and the current "looks like" size, from which the sender
    /// decides the desktop (1x for a non-Retina panel, #344).
    private func announcePanel(to receiver: StreamReceiver) {
        guard let screen = NSScreen.screens.first else { return }
        let legacyScale = max(screen.backingScaleFactor, 2)
        let inset = screen.safeAreaInsets.top
        let height = screen.frame.height - inset
        let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
            as? CGDirectDisplayID
        if let displayID, let mode = CGDisplayCopyDisplayMode(displayID), mode.refreshRate > 0 {
            receiver.setDisplayMaxFrameRate(Int(mode.refreshRate.rounded()))
        } else {
            receiver.setDisplayMaxFrameRate(60)
        }

        let portrait = screen.frame.height > screen.frame.width
        let native = displayID.flatMap(Self.nativePixels(of:))
            ?? PanelSize(width: Int(screen.frame.width * screen.backingScaleFactor),
                         height: Int(screen.frame.height * screen.backingScaleFactor))
        // A rotated display reports a rotated frame; orient the native mode
        // like it.
        let long = max(native.width, native.height), short = min(native.width, native.height)
        let nativeWide = portrait ? short : long
        let nativeHigh = portrait ? long : short
        let strip = screen.frame.height > 0
            ? Int((inset * CGFloat(nativeHigh) / screen.frame.height).rounded()) : 0
        let panel = PanelAnnouncement(pixelsWide: nativeWide, pixelsHigh: nativeHigh - strip,
                                      scale: Double(screen.backingScaleFactor),
                                      pointsWide: Int(screen.frame.width),
                                      pointsHigh: Int(height))

        func oriented(_ size: PanelSize) -> PanelSize {
            portrait ? PanelSize(width: size.height, height: size.width) : size
        }
        let h264 = oriented(Self.h264Limit)
        let tile = oriented(Self.tileLimit)
        let limitsChanged = receiver.setDecodeLimits(
            maxEncodeWide: h264.width, maxEncodeHigh: h264.height,
            hevc: Self.hevcLimit.map(oriented).map {
                VideoCapability(codec: "hevc", maxWidth: $0.width, maxHeight: $0.height,
                                maxFrameRate: 60)
            },
            tile: VideoCapability(codec: TileWire.codecName,
                                  maxWidth: tile.width, maxHeight: tile.height,
                                  maxFrameRate: 60))
        receiver.setPanel(pixelsWide: Int(screen.frame.width * legacyScale),
                          pixelsHigh: Int(height * legacyScale),
                          scale: Double(legacyScale),
                          panel: panel, limitsChanged: limitsChanged)
    }

    /// Landscape decode limits; see `start`.
    private static let h264Limit = PanelSize(width: 4096, height: 2304)
    private static let tileLimit = PanelSize(width: 5120, height: 2880)
    private static let hevcLimit: PanelSize? = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        ? PanelSize(width: 5120, height: 2880) : nil

    /// The panel's physical pixels: its native mode, not the current mode,
    /// whose pixel size is the backing store (6400x3600 at a scaled 5K mode).
    private static func nativePixels(of display: CGDirectDisplayID) -> PanelSize? {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(display, opts) as? [CGDisplayMode],
              !modes.isEmpty else { return nil }
        // IOGraphicsTypes.h. Not every Mac sets the native flag (a 2017 iMac
        // on macOS 13 does not), but the default mode always runs at the
        // panel's pixels; failing both, the largest 1x mode is the panel.
        let nativeFlag: UInt32 = 0x0200_0000   // kDisplayModeNativeFlag
        let defaultFlag: UInt32 = 0x0000_0004  // kDisplayModeDefaultFlag
        let byArea: (CGDisplayMode, CGDisplayMode) -> Bool = {
            $0.pixelWidth * $0.pixelHeight < $1.pixelWidth * $1.pixelHeight
        }
        let mode = modes.first(where: { $0.ioFlags & nativeFlag != 0 })
            ?? modes.first(where: { $0.ioFlags & defaultFlag != 0 })
            ?? modes.filter({ $0.pixelWidth == $0.width }).max(by: byArea)
            ?? modes.max(by: byArea)!
        return PanelSize(width: mode.pixelWidth, height: mode.pixelHeight)
    }

    // MARK: - Video window

    /// Bring the video window (back) up — also bound to the panel button for
    /// when the user closed the window while the stream keeps running.
    func showWindow() {
        guard let receiver, streaming || window != nil else { return }
        windowCloseTimer?.cancel()
        windowCloseTimer = nil
        var created = false
        if window == nil {
            let w = NSWindow(contentRect: initialContentRect(video: receiver.videoSize),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.title = "OpenDisplay"
            w.contentView = ReceiverVideoView(receiver: receiver)
            w.isReleasedWhenClosed = false
            w.collectionBehavior.insert(.fullScreenPrimary)
            w.center()
            window = w
            observeFullscreenChoice(of: w)
            created = true
        }
        // Resizes keep the stream's shape; re-set on every show because a
        // reconnect can arrive with new dimensions in the same window.
        if receiver.videoSize != .zero { window?.contentAspectRatio = receiver.videoSize }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Only a freshly built window takes the preference: an existing one
        // is already where the user put it, and toggling it mid-animation
        // would undo the transition. Defer one runloop turn so activation and
        // window ordering finish before AppKit begins the fullscreen transition.
        if created, autoFullscreen, let window {
            DispatchQueue.main.async { [weak window] in
                guard let window, window.isVisible,
                      !window.styleMask.contains(.fullScreen) else { return }
                window.toggleFullScreen(nil)
            }
        }
    }

    /// The stream stopped. A sender moving the session to a better transport
    /// can drop the old link a moment before the new one is adopted, so wait
    /// briefly before taking the window down: rebuilding it would replay the
    /// fullscreen transition, and a toggle during the old window's animation
    /// is refused.
    private func scheduleCloseWindow() {
        windowCloseTimer?.cancel()
        let timer = DispatchWorkItem { [weak self] in self?.closeWindow() }
        windowCloseTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(2), execute: timer)
    }

    private func closeWindow() {
        windowCloseTimer?.cancel()
        windowCloseTimer = nil
        // Our own teardown is not the user's choice: stop listening first so
        // closing a fullscreen window doesn't record "windowed".
        stopObservingWindow()
        window?.close()
        window = nil
    }

    /// Remember the user's green-button choice for every future window. A
    /// user close drops the window before its fullscreen exit is reported;
    /// the panel's button then builds a fresh one with the preference.
    private func observeFullscreenChoice(of window: NSWindow) {
        let center = NotificationCenter.default
        let observe = { (name: Notification.Name, apply: @escaping @MainActor (ReceiverController) -> Void) in
            // Synchronous on .main: a close must stop observing before the
            // fullscreen exit it causes is delivered.
            center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { apply(self) } }
            }
        }
        windowObservers = [
            observe(NSWindow.didEnterFullScreenNotification) {
                $0.autoFullscreen = true
            },
            observe(NSWindow.didExitFullScreenNotification) {
                $0.autoFullscreen = false
            },
            observe(NSWindow.willCloseNotification) {
                $0.stopObservingWindow()
                $0.window = nil
            },
        ]
    }

    private func stopObservingWindow() {
        windowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        windowObservers = []
    }

    /// Windowed at ~70% of the screen; fullscreen returns here when the user
    /// leaves it.
    private func initialContentRect(video: CGSize) -> NSRect {
        let visible = NSScreen.screens.first?.visibleFrame.size
            ?? CGSize(width: 1440, height: 900)
        let size = video == .zero ? CGSize(width: 960, height: 600) : video
        let scale = min(0.7 * visible.width / size.width,
                        0.7 * visible.height / size.height, 1)
        return NSRect(x: 0, y: 0,
                      width: size.width * scale, height: size.height * scale)
    }

    // MARK: - Stay awake

    /// This Mac *is* the display while a sender streams — never let it doze,
    /// and wake it up when the stream starts. beginActivity only prevents
    /// *future* idle sleep; a spare Mac with no keyboard has usually gone
    /// dark by the time a sender connects, and frames into a black panel
    /// looked like nothing worked at all. Declaring user activity is what
    /// actually lights the display again.
    private func updateSleepAssertion(_ receiving: Bool) {
        if receiving, sleepActivity == nil {
            var assertionID = IOPMAssertionID(0)
            IOPMAssertionDeclareUserActivity(
                "OpenDisplay stream started" as CFString,
                kIOPMUserActiveLocal, &assertionID)
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled],
                reason: "OpenDisplay is receiving a display stream")
        } else if !receiving, let activity = sleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            sleepActivity = nil
        }
    }
}

// MARK: - Video view (AppKit sibling of the iOS VideoLayerView)

/// NSView hosting the AVSampleBufferDisplayLayer plus the local cursor-echo
/// layer. The sender hides the real cursor from capture and streams its
/// position/sprite on the control channel — without drawing it here the
/// extended desktop would have no visible pointer.
final class ReceiverVideoView: NSView {
    private weak var receiver: StreamReceiver?
    private let displayLayer: AVSampleBufferDisplayLayer
    private var videoSizeObserver: AnyCancellable?
    private var screensaverObserver: AnyCancellable?
    private var screensaverActive = false

    private let cursorLayer: CALayer = {
        let layer = CALayer()
        layer.isHidden = true
        layer.zPosition = 10
        // Position updates arrive at 120Hz — implicit animations would
        // smear the cursor behind every move.
        layer.actions = ["position": NSNull(), "contents": NSNull(),
                         "bounds": NSNull(), "hidden": NSNull()]
        return layer
    }()
    private var cursorNormSize = CGSize.zero
    private var cursorNorm = CGPoint(x: 0.5, y: 0.5)
    private var cursorVisible = false

    init(receiver: StreamReceiver) {
        self.receiver = receiver
        self.displayLayer = receiver.displayLayer
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        // AVSBDL aspect-fits internally (videoGravity) — give it full bounds.
        displayLayer.frame = bounds
        layer?.addSublayer(displayLayer)
        layer?.addSublayer(cursorLayer)

        receiver.onCursor = { [weak self] x, y, visible in
            self?.moveCursor(x: x, y: y, visible: visible)
        }
        receiver.onCursorImage = { [weak self] image, anchor, normSize in
            self?.setCursorSprite(image, anchor: anchor, normSize: normSize)
        }
        // Replay the sprite/position that arrived before this view existed —
        // the sender re-sends them only on change, so without this the
        // cursor stays invisible until it happens to change shape.
        if let sprite = receiver.cursorSprite {
            setCursorSprite(sprite.image, anchor: sprite.anchor, normSize: sprite.normSize)
        }
        let state = receiver.cursorState
        moveCursor(x: state.x, y: state.y, visible: state.visible)
        // videoSize arrives after the format description — re-fit the layers.
        videoSizeObserver = receiver.$videoSize
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.needsLayout = true }
        screensaverObserver = receiver.$screensaverMode
            .receive(on: DispatchQueue.main)
            .sink { [weak self] mode in
                guard let self else { return }
                self.screensaverActive = (mode != nil)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.cursorLayer.isHidden = self.screensaverActive || !self.cursorVisible || self.cursorLayer.contents == nil
                CATransaction.commit()
            }

        // The shared perf HUD (same as iOS), toggled by "showAnalytics".
        // Sized with autoresizing, not Auto Layout: an NSHostingView reports
        // its SwiftUI content's intrinsic size, and pinned edge-to-edge with
        // required constraints that size drove the *window*, which collapsed
        // to 0 × titlebar with the HUD hidden. Springs and struts never feed
        // back into the window, on any macOS the app supports.
        let overlay = OverlayHostingView(rootView: ReceiverPerfOverlay(receiver: receiver))
        overlay.frame = bounds
        overlay.autoresizingMask = [.width, .height]
        addSubview(overlay)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: blankCursor)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        updateCursorLayout()
        CATransaction.commit()
    }

    /// Aspect-fit rect of the video inside the view (same math as iOS).
    private func videoRect() -> CGRect? {
        guard let video = receiver?.videoSize, video != .zero,
              bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(bounds.width / video.width, bounds.height / video.height)
        let size = CGSize(width: video.width * scale, height: video.height * scale)
        return CGRect(x: (bounds.width - size.width) / 2,
                      y: (bounds.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    private func moveCursor(x: Double, y: Double, visible: Bool) {
        cursorNorm = CGPoint(x: x, y: y)
        cursorVisible = visible
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.isHidden = screensaverActive || !visible || cursorLayer.contents == nil
        updateCursorLayout()
        CATransaction.commit()
    }

    private func setCursorSprite(_ image: CGImage, anchor: CGPoint, normSize: CGSize) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.contents = image
        // The wire anchor is the hotspot from the image's TOP-left; AppKit
        // layer unit coords run bottom-up — flip y once here.
        cursorLayer.anchorPoint = CGPoint(x: anchor.x, y: 1 - anchor.y)
        cursorNormSize = normSize
        cursorLayer.isHidden = screensaverActive || !cursorVisible
        updateCursorLayout()
        CATransaction.commit()
    }

    private func updateCursorLayout() {
        guard let rect = videoRect(), cursorNormSize != .zero else { return }
        cursorLayer.bounds = CGRect(x: 0, y: 0,
                                    width: cursorNormSize.width * rect.width,
                                    height: cursorNormSize.height * rect.height)
        // Video-space y grows downward, view coords grow upward — flip.
        cursorLayer.position = CGPoint(x: rect.minX + cursorNorm.x * rect.width,
                                       y: rect.maxY - cursorNorm.y * rect.height)
    }
}

// MARK: - Performance overlay host

// This Mac's own pointer over the video reads as a second, dead cursor on
// what acts as a monitor — blank it there. The streamed sender cursor
// (cursorLayer) is the pointer that matters. File-scope so both the video
// view and the overlay above it use the same cursor.
private let blankCursor: NSCursor = {
    let size = NSSize(width: 1, height: 1)
    let image = NSImage(size: size)
    image.lockFocus()
    NSColor.clear.set()
    NSRect(origin: .zero, size: size).fill()
    image.unlockFocus()
    return NSCursor(image: image, hotSpot: .zero)
}()

/// The shared PerfOverlay pinned to the bottom of the video, driven by the
/// same "showAnalytics" default the iOS app uses (toggled in the panel).
struct ReceiverPerfOverlay: View {
    @ObservedObject var receiver: StreamReceiver
    @AppStorage("showAnalytics") private var showAnalytics = false

    var body: some View {
        ZStack {
            if let mode = receiver.screensaverMode {
                ScreensaverView(mode: mode)
            } else if showAnalytics {
                VStack {
                    Spacer()
                    PerfOverlay(stats: receiver.perf, videoSize: receiver.videoSize)
                        .padding(.bottom, 10)
                }
                .allowsHitTesting(false)
            }
        }
    }
}

/// Full-bleed, non-interactive layer above the video. Subclassed only so the
/// blank-cursor rect covers the HUD area too.
private final class OverlayHostingView: NSHostingView<ReceiverPerfOverlay> {
    required init(rootView: ReceiverPerfOverlay) {
        super.init(rootView: rootView)
    }

    @MainActor required dynamic init?(coder: NSCoder) {
        fatalError("not used")
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: blankCursor)
    }
}

private struct PanelSize {
    let width: Int
    let height: Int
}
