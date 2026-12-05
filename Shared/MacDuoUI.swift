#if os(macOS)
import AppKit
import SwiftUI

/// Modern MacDuo visual design tokens & reusable macOS 12+ components
/// (matching the sky-blue → mint-teal MacDuo brand palette).
enum DuoTheme {
    static let accentStart = Color(red: 0.114, green: 0.549, blue: 0.973)  // #1D8CF8
    static let accentEnd   = Color(red: 0.133, green: 0.827, blue: 0.659)  // #22D3A8

    static var brandGradient: LinearGradient {
        LinearGradient(colors: [accentStart, accentEnd],
                       startPoint: .topLeading,
                       endPoint: .bottomTrailing)
    }

    static var horizontalBrandGradient: LinearGradient {
        LinearGradient(colors: [accentStart, accentEnd],
                       startPoint: .leading,
                       endPoint: .trailing)
    }

    static var windowBackground: Color {
        Color(nsColor: .windowBackgroundColor)
    }

    static var cardBackground: Color {
        Color(nsColor: .controlBackgroundColor).opacity(0.72)
    }

    static var cardBorder: Color {
        Color.primary.opacity(0.08)
    }

    static var subtleFill: Color {
        Color.primary.opacity(0.055)
    }

    static var subtleHoverFill: Color {
        Color.primary.opacity(0.10)
    }
}

/// Elevated glass-inspired card container with crisp hairline border.
struct DuoCard<Content: View>: View {
    let padding: CGFloat
    @ViewBuilder let content: () -> Content

    init(padding: CGFloat = 14, @ViewBuilder content: @escaping () -> Content) {
        self.padding = padding
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            content()
        }
        .padding(padding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(DuoTheme.cardBackground)
                .shadow(color: Color.black.opacity(0.05), radius: 6, x: 0, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(DuoTheme.cardBorder, lineWidth: 0.75)
        )
    }
}

/// Compact section header placed above each card.
struct DuoSectionTitle: View {
    let title: String
    let systemImage: String?

    init(_ title: String, systemImage: String? = nil) {
        self.title = title
        self.systemImage = systemImage
    }

    var body: some View {
        HStack(spacing: 5) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(.secondary)
            }
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
    }
}

/// Subtle horizontal hairline divider inside cards.
struct DuoDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.07))
            .frame(height: 0.75)
    }
}

/// Modern pill button styles (Primary brand gradient, Secondary frosted pill,
/// Soft destructive rose pill, and Compact icon pill).
enum DuoButtonTone {
    case primary
    case secondary
    case destructive
    case ghost
}

struct DuoButtonStyle: ButtonStyle {
    let tone: DuoButtonTone
    let compact: Bool
    @State private var hovering = false

    init(_ tone: DuoButtonTone = .secondary, compact: Bool = false) {
        self.tone = tone
        self.compact = compact
    }

    func makeBody(configuration: Configuration) -> some View {
        DuoButtonContent(configuration: configuration, tone: tone, compact: compact)
    }
}

private struct DuoButtonContent: View {
    let configuration: ButtonStyle.Configuration
    let tone: DuoButtonTone
    let compact: Bool
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        configuration.label
            .font(.system(size: compact ? 11.5 : 12, weight: .medium))
            .foregroundColor(foreground)
            .padding(.horizontal, compact ? 9 : 12)
            .padding(.vertical, compact ? 4.5 : 6)
            .background(background)
            .overlay(border)
            .clipShape(Capsule())
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .opacity(isEnabled ? 1.0 : 0.45)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.14), value: hovering)
            .onHover { hovering = $0 }
    }

    private var foreground: Color {
        switch tone {
        case .primary: return .white
        case .secondary: return .primary
        case .destructive: return Color(red: 0.90, green: 0.25, blue: 0.28)
        case .ghost: return .secondary
        }
    }

    @ViewBuilder
    private var background: some View {
        switch tone {
        case .primary:
            DuoTheme.horizontalBrandGradient
                .brightness(hovering ? 0.05 : 0)
        case .secondary:
            Capsule()
                .fill(hovering ? DuoTheme.subtleHoverFill : DuoTheme.subtleFill)
        case .destructive:
            Capsule()
                .fill(Color.red.opacity(hovering ? 0.18 : 0.11))
        case .ghost:
            Capsule()
                .fill(hovering ? DuoTheme.subtleFill : Color.clear)
        }
    }

    @ViewBuilder
    private var border: some View {
        switch tone {
        case .primary:
            Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.6)
        case .secondary:
            Capsule().strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.6)
        case .destructive:
            Capsule().strokeBorder(Color.red.opacity(0.20), lineWidth: 0.6)
        case .ghost:
            EmptyView()
        }
    }
}

/// Circular icon button for compact toolbar/row actions (power, zoom, screensaver).
struct DuoIconButtonStyle: ButtonStyle {
    let size: CGFloat
    init(size: CGFloat = 26) { self.size = size }

    func makeBody(configuration: Configuration) -> some View {
        DuoIconButtonContent(configuration: configuration, size: size)
    }
}

private struct DuoIconButtonContent: View {
    let configuration: ButtonStyle.Configuration
    let size: CGFloat
    @State private var hovering = false

