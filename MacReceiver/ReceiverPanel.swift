import SwiftUI

// MARK: - Receiver panel (issues #82/#17)

/// The receiver-mode sections of the panel: live status, the advertised
/// name, and how-to copy. Lives inside the shared grouped Form.
struct ReceiverSections: View {
    @ObservedObject var controller: ReceiverController
    @ObservedObject private var i18n = AppLocalization.shared
    @ObservedObject private var tb = ThunderboltBridgeController.shared
    @AppStorage("showAnalytics") private var showAnalytics = false

    var body: some View {
        // 1. Live Status Card
        if let receiver = controller.receiver {
            DuoSectionTitle(i18n.t("连接状态", "Status"), systemImage: "display")
            ReceiverStatusSection(receiver: receiver, controller: controller)
        }

        // 2. Device Name & Preferences
        DuoSectionTitle(i18n.t("通用设置", "General"), systemImage: "slider.horizontal.3")
        DuoCard {
            VStack(alignment: .leading, spacing: 5) {
                Text(i18n.t("本机显示名称", "Device Name"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.secondary)
                ReceiverNameField { controller.setAdvertisedName($0) }
                Text(i18n.t("在主电脑的“可用设备”列表中显示的名称",
                            "How this Mac appears in the sender's Devices list"))
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
            }

            DuoDivider()
            DuoToggleRow(i18n.t("登录时自动启动", "Launch at Login"), isOn: $controller.launchAtLogin)
            DuoDivider()
            DuoToggleRow(i18n.t("连接时自动全屏", "Auto Enter Full Screen"), isOn: $controller.autoFullscreen)
            DuoDivider()
            DuoToggleRow(
                i18n.t("播放主电脑声音", "Play Audio from Mac"),
                subtitle: i18n.t("通过本机扬声器输出主电脑系统音频", "Output the sending Mac's audio here"),
                isOn: $controller.playAudio
            )
            DuoDivider()
            DuoToggleRow(
                i18n.t("性能监控浮层", "Performance Overlay"),
                subtitle: i18n.t("在画面底部显示帧率、码率与端到端延迟", "Show FPS, bitrate & latency HUD"),
                isOn: $showAnalytics
            )
        }

        // 3. Fast Thunderbolt Card
        if tb.status != .unavailable {
            DuoSectionTitle(i18n.t("雷电加速", "Thunderbolt"), systemImage: "bolt.horizontal")
            DuoCard {
                ThunderboltBridgeRow()
            }
        }

        // 4. Quick Connection Guide
        DuoSectionTitle(i18n.t("使用说明", "How to Connect"), systemImage: "info.circle")
        DuoCard(padding: 12) {
            guideStep("1", i18n.t("在主电脑上打开 MacDuo，两台 Mac 处于同一 Wi-Fi 或直连雷电线。",
                                  "Open MacDuo on your primary Mac over the same Wi-Fi or a Thunderbolt cable."))
            guideStep("2", i18n.t("在主电脑设备列表中点击本机右侧的“连接”按钮。",
                                  "Click Connect next to this Mac in the Devices list."))
            guideStep("3", i18n.t("画面将自动在本机全屏展开，插雷电线自动享 5K 60帧模式。",
                                  "The display opens here automatically — Thunderbolt enables 5K 60fps mode."))
        }
    }

    private func guideStep(_ num: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Text(num)
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(.white)
                .frame(width: 17, height: 17)
                .background(Circle().fill(DuoTheme.brandGradient))
            Text(text)
                .font(.system(size: 11.5))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Live state of the running receiver: connection, stream format, and any
/// compatibility signal from the connected Mac.
private struct ReceiverStatusSection: View {
    @ObservedObject var receiver: StreamReceiver
    @ObservedObject private var i18n = AppLocalization.shared
    let controller: ReceiverController

    var body: some View {
        DuoCard {
            HStack(alignment: .center, spacing: 10) {
                Circle()
                    .fill(receiver.connected ? Color.green : Color.orange)
                    .frame(width: 9, height: 9)
                    .shadow(color: (receiver.connected ? Color.green : Color.orange).opacity(0.55), radius: 4)
                VStack(alignment: .leading, spacing: 2) {
                    Text(receiver.connected
                         ? i18n.t("已连接主电脑", "Connected")
                         : i18n.t("等待主电脑连接…", "Waiting for a Mac…"))
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(receiver.connected || receiver.status != "Ready to connect"
                         ? i18n.localizedStatus(receiver.status)
                         : i18n.t("正在监听 9000 端口", "Listening on port 9000"))
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                Spacer()
                if controller.streaming {
                    Button(i18n.t("显示画面", "Show Window")) { controller.showWindow() }
                        .buttonStyle(DuoButtonStyle(.primary, compact: true))
                        .help(i18n.t("重新呼出画面窗口（传输不中断）", "Bring the video window back"))
                }
            }

            if receiver.videoSize != .zero || receiver.receivingAudio {
                DuoDivider()
                HStack(spacing: 8) {
                    if receiver.videoSize != .zero {
                        DuoBadge(
                            "\(Int(receiver.videoSize.width))×\(Int(receiver.videoSize.height)) · \(receiver.fps) fps",
                            icon: "display",
                            color: DuoTheme.accentStart
                        )
                    }
                    if receiver.receivingAudio {
                        DuoBadge(
                            i18n.t("48kHz 音频", "48kHz Audio"),
                            icon: "speaker.wave.2.fill",
                            color: DuoTheme.accentEnd
                        )
                    }
                    Spacer()
                }
            }

            if let message = peerMessage {
                DuoDivider()
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundColor(.orange)
            }
        }
    }

    private var peerMessage: String? {
        switch receiver.peerSignal {
        case let .updateReceiver(message, _): return message
        case let .updateMac(message): return message
        case nil: return nil
        }
    }
}

/// Styled device-name field kept isolated from high-frequency receiver updates.
private struct ReceiverNameField: View {
    @AppStorage("receiverName") private var name = Host.current().localizedName ?? "Mac"
    @ObservedObject private var i18n = AppLocalization.shared
    let onChange: (String) -> Void

    var body: some View {
        TextField(i18n.t("输入设备名称", "Device Name"), text: $name)
            .textFieldStyle(.plain)
            .font(.system(size: 12.5, weight: .medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(DuoTheme.subtleFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
            )
            .onChange(of: name, perform: onChange)
    }
}
