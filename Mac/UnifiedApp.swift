import AppKit
import Combine
import SwiftUI

/// Coordinates the unified MacDuo app's active role (Sender vs Receiver),
/// persists the user's choice, and switches cleanly between both engines.
@MainActor
final class AppRoleController: ObservableObject {
    static let shared = AppRoleController()

    @Published private(set) var role: AppRole? = nil

    var onRoleApplied: ((AppRole?) -> Void)?

    func bootstrap() {
        if let saved = AppRole.loadSaved() {
            applyRole(saved, persist: false)
        } else {
            role = nil
            onRoleApplied?(nil)
        }
    }

    func selectRole(_ target: AppRole) {
        let effective = AppRole.effectiveRole(target)
        guard effective != role else { return }
        applyRole(effective, persist: true)
    }

    private func applyRole(_ target: AppRole, persist: Bool) {
        let previous = role
        if persist {
            AppRole.save(target)
        }

        // Tear down outgoing role cleanly before starting the incoming one.
        if previous == .sender, target != .sender {
            if #available(macOS 14.0, *) {
                SenderController.shared.suspend()
            }
        } else if previous == .receiver, target != .receiver {
            ReceiverController.shared.stop()
        }

        role = target

        switch target {
        case .sender:
            if #available(macOS 14.0, *) {
                SenderController.shared.activate()
            }
        case .receiver:
            ReceiverController.shared.start()
        }

        onRoleApplied?(target)
    }
}

/// Unified entry point for MacDuo (macOS 12.0+, Apple Silicon + Intel).
/// Supports menu-bar popover, Dock window, and background agent modes without
/// requiring macOS 13's SwiftUI MenuBarExtra.
@main
final class UnifiedAppDelegate: NSObject, NSApplicationDelegate {
    static func main() {
        let app = NSApplication.shared
        let delegate = UnifiedAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    static weak var shared: UnifiedAppDelegate?

    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var panelWindow: NSWindow?
    private var cancellables: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        UnifiedAppDelegate.shared = self
        NSApp.mainMenu = makeMainMenu()

        let roleController = AppRoleController.shared
        roleController.onRoleApplied = { [weak self] role in
            self?.syncWindowAndStatusItem(for: role, keepVisible: true)
        }

        if #available(macOS 14.0, *) {
            SenderController.shared.$presentation
                .dropFirst()
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    guard AppRoleController.shared.role == .sender else { return }
                    self?.syncWindowAndStatusItem(for: .sender, keepVisible: true)
                }
                .store(in: &cancellables)

