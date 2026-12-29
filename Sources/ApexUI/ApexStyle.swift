import SwiftUI
import AppKit
import ApexCore

@MainActor
public enum ApexStyle {
    public static var systemColorScheme: ColorScheme?
    private static func makeDynamicSystemColor(lightHex: String, darkHex: String) -> Color {
        let lightNS = NSColor(Color(hex: lightHex) ?? .primary)
        let darkNS = NSColor(Color(hex: darkHex) ?? .primary)
        let nsColor = NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark ? darkNS : lightNS
        }
        return Color(nsColor: nsColor)
    }

    private static let systemAccentColor = makeDynamicSystemColor(
        lightHex: TerminalThemePreset.nativeLight.palette.accent,
        darkHex: TerminalThemePreset.modern.palette.accent
    )
    private static let systemBorderColor = makeDynamicSystemColor(
        lightHex: TerminalThemePreset.nativeLight.palette.border,
        darkHex: TerminalThemePreset.modern.palette.border
    )
    private static let systemSuccessColor = makeDynamicSystemColor(
        lightHex: TerminalThemePreset.nativeLight.palette.success,
        darkHex: TerminalThemePreset.modern.palette.success
    )
    private static let systemWarningColor = makeDynamicSystemColor(
        lightHex: TerminalThemePreset.nativeLight.palette.warning,
        darkHex: TerminalThemePreset.modern.palette.warning
    )
    private static let systemErrorColor = makeDynamicSystemColor(
        lightHex: TerminalThemePreset.nativeLight.palette.error,
        darkHex: TerminalThemePreset.modern.palette.error
    )
    private static let systemSelectionColor = makeDynamicSystemColor(
        lightHex: TerminalThemePreset.nativeLight.palette.selection,
        darkHex: TerminalThemePreset.modern.palette.selection
    )
    private static let systemButtonAccentColor = makeDynamicSystemColor(
        lightHex: ThemePalette.readable(TerminalThemePreset.nativeLight.palette.accent, on: ["#FFFFFF"]),
        darkHex: ThemePalette.readable(TerminalThemePreset.modern.palette.accent, on: ["#FFFFFF"])
    )

    public static var accent: Color { AppSettings.shared.followsSystemAppearance ? systemAccentColor : color(AppSettings.shared.themePreset.palette.accent) }
    public static var surface: Color { AppSettings.shared.followsSystemAppearance ? Color(nsColor: .windowBackgroundColor) : color(AppSettings.shared.themePreset.palette.surface) }
    public static var subtleSurface: Color { AppSettings.shared.followsSystemAppearance ? Color(nsColor: .controlBackgroundColor) : color(AppSettings.shared.themePreset.palette.sidebar) }
    public static var primary: Color { AppSettings.shared.followsSystemAppearance ? .primary : color(AppSettings.shared.themePreset.palette.foreground) }
    public static var secondary: Color { AppSettings.shared.followsSystemAppearance ? .secondary : color(AppSettings.shared.themePreset.palette.secondary) }
    public static var border: Color { AppSettings.shared.followsSystemAppearance ? systemBorderColor : color(AppSettings.shared.themePreset.palette.border) }
    public static var success: Color { AppSettings.shared.followsSystemAppearance ? systemSuccessColor : color(AppSettings.shared.themePreset.palette.success) }
    public static var warning: Color { AppSettings.shared.followsSystemAppearance ? systemWarningColor : color(AppSettings.shared.themePreset.palette.warning) }
    public static var error: Color { AppSettings.shared.followsSystemAppearance ? systemErrorColor : color(AppSettings.shared.themePreset.palette.error) }
    public static var buttonAccent: Color {
        AppSettings.shared.followsSystemAppearance
            ? systemButtonAccentColor
            : color(ThemePalette.readable(AppSettings.shared.themePreset.palette.accent, on: ["#FFFFFF"]))
    }
    public static var selection: Color { AppSettings.shared.followsSystemAppearance ? systemSelectionColor : color(AppSettings.shared.themePreset.palette.selection) }
    
    // MARK: - Spacing Grid (4pt / 8pt standard system)
    public static let sMicro: CGFloat = 2
    public static let s1: CGFloat = 4
    public static let sCompact: CGFloat = 6
    public static let s2: CGFloat = 8
    public static let sRow: CGFloat = 10
    public static let s3: CGFloat = 12
    public static let s4: CGFloat = 16  // Standard page & component horizontal axis padding
    public static let s5: CGFloat = 20
    public static let s6: CGFloat = 24

    // MARK: - Fluid Spring Animations
    public static let springDefault = Animation.spring(response: 0.32, dampingFraction: 0.80)
    public static let springSnappy = Animation.spring(response: 0.24, dampingFraction: 0.76)
    public static let springSmooth = Animation.spring(response: 0.38, dampingFraction: 0.85)
    public static let hoverTransition = Animation.easeInOut(duration: 0.14)

    // MARK: - Corner Radii
    public static let badgeRadius: CGFloat = 4
    public static let controlRadius: CGFloat = 6
    public static let cardRadius: CGFloat = 8
    public static let radius: CGFloat = 10
    public static let panelRadius: CGFloat = 12

    // MARK: - Window Layout & Half-Screen Tiling Metrics
    public static let minWindowWidth: CGFloat = 600
    public static let minWindowHeight: CGFloat = 400
    public static let defaultWindowWidth: CGFloat = 1000
    public static let defaultWindowHeight: CGFloat = 680
    public static let minSidebarWidth: CGFloat = 200
    public static let idealSidebarWidth: CGFloat = 252
    public static let maxSidebarWidth: CGFloat = 300

    // MARK: - Scaled Interface Typography
    public static var uiFontScale: UIFontScale { AppSettings.shared.uiFontScale }
    public static var uiFontScaleMultiplier: CGFloat { AppSettings.shared.uiFontScale.multiplier }

    public static func scaledSize(_ baseSize: CGFloat, scale: UIFontScale? = nil) -> CGFloat {
        (scale ?? AppSettings.shared.uiFontScale).scaledSize(baseSize)
    }

    public static func scaledFont(
        size: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default,
        scale: UIFontScale? = nil
    ) -> Font {
        .system(size: scaledSize(size, scale: scale), weight: weight, design: design)
    }

    public static func scaledNSFont(
        size: CGFloat,
        weight: NSFont.Weight = .regular,
        monospaced: Bool = false,
        scale: UIFontScale? = nil
    ) -> NSFont {
        let pointSize = scaledSize(size, scale: scale)
        return monospaced
            ? NSFont.monospacedSystemFont(ofSize: pointSize, weight: weight)
            : NSFont.systemFont(ofSize: pointSize, weight: weight)
    }

    public static var titleFont: Font { scaledFont(size: 16, weight: .semibold) }
    public static var headlineFont: Font { scaledFont(size: 13.5, weight: .semibold) }
    public static var bodyFont: Font { scaledFont(size: 13, weight: .regular) }
    public static var calloutFont: Font { scaledFont(size: 12, weight: .medium) }
    public static var subheadlineFont: Font { scaledFont(size: 12, weight: .regular) }
    public static var captionFont: Font { scaledFont(size: 11, weight: .regular) }
    public static var caption2Font: Font { scaledFont(size: 10, weight: .regular) }
    public static var monoCaptionFont: Font { scaledFont(size: 11, weight: .regular, design: .monospaced) }
    public static var badgeFont: Font { scaledFont(size: 9.5, weight: .bold) }

    private static func color(_ hex: String) -> Color { Color(hex: hex) ?? .primary }
}