    var body: some View {
        configuration.label
            .font(.system(size: 11.5, weight: .medium))
            .foregroundColor(hovering ? .primary : .secondary)
            .frame(width: size, height: size)
            .background(
                Circle()
                    .fill(hovering ? DuoTheme.subtleHoverFill : DuoTheme.subtleFill)
            )
            .overlay(
                Circle()
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6)
            )
            .scaleEffect(configuration.isPressed ? 0.92 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.14), value: hovering)
            .onHover { hovering = $0 }
    }
}

/// Apple Control Center-inspired sleek pill slider with smooth brand gradient
/// fill and tactile white thumb. Works on macOS 12+.
struct DuoSlider: View {
    @Binding var value: Double
    var onEditingChanged: (Bool) -> Void = { _ in }
    @State private var hovering = false
    @State private var dragging = false

    private let trackHeight: CGFloat = 6
    private let thumbSize: CGFloat = 15

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, thumbSize)
            let usable = max(width - thumbSize, 1)
            let clamped = min(max(value, 0), 1)
            let thumbX = clamped * usable

            ZStack(alignment: .leading) {
                // Background track
                Capsule()
                    .fill(Color.primary.opacity(0.11))
                    .frame(height: trackHeight)

                // Active filled track
                Capsule()
                    .fill(DuoTheme.horizontalBrandGradient)
                    .frame(width: max(trackHeight, thumbX + thumbSize * 0.5), height: trackHeight)

                // Floating tactile thumb
                Circle()
                    .fill(Color.white)
                    .frame(width: thumbSize, height: thumbSize)
                    .shadow(color: Color.black.opacity(dragging ? 0.28 : 0.18),
                            radius: dragging ? 4 : 2.5, x: 0, y: 1)
                    .overlay(
                        Circle()
                            .strokeBorder(Color.black.opacity(0.08), lineWidth: 0.5)
                    )
                    .scaleEffect(dragging ? 1.12 : (hovering ? 1.06 : 1.0))
                    .offset(x: thumbX)
                    .animation(.easeOut(duration: 0.12), value: dragging)
                    .animation(.easeOut(duration: 0.12), value: hovering)
            }
            .frame(height: 20)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        if !dragging {
                            dragging = true
                            onEditingChanged(true)
                        }
                        let raw = (gesture.location.x - thumbSize * 0.5) / usable
                        value = min(max(raw, 0), 1)
                    }
                    .onEnded { gesture in
                        let raw = (gesture.location.x - thumbSize * 0.5) / usable
                        value = min(max(raw, 0), 1)
                        dragging = false
                        onEditingChanged(false)
                    }
            )
        }
        .frame(height: 20)
    }
}

/// Modern pill-based segmented selector with crisp elevated active tab.
struct DuoSegmentedPicker<SelectionValue: Hashable>: View {
    struct Option: Identifiable {
        let value: SelectionValue
        let title: String
        let icon: String?
        var id: SelectionValue { value }

        init(_ value: SelectionValue, title: String, icon: String? = nil) {
            self.value = value
            self.title = title
            self.icon = icon
        }
    }

    @Binding var selection: SelectionValue
    let options: [Option]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(options) { option in
                let active = selection == option.value
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        selection = option.value
                    }
                } label: {
                    HStack(spacing: 4) {
                        if let icon = option.icon {
                            Image(systemName: icon)
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        Text(option.title)
                            .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                            .lineLimit(1)
                    }
                    .foregroundColor(active ? .primary : .secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .padding(.horizontal, 6)
                    .background(
                        Group {
                            if active {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color(nsColor: .controlBackgroundColor))
                                    .shadow(color: Color.black.opacity(0.09), radius: 2.5, x: 0, y: 1)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
                                    )
                            }
                        }
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(DuoTheme.subtleFill)
        )
    }
}

/// Small tinted pill badge (e.g. "有线", "5120×2880 · 60fps", "已加速").
struct DuoBadge: View {
    let text: String
    let icon: String?
    let color: Color

    init(_ text: String, icon: String? = nil, color: Color = DuoTheme.accentStart) {
        self.text = text
        self.icon = icon
        self.color = color
    }

    var body: some View {
        HStack(spacing: 3.5) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 9.5, weight: .semibold))
            }
            Text(text)
                .font(.system(size: 10.5, weight: .medium))
        }
        .foregroundColor(color)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(
            Capsule().fill(color.opacity(0.13))
        )
    }
}

/// Universal globe pill switcher in the header so non-Chinese users spot it at a glance.
struct DuoLanguagePill: View {
    @ObservedObject private var i18n = AppLocalization.shared

    var body: some View {
        Menu {
            ForEach(AppLanguage.allCases) { lang in
                Button {
                    i18n.language = lang
                } label: {
                    if i18n.language == lang {
                        Label(lang.displayName, systemImage: "checkmark")
                    } else {
                        Text(lang.displayName)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "globe")
                    .font(.system(size: 11, weight: .medium))
                Text(i18n.isChinese ? "中文" : "EN")
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundColor(.primary.opacity(0.82))
            .padding(.horizontal, 9)
            .padding(.vertical, 4.5)
            .background(Capsule().fill(DuoTheme.subtleFill))
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.6))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("语言 / Language")
    }
}

/// Clean toggle row inside a DuoCard.
struct DuoToggleRow: View {
    let title: String
    let subtitle: String?
    @Binding var isOn: Bool

    init(_ title: String, subtitle: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.subtitle = subtitle
        self._isOn = isOn
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}
#endif