            SenderController.shared.$sessions
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    self?.updateStatusItemIcon()
                }
                .store(in: &cancellables)
        }

        roleController.bootstrap()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showMainPanel()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if AppRoleController.shared.role == .receiver, ReceiverController.shared.active {
            ReceiverController.shared.stop {
                DispatchQueue.main.async { NSApp.reply(toApplicationShouldTerminate: true) }
            }
            return .terminateLater
        }
        if AppRoleController.shared.role == .sender {
            if #available(macOS 14.0, *) {
                SenderController.shared.suspend()
            }
        }
        return .terminateNow
    }

    @MainActor
    func showMainPanel() {
        popover?.performClose(nil)
        let window = ensurePanelWindow()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @MainActor
    private func syncWindowAndStatusItem(for role: AppRole?, keepVisible: Bool) {
        switch role {
        case nil:
            // First-run onboarding: regular Dock icon + centered role chooser.
            teardownStatusItem()
            NSApp.setActivationPolicy(.regular)
            showMainPanel()
        case .receiver:
            teardownStatusItem()
            NSApp.setActivationPolicy(.regular)
            if keepVisible { showMainPanel() }
        case .sender:
            if #available(macOS 14.0, *) {
                let presentation = SenderController.shared.presentation
                switch presentation {
                case .menuBar:
                    NSApp.setActivationPolicy(.accessory)
                    ensureStatusItem()
                    updateStatusItemIcon()
                    // Keep window visible if user just clicked the onboarding card
                    // or switched roles from the window; hide on quiet background launch.
                    if keepVisible, let w = panelWindow, w.isVisible {
                        w.orderOut(nil)
                        showPopoverIfPossible()
                    }
                case .dock:
                    teardownStatusItem()
                    NSApp.setActivationPolicy(.regular)
                    if keepVisible { showMainPanel() }
                case .background:
                    teardownStatusItem()
                    NSApp.setActivationPolicy(.accessory)
                    if keepVisible { showMainPanel() }
                }
            } else {
                teardownStatusItem()
                NSApp.setActivationPolicy(.regular)
                if keepVisible { showMainPanel() }
            }
        }
    }

    @MainActor
    private func ensurePanelWindow() -> NSWindow {
        if let existing = panelWindow { return existing }
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 424, height: 630),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: false)
        w.title = "MacDuo"
        w.titlebarAppearsTransparent = true
        w.contentView = NSHostingView(rootView: UnifiedRootView())
        w.isReleasedWhenClosed = false
        w.setFrameAutosaveName("MacDuoMainPanel")
        w.center()
        panelWindow = w
        return w
    }

    @MainActor
    private func ensureStatusItem() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self
        item.button?.action = #selector(togglePopover(_:))
        statusItem = item

        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentSize = NSSize(width: 424, height: 630)
        pop.contentViewController = NSHostingController(rootView: UnifiedRootView())
        popover = pop
    }

    @MainActor
    private func teardownStatusItem() {
        popover?.performClose(nil)
        popover = nil
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    @MainActor
    private func updateStatusItemIcon() {
        guard let button = statusItem?.button else { return }
        var running = false
        if #available(macOS 14.0, *) {
            running = SenderController.shared.running
        }
        let symbol = running ? "rectangle.on.rectangle.fill" : "rectangle.on.rectangle"
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "MacDuo")
        img?.isTemplate = true
        button.image = img
    }

    @MainActor
    private func showPopoverIfPossible() {
        guard let button = statusItem?.button, let pop = popover else { return }
        if !pop.isShown {
            pop.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @objc
    @MainActor
    private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem?.button, let pop = popover else { return }
        if pop.isShown {
            pop.performClose(sender)
        } else {
            pop.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: L("关于 MacDuo", "About MacDuo"),
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("隐藏 MacDuo", "Hide MacDuo"),
                        action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("退出 MacDuo", "Quit MacDuo"),
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: L("编辑", "Edit"))
        edit.addItem(withTitle: L("撤销", "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: L("重做", "Redo"), action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: L("剪切", "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: L("拷贝", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: L("粘贴", "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: L("全选", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let window = NSMenu(title: L("窗口", "Window"))
        window.addItem(withTitle: L("关闭", "Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: L("最小化", "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: L("缩放", "Zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowItem.submenu = window
        main.addItem(windowItem)
        NSApp.windowsMenu = window

        return main
    }
}

/// Top-level SwiftUI root view: displays the 2-card role onboarding screen on
/// first launch (Option A), or the unified role-switchable Sender/Receiver UI.
@MainActor
struct UnifiedRootView: View {
    @ObservedObject private var roleController = AppRoleController.shared
    @ObservedObject private var i18n = AppLocalization.shared

    var body: some View {
        Group {
            if let role = roleController.role {
                UnifiedMainView(role: role)
            } else {
                RoleOnboardingView()
            }
        }
        .frame(width: 424, height: 630)
        .background(DuoTheme.windowBackground)
    }
}

/// First-launch role chooser (Option A): two big modern cards for Sender vs Receiver.
@MainActor
private struct RoleOnboardingView: View {
    @ObservedObject private var roleController = AppRoleController.shared
    @ObservedObject private var i18n = AppLocalization.shared

    private let senderSupported = AppRole.senderSupportedOnCurrentOS

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                DuoLanguagePill()
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)

            Spacer(minLength: 10)

            VStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 76, height: 76)
                    .shadow(color: DuoTheme.accentStart.opacity(0.28), radius: 12, x: 0, y: 4)

                Text(i18n.t("欢迎使用 MacDuo", "Welcome to MacDuo"))
                    .font(.system(size: 22, weight: .bold, design: .rounded))

                Text(i18n.t("选择这台 Mac 的用途，之后随时可在顶部切换\n下次启动会自动记住你的选择",
                            "Choose how to use this Mac. You can switch anytime at the top — MacDuo remembers your choice."))
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
                    .padding(.horizontal, 24)
            }

            Spacer(minLength: 22)

            VStack(spacing: 12) {
                RoleChoiceCard(
                    title: i18n.t("作为主电脑（发送端）", "Primary Mac (Sender)"),
                    subtitle: i18n.t("把本机画面扩展到旧 iMac、iPad 或 iPhone，支持雷电 5K 60帧与音频传输",
                                     "Extend this Mac's desktop to a spare iMac, iPad, or iPhone with 5K 60fps & audio"),
                    icon: "macbook.and.ipad",
                    accent: DuoTheme.accentStart,
                    badge: senderSupported ? nil : i18n.t("需要 macOS 14+", "Requires macOS 14+"),
                    disabled: !senderSupported
                ) {
                    roleController.selectRole(.sender)
                }

                RoleChoiceCard(
                    title: i18n.t("作为副屏（接收端）", "Secondary Display (Receiver)"),
                    subtitle: i18n.t("让这台 Mac（如 5K iMac）成为另一台 Mac 的高清扩展显示器与扬声器",
                                     "Turn this Mac (such as a 5K iMac) into an external Retina display & speaker"),
                    icon: "desktopcomputer",
                    accent: DuoTheme.accentEnd,
                    badge: nil,
                    disabled: false
                ) {
                    roleController.selectRole(.receiver)
                }
            }
            .padding(.horizontal, 20)

            Spacer(minLength: 24)

            HStack {
                Spacer()
                Button(i18n.t("退出", "Quit")) { NSApp.terminate(nil) }
                    .buttonStyle(DuoButtonStyle(.ghost, compact: true))
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
    }
}

private struct RoleChoiceCard: View {
    let title: String
    let subtitle: String
    let icon: String
    let accent: Color
    let badge: String?
    let disabled: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(accent.opacity(hovering && !disabled ? 0.20 : 0.13))
                        .frame(width: 48, height: 48)
                    Image(systemName: icon)
                        .font(.system(size: 21, weight: .semibold))
                        .foregroundColor(disabled ? .secondary : accent)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(disabled ? .secondary : .primary)
                        if let badge {
                            DuoBadge(badge, color: .orange)
                        }
                    }
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(hovering && !disabled ? accent : .secondary.opacity(0.5))
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(DuoTheme.cardBackground)
                    .shadow(color: Color.black.opacity(hovering && !disabled ? 0.09 : 0.04),
                            radius: hovering && !disabled ? 10 : 5, x: 0, y: 2)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(hovering && !disabled ? accent.opacity(0.55) : DuoTheme.cardBorder,
                                  lineWidth: hovering && !disabled ? 1.2 : 0.75)
            )
            .opacity(disabled ? 0.55 : 1.0)
            .scaleEffect(hovering && !disabled ? 1.01 : 1.0)
            .animation(.easeOut(duration: 0.15), value: hovering)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hovering = $0 }
    }
}