public extension View {
    func apexHeaderIcon(compact: Bool = false) -> some View {
        let edge: CGFloat = compact ? 28 : 36
        let tile = RoundedRectangle(cornerRadius: compact ? ApexStyle.cardRadius : ApexStyle.radius, style: .continuous)
        return self.font(.system(size: compact ? 14 : 18, weight: .medium))
            .foregroundStyle(ApexStyle.accent)
            .frame(width: edge, height: edge)
            .background(ApexStyle.accent.opacity(0.10), in: tile)
            .overlay(tile.strokeBorder(ApexStyle.accent.opacity(0.14), lineWidth: 0.75))
            .accessibilityHidden(true)
    }

    func apexHeaderTitle() -> some View {
        font(ApexStyle.titleFont)
            .foregroundStyle(ApexStyle.primary)
            .lineLimit(2)
            .truncationMode(.middle)
    }

    func apexTheme() -> some View { modifier(ApexThemeModifier()) }
    func apexProminentButton() -> some View { modifier(ApexProminentModifier()) }
    func apexPanel() -> some View {
        self.background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: ApexStyle.radius))
            .overlay { RoundedRectangle(cornerRadius: ApexStyle.radius).stroke(ApexStyle.border, lineWidth: 1) }
    }
    
    func apexGlassCard(
        cornerRadius: CGFloat = ApexStyle.radius,
        material: Material = .regularMaterial,
        borderColor: Color? = nil,
        shadowRadius: CGFloat = 8
    ) -> some View {
        modifier(ApexGlassCardModifier(cornerRadius: cornerRadius, material: material, borderColor: borderColor, shadowRadius: shadowRadius))
    }
    
    func apexKeycap() -> some View {
        self.font(ApexStyle.scaledFont(size: 10, weight: .regular, design: .monospaced))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(ApexStyle.subtleSurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(ApexStyle.border.opacity(0.6), lineWidth: 0.75)
                    )
                    .shadow(color: Color.black.opacity(0.04), radius: 1, x: 0, y: 1)
            )
            .foregroundColor(ApexStyle.secondary)
    }
}