/// Main unified control panel with persistent top role switcher.
@MainActor
private struct UnifiedMainView: View {
    let role: AppRole
    @ObservedObject private var roleController = AppRoleController.shared
    @ObservedObject private var i18n = AppLocalization.shared

    var body: some View {
        VStack(spacing: 0) {
            // Shared Hero Header
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 42, height: 42)
                    .shadow(color: DuoTheme.accentStart.opacity(0.22), radius: 6, x: 0, y: 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text("MacDuo")
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                    Text(role == .sender
                         ? i18n.t("主电脑模式 · 扩展画面到副屏设备", "Sender · Extend screen to another device")
                         : i18n.t("副屏模式 · 接收另一台 Mac 的画面", "Receiver · Use this Mac as a display"))
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                DuoLanguagePill()
            }
            .padding(.horizontal, 16)
            .padding(.top, 13)
            .padding(.bottom, 10)

            // Prominent Persistent Role Switcher
            HStack(spacing: 8) {
                DuoSegmentedPicker(
                    selection: Binding(
                        get: { role },
                        set: { next in
                            if next == .sender && !AppRole.senderSupportedOnCurrentOS { return }
                            roleController.selectRole(next)
                        }
                    ),
                    options: [
                        .init(.sender,
                              title: AppRole.senderSupportedOnCurrentOS
                                  ? i18n.t("主电脑（发送端）", "Sender")
                                  : i18n.t("发送端 (需 macOS 14+)", "Sender (14+)"),
                              icon: "macbook.and.ipad"),
                        .init(.receiver,
                              title: i18n.t("副屏（接收端）", "Receiver"),
                              icon: "desktopcomputer"),
                    ]
                )
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 11)

            DuoDivider()

            // Role-Specific Body & Footer
            if role == .sender {
                if #available(macOS 14.0, *) {
                    SenderRolePanel(controller: SenderController.shared)
                } else {
                    VStack(spacing: 10) {
                        Spacer()
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 28))
                            .foregroundColor(.orange)
                        Text(i18n.t("发送端需要 macOS 14 或更高版本", "Sender mode requires macOS 14 or later"))
                            .font(.system(size: 13, weight: .semibold))
                        Button(i18n.t("切换到副屏（接收端）", "Switch to Receiver")) {
                            roleController.selectRole(.receiver)
                        }
                        .buttonStyle(DuoButtonStyle(.primary))
                        Spacer()
                    }
                }
            } else {
                ReceiverRolePanel(controller: ReceiverController.shared)
            }
        }
    }
}

/// Receiver role body + footer embedded inside UnifiedMainView.
@MainActor
private struct ReceiverRolePanel: View {
    @ObservedObject var controller: ReceiverController
    @ObservedObject private var i18n = AppLocalization.shared

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
                    ReceiverSections(controller: controller)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }

            DuoDivider()

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(controller.connected ? Color.green : Color.secondary.opacity(0.45))
                        .frame(width: 8, height: 8)
                        .shadow(color: controller.connected ? Color.green.opacity(0.55) : .clear, radius: 4)
                    Text(controller.connected
                         ? i18n.t("正在接收画面", "Receiving stream")
                         : i18n.t("等待主电脑连接", "Waiting for Mac"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button(i18n.t("日志", "Logs")) { Log.revealInFinder() }
                    .buttonStyle(DuoButtonStyle(.secondary, compact: true))
                    .help(i18n.t("在访达中显示日志文件", "Reveal logs in Finder"))
                Button(i18n.t("退出", "Quit")) { NSApp.terminate(nil) }
                    .buttonStyle(DuoButtonStyle(.secondary, compact: true))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }
}