public struct ApexGlassCardModifier: ViewModifier {
    public var cornerRadius: CGFloat
    public var material: Material
    public var borderColor: Color?
    public var shadowRadius: CGFloat
    
    public init(
        cornerRadius: CGFloat = ApexStyle.radius,
        material: Material = .regularMaterial,
        borderColor: Color? = nil,
        shadowRadius: CGFloat = 8
    ) {
        self.cornerRadius = cornerRadius
        self.material = material
        self.borderColor = borderColor
        self.shadowRadius = shadowRadius
    }
    
    public func body(content: Content) -> some View {
        content
            .background(ApexStyle.surface.opacity(0.80))
            .background(material, in: RoundedRectangle(cornerRadius: cornerRadius))
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .stroke(borderColor ?? ApexStyle.border.opacity(0.55), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.06), radius: shadowRadius, x: 0, y: shadowRadius > 0 ? 2 : 0)
    }
}

/// Standardized tactile icon button conforming to macOS Liquid Class HIG
public struct ApexIconButton: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    let icon: String
    let label: String?
    let size: CGFloat
    let iconSize: CGFloat
    let isSelected: Bool
    let tint: Color?
    let action: () -> Void
    
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false
    
    public init(
        icon: String,
        label: String? = nil,
        size: CGFloat = 26,
        iconSize: CGFloat = 11,
        isSelected: Bool = false,
        tint: Color? = nil,
        action: @escaping () -> Void
    ) {
        self.icon = icon
        self.label = label
        self.size = size
        self.iconSize = iconSize
        self.isSelected = isSelected
        self.tint = tint
        self.action = action
    }

    private var activeHover: Bool { isHovered && isEnabled }
    
    private var effectiveColor: Color {
        if let tint = tint {
            return activeHover ? tint : tint.opacity(0.85)
        }
        return isSelected ? ApexStyle.accent : (activeHover ? ApexStyle.primary : ApexStyle.secondary)
    }
    
    public var body: some View {
        Button(action: action) {
            ZStack {
                let activeTint = tint ?? (isSelected ? ApexStyle.accent : ApexStyle.primary)
                RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                    .fill(isSelected ? activeTint.opacity(0.18) : (activeHover ? activeTint.opacity(0.08) : Color.clear))
                    .overlay(
                        RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                            .stroke(isSelected ? activeTint.opacity(0.35) : (activeHover ? (tint?.opacity(0.3) ?? ApexStyle.border.opacity(0.4)) : Color.clear), lineWidth: 0.75)
                    )
                
                Image(systemName: icon)
                    .font(.system(size: iconSize, weight: isSelected ? .semibold : .medium))
                    .foregroundColor(effectiveColor)
            }
            .frame(width: size, height: size)
            .opacity(isEnabled ? 1.0 : 0.45)
            .animation(ApexStyle.hoverTransition, value: activeHover)
            .animation(ApexStyle.hoverTransition, value: isSelected)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .help(label ?? "")
        .apexAccessibilityLabel(label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Tactile pill button with smooth spring selection indicator and hover lift
public struct ApexPillButton: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    let title: String
    let icon: String?
    let isSelected: Bool
    let count: Int?
    let action: () -> Void
    
    @State private var isHovered = false
    
    public init(
        title: String,
        icon: String? = nil,
        isSelected: Bool = false,
        count: Int? = nil,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.icon = icon
        self.isSelected = isSelected
        self.count = count
        self.action = action
    }
    
    public var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let icon = icon {
                    Image(systemName: icon)
                        .font(ApexStyle.scaledFont(size: 10, weight: .semibold))
                }
                Text(title)
                    .font(ApexStyle.scaledFont(size: 11, weight: isSelected ? .semibold : .medium))
                    .lineLimit(1)
                
                if let count = count {
                    Text("\(count)")
                        .font(ApexStyle.scaledFont(size: 9, weight: .bold))
                        .monospacedDigit()
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(isSelected ? ApexStyle.accent.opacity(0.2) : ApexStyle.subtleSurface, in: Capsule())
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(isSelected ? ApexStyle.accent.opacity(0.12) : (isHovered ? ApexStyle.primary.opacity(0.06) : ApexStyle.surface.opacity(0.6)))
            )
            .overlay(
                Capsule()
                    .stroke(isSelected ? ApexStyle.accent.opacity(0.4) : (isHovered ? ApexStyle.border : ApexStyle.border.opacity(0.5)), lineWidth: 0.75)
            )
            .foregroundColor(isSelected ? ApexStyle.accent : (isHovered ? ApexStyle.primary : ApexStyle.secondary))
            .animation(ApexStyle.springSnappy, value: isSelected)
            .animation(ApexStyle.hoverTransition, value: isHovered)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

/// Standardized tactile action button for list rows, card views, modals, and toolbars conforming to macOS Liquid Class HIG
public struct ApexActionButton: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    let title: String
    let icon: String?
    let tint: Color
    let size: ControlSize
    let isProminent: Bool
    let isLoading: Bool
    let action: () -> Void
    
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false
    
    public init(
        _ title: String,
        icon: String? = nil,
        tint: Color = ApexStyle.accent,
        size: ControlSize = .small,
        isProminent: Bool = false,
        isLoading: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.icon = icon
        self.tint = tint
        self.size = size
        self.isProminent = isProminent
        self.isLoading = isLoading
        self.action = action
    }
    
    private var isActiveHover: Bool { isHovered && isEnabled }

    /// Prominent buttons carry white text, so the theme accent (pastel in many dark themes,
    /// e.g. Everforest or Nord) is swapped for its white-readable variant, matching
    /// `apexProminentButton()`. Explicit semantic tints are used as given.
    private var prominentTint: Color {
        tint == ApexStyle.accent ? ApexStyle.buttonAccent : tint
    }

    /// White unless the fill is too light for it (WCAG 4.5:1), e.g. pastel success/warning tints.
    /// Disabled prominent buttons switch to muted secondary ink on a neutral disabled surface.
    private var prominentForeground: Color {
        guard isEnabled else { return ApexStyle.secondary }
        guard let rgb = NSColor(prominentTint).usingColorSpace(.sRGB) else { return .white }
        func channel(_ c: CGFloat) -> Double {
            let v = Double(c)
            return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * channel(rgb.redComponent) + 0.7152 * channel(rgb.greenComponent) + 0.0722 * channel(rgb.blueComponent)
        let contrastWithWhite = 1.05 / (luminance + 0.05)
        return contrastWithWhite >= 4.5 ? .white : Color.black.opacity(0.85)
    }

    private var fillColor: Color {
        if !isEnabled {
            return ApexStyle.primary.opacity(isProminent ? 0.07 : 0.04)
        }
        if isProminent { return isActiveHover ? prominentTint.opacity(0.88) : prominentTint }
        return ApexStyle.primary.opacity(isActiveHover ? 0.09 : 0.045)
    }

    private var strokeColor: Color {
        if !isEnabled {
            return ApexStyle.border.opacity(0.75)
        }
        if isProminent { return Color.white.opacity(isActiveHover ? 0.35 : 0.15) }
        return ApexStyle.primary.opacity(isActiveHover ? 0.20 : 0.11)
    }

    private var shadowColor: Color {
        guard isEnabled else { return Color.clear }
        return isProminent ? Color.black.opacity(isActiveHover ? 0.14 : 0.08) : .clear
    }

    public var body: some View {
        Button(action: {
            if !isLoading && isEnabled {
                action()
            }
        }) {
            HStack(spacing: size == .small ? 4 : 6) {
                if isLoading {
                    ApexMiniSpinner(
                        size: size == .small ? 10 : 12,
                        lineWidth: size == .small ? 1.5 : 1.75,
                        tint: isProminent ? prominentForeground : tint
                    )
                } else if let icon = icon {
                    Image(systemName: icon)
                        .font(ApexStyle.scaledFont(size: size == .small ? 9.5 : 12, weight: .semibold))
                }
                Text(title)
                    .font(ApexStyle.scaledFont(size: size == .small ? 11 : 12.5, weight: isProminent ? .semibold : .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, size == .small ? 9 : 13)
            .padding(.vertical, size == .small ? 3 : 5)
            .frame(minHeight: size == .small ? 24 : 30)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: ApexStyle.controlRadius).fill(fillColor))
            .overlay(RoundedRectangle(cornerRadius: ApexStyle.controlRadius).stroke(strokeColor, lineWidth: 0.75))
            .foregroundColor(isProminent ? prominentForeground : tint)
            .shadow(color: shadowColor, radius: 2, x: 0, y: 1)
            .opacity(isEnabled ? 1 : 0.78)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled || isLoading)
        .onHover { hovering in
            if isEnabled {
                withAnimation(ApexStyle.hoverTransition) {
                    isHovered = hovering
                }
            } else {
                isHovered = false
            }
        }
    }
}

/// Clean two-column aligned form row for macOS grouped `Form` sections.
/// Prevents label wrapping, accidental URL link detection in labels, and trailing-aligned inputs.
public struct ApexFormFieldRow<Content: View>: View {
    public let label: String
    public let labelWidth: CGFloat
    public let alignment: VerticalAlignment
    private let content: Content

    public init(
        _ label: String,
        labelWidth: CGFloat = 112,
        alignment: VerticalAlignment = .center,
        @ViewBuilder content: () -> Content
    ) {
        self.label = label
        self.labelWidth = labelWidth
        self.alignment = alignment
        self.content = content()
    }

    public var body: some View {
        HStack(alignment: alignment, spacing: ApexStyle.s3) {
            Text(label)
                .font(ApexStyle.bodyFont)
                .foregroundStyle(ApexStyle.primary)
                .lineLimit(1)
                .frame(width: labelWidth, alignment: .leading)
                .padding(.top, alignment == .top ? 4 : 0)

            content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Grouped-form stepper row that keeps the monospaced numeric readout directly beside
/// the stepper controls at the trailing edge instead of letting the label float mid-row.
public struct ApexStepperRow: View {
    public let title: String
    public let valueText: String
    @Binding public var value: Int
    public let range: ClosedRange<Int>
    public let step: Int

    public init(
        _ title: String,
        valueText: String,
        value: Binding<Int>,
        in range: ClosedRange<Int>,
        step: Int = 1
    ) {
        self.title = title
        self.valueText = valueText
        self._value = value
        self.range = range
        self.step = step
    }

    public var body: some View {
        HStack(spacing: ApexStyle.s2) {
            Text(title)
                .foregroundStyle(ApexStyle.primary)

            Spacer(minLength: ApexStyle.s3)

            Text(valueText)
                .font(ApexStyle.bodyFont.monospacedDigit())
                .foregroundStyle(ApexStyle.primary)
                .frame(minWidth: 26, alignment: .center)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
                .overlay(
                    RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                        .stroke(ApexStyle.border.opacity(0.7), lineWidth: 0.75)
                )

            Stepper("", value: $value, in: range, step: step)
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel(title)
                .accessibilityValue(valueText)
        }
    }
}

/// Pure-SwiftUI Canvas-backed activity spinner with zero SwiftUI/CA repeatForever transactions.
/// Immune to macOS 27 AppKitProgressView constraint inversions and AnimatedRootSizeFeature leaks.
public struct ApexMiniSpinner: View {
    public let size: CGFloat
    public let lineWidth: CGFloat
    public let tint: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        size: CGFloat = 10,
        lineWidth: CGFloat = 1.5,
        tint: Color = ApexStyle.accent
    ) {
        self.size = size
        self.lineWidth = lineWidth
        self.tint = tint
    }

    public var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion)) { context in
            let elapsed = context.date.timeIntervalSinceReferenceDate
            let angleRadians = reduceMotion ? 0.0 : (elapsed.truncatingRemainder(dividingBy: 0.85) / 0.85) * 2.0 * .pi
            Canvas { ctx, canvasSize in
                let center = CGPoint(x: canvasSize.width * 0.5, y: canvasSize.height * 0.5)
                let radius = max(1, (min(canvasSize.width, canvasSize.height) - lineWidth) * 0.5)
                var track = Path()
                track.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
                ctx.stroke(track, with: .color(tint.opacity(0.22)), lineWidth: lineWidth)

                let start = Angle(radians: angleRadians - .pi * 0.5)
                let end = Angle(radians: angleRadians - .pi * 0.5 + .pi * 1.4)
                var arc = Path()
                arc.addArc(center: center, radius: radius, startAngle: start, endAngle: end, clockwise: false)
                ctx.stroke(arc, with: .color(tint), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            }
        }
        .frame(width: size, height: size)
        .fixedSize()
        .accessibilityHidden(true)
    }
}

/// Pure-SwiftUI Canvas-backed indeterminate linear progress capsule with zero repeatForever transactions.
public struct ApexIndeterminateProgressBar: View {
    public let tint: Color
    public let height: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(tint: Color = ApexStyle.accent, height: CGFloat = 5) {
        self.tint = tint
        self.height = height
    }

    public var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion)) { context in
            let elapsed = context.date.timeIntervalSinceReferenceDate
            let cycle = elapsed.truncatingRemainder(dividingBy: 2.2) / 2.2
            let pingPong = cycle <= 0.5 ? (cycle * 2.0) : ((1.0 - cycle) * 2.0)
            // Smoothstep ease-in-out curve
            let eased = pingPong * pingPong * (3.0 - 2.0 * pingPong)
            Canvas { ctx, canvasSize in
                let w = max(0, canvasSize.width)
                let h = max(1, canvasSize.height)
                let corner = h * 0.5
                let trackRect = CGRect(x: 0, y: 0, width: w, height: h)
                let trackPath = Path(roundedRect: trackRect, cornerRadius: corner)
                ctx.fill(trackPath, with: .color(ApexStyle.primary.opacity(0.08)))
                ctx.stroke(trackPath, with: .color(ApexStyle.border.opacity(0.45)), lineWidth: 0.5)

                guard w > 0 else { return }
                let barW = min(w, max(24, w * 0.34))
                let x = reduceMotion ? max(0, (w - barW) * 0.5) : ((w - barW) * eased)
                let barRect = CGRect(x: x, y: 0, width: barW, height: h)
                ctx.clip(to: trackPath)
                ctx.fill(Path(roundedRect: barRect, cornerRadius: corner), with: .color(tint))
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// Pure-SwiftUI determinate linear progress bar avoiding AppKit NSProgressIndicator faults on macOS 27+.
public struct ApexLinearProgressBar: View {
    public let value: Double
    public let tint: Color
    public let height: CGFloat

    public init(value: Double, tint: Color = ApexStyle.accent, height: CGFloat = 5) {
        self.value = value
        self.tint = tint
        self.height = height
    }

    public var body: some View {
        let clamped = min(1.0, max(0.0, value.isFinite ? value : 0.0))
        Canvas { ctx, canvasSize in
            let w = max(0, canvasSize.width)
            let h = max(1, canvasSize.height)
            let corner = h * 0.5
            let trackRect = CGRect(x: 0, y: 0, width: w, height: h)
            let trackPath = Path(roundedRect: trackRect, cornerRadius: corner)
            ctx.fill(trackPath, with: .color(ApexStyle.primary.opacity(0.08)))
            ctx.stroke(trackPath, with: .color(ApexStyle.border.opacity(0.45)), lineWidth: 0.5)

            if clamped > 0 && w > 0 {
                let fillW = max(h, w * clamped)
                ctx.clip(to: trackPath)
                ctx.fill(Path(roundedRect: CGRect(x: 0, y: 0, width: min(w, fillW), height: h), cornerRadius: corner), with: .color(tint))
            }
        }
        .frame(height: height)
    }
}

/// Standardized trigger view for native SwiftUI Menus adhering to macOS Liquid Class HIG
public struct ApexMenuTrigger: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    let icon: String
    let label: String?
    let size: CGFloat
    let iconSize: CGFloat
    let tint: Color?
    
    @State private var isHovered = false
    
    public init(
        icon: String,
        label: String? = nil,
        size: CGFloat = 24,
        iconSize: CGFloat = 11,
        tint: Color? = nil
    ) {
        self.icon = icon
        self.label = label
        self.size = size
        self.iconSize = iconSize
        self.tint = tint
    }
    
    public var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                .fill(isHovered ? ApexStyle.primary.opacity(0.08) : Color.clear)
                .overlay(
                    RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                        .stroke(isHovered ? ApexStyle.border.opacity(0.4) : Color.clear, lineWidth: 0.75)
                )
            
            Image(systemName: icon)
                .font(.system(size: iconSize, weight: .medium))
                .foregroundStyle(tint ?? (isHovered ? ApexStyle.primary : ApexStyle.secondary))
        }
        .frame(width: size, height: size)
        .animation(ApexStyle.hoverTransition, value: isHovered)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
        .help(label ?? "")
        .apexAccessibilityLabel(label)
    }
}

/// Tactile split divider handle with smooth hover expansion and accent glow conforming to macOS Liquid Class HIG
public struct ApexSplitDividerHandle: View {
    // The handle moves during layout. Measure translation in a fixed coordinate space.
    static var resizeGesture: DragGesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
    }

    // SwiftUI clears the preview even when the drag is cancelled without onEnded.
    static func resizeGesture(
        preview: GestureState<CGFloat?>,
        position: @escaping (CGSize) -> CGFloat,
        commit: @escaping (CGFloat) -> Void
    ) -> some Gesture {
        resizeGesture
            .updating(preview) { value, state, transaction in
                transaction.disablesAnimations = true
                state = position(value.translation)
            }
            .onEnded { commit(position($0.translation)) }
    }

    public let isVertical: Bool
    public let background: Color?
    
    @State private var isHovered = false
    
    public init(isVertical: Bool, background: Color? = nil) {
        self.isVertical = isVertical
        self.background = background
    }
    
    public var body: some View {
        Group {
            if isVertical {
                VStack {
                    Spacer()
                    Capsule()
                        .fill(isHovered ? ApexStyle.accent : ApexStyle.secondary.opacity(0.45))
                        .frame(width: 3, height: 30)
                        .shadow(color: isHovered ? ApexStyle.accent.opacity(0.5) : Color.clear, radius: 4)
                    Spacer()
                }
                .frame(width: 8)
            } else {
                HStack {
                    Spacer()
                    Capsule()
                        .fill(isHovered ? ApexStyle.accent : ApexStyle.secondary.opacity(0.45))
                        .frame(width: 34, height: 3)
                        .shadow(color: isHovered ? ApexStyle.accent.opacity(0.5) : Color.clear, radius: 4)
                    Spacer()
                }
                .frame(height: 8)
            }
        }
        .background(background ?? ApexStyle.surface)
        .contentShape(Rectangle())
        .animation(ApexStyle.hoverTransition, value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

private struct ApexThemeModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var settings = AppSettings.shared
    func body(content: Content) -> some View {
        content
            .apexDynamicTypeScale(settings.uiFontScale)
            .preferredColorScheme(settings.followsSystemAppearance ? nil : (settings.themePreset.isDark ? .dark : .light))
            .tint(ApexStyle.accent)
            .accentColor(ApexStyle.accent)
            .foregroundStyle(ApexStyle.primary)
            .background(ApexStyle.surface)
            .presentationBackground(ApexStyle.surface)
            .onAppear { syncSystemColorSchemeIfNeeded(colorScheme) }
            .onChange(of: colorScheme) { _, newScheme in
                syncSystemColorSchemeIfNeeded(newScheme)
            }
            .transaction { transaction in
                if reduceMotion { transaction.animation = nil }
            }
    }

    private func syncSystemColorSchemeIfNeeded(_ scheme: ColorScheme) {
        if settings.followsSystemAppearance, ApexStyle.systemColorScheme != scheme {
            ApexStyle.systemColorScheme = scheme
        }
    }
}

private struct ApexProminentModifier: ViewModifier {
    @ObservedObject private var settings = AppSettings.shared
    @Environment(\.isEnabled) private var isEnabled
    func body(content: Content) -> some View {
        content.buttonStyle(.borderedProminent)
            .tint(ApexStyle.buttonAccent)
            .foregroundStyle(isEnabled ? Color.white : ApexStyle.secondary)
    }
}

extension View {
    /// Icon-only controls must announce their purpose, not the SF Symbol description
    /// ("右上对角箭头"); `.help` alone only sets the tooltip.
    @ViewBuilder
    func apexAccessibilityLabel(_ label: String?) -> some View {
        if let label, !label.isEmpty {
            accessibilityLabel(label)
        } else {
            self
        }
    }

    @ViewBuilder
    func apexDynamicTypeScale(_ scale: UIFontScale) -> some View {
        if scale == .standard {
            self
        } else {
            self.dynamicTypeSize(scale.dynamicTypeSize)
        }
    }
}
