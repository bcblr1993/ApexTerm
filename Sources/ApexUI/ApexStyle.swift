import SwiftUI
import AppKit
import ApexCore

@MainActor
public enum ApexStyle {
    public static var systemColorScheme: ColorScheme?
    private static var palette: ThemePalette {
        if AppSettings.shared.followsSystemAppearance {
            let dark: Bool
            if let systemColorScheme {
                dark = (systemColorScheme == .dark)
            } else {
                dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            }
            return (dark ? TerminalThemePreset.modern : .nativeLight).palette
        }
        return AppSettings.shared.themePreset.palette
    }
    public static var accent: Color { color(palette.accent) }
    public static var surface: Color { AppSettings.shared.followsSystemAppearance ? Color(nsColor: .windowBackgroundColor) : color(palette.surface) }
    public static var subtleSurface: Color { AppSettings.shared.followsSystemAppearance ? Color(nsColor: .controlBackgroundColor) : color(palette.sidebar) }
    public static var primary: Color { AppSettings.shared.followsSystemAppearance ? .primary : color(palette.foreground) }
    public static var secondary: Color { AppSettings.shared.followsSystemAppearance ? .secondary : color(palette.secondary) }
    public static var border: Color { color(palette.border) }
    public static var success: Color { color(palette.success) }
    public static var warning: Color { color(palette.warning) }
    public static var error: Color { color(palette.error) }
    public static var buttonAccent: Color { color(ThemePalette.readable(palette.accent, on: ["#FFFFFF"])) }
    public static var selection: Color { color(palette.selection) }
    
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
    public static let idealSidebarWidth: CGFloat = 260
    public static let maxSidebarWidth: CGFloat = 360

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
            .scaleEffect(activeHover ? 1.04 : 1.0)
            .opacity(isEnabled ? 1.0 : 0.45)
            .animation(ApexStyle.springSnappy, value: activeHover)
            .animation(ApexStyle.springSnappy, value: isSelected)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(ApexStyle.hoverTransition) {
                isHovered = hovering
            }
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
                    .fill(isSelected ? ApexStyle.accent.opacity(0.18) : (isHovered ? ApexStyle.primary.opacity(0.06) : ApexStyle.surface.opacity(0.6)))
            )
            .overlay(
                Capsule()
                    .stroke(isSelected ? ApexStyle.accent.opacity(0.4) : (isHovered ? ApexStyle.border : ApexStyle.border.opacity(0.5)), lineWidth: 0.75)
            )
            .foregroundColor(isSelected ? ApexStyle.accent : (isHovered ? ApexStyle.primary : ApexStyle.secondary))
            .scaleEffect(isHovered ? 1.02 : 1.0)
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
    private var prominentForeground: Color {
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
        if isProminent { return isActiveHover ? prominentTint.opacity(0.88) : prominentTint }
        return tint.opacity(isActiveHover ? 0.18 : 0.10)
    }

    private var strokeColor: Color {
        if isProminent { return Color.white.opacity(isActiveHover ? 0.35 : 0.15) }
        return tint.opacity(isActiveHover ? 0.48 : 0.22)
    }

    private var shadowColor: Color {
        if isActiveHover { return isProminent ? prominentTint.opacity(0.35) : tint.opacity(0.18) }
        return isProminent ? prominentTint.opacity(0.18) : Color.clear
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
            .padding(.horizontal, size == .small ? 8 : 12)
            .padding(.vertical, size == .small ? 4 : 6.5)
            // Scoped animation: only these visual modifiers animate. A value-based implicit
            // animation would also animate the button's position, so a sheet whose save button
            // becomes enabled during its first layout made the button fly from center to bottom.
            .animation(ApexStyle.springSnappy) { content in
                content
                    .background(RoundedRectangle(cornerRadius: ApexStyle.controlRadius).fill(fillColor))
                    .overlay(RoundedRectangle(cornerRadius: ApexStyle.controlRadius).stroke(strokeColor, lineWidth: 0.75))
                    .foregroundColor(isProminent ? prominentForeground : tint)
                    .scaleEffect(isActiveHover ? 1.025 : 1.0)
                    .shadow(color: shadowColor, radius: isProminent ? 4 : 3, x: 0, y: 1)
                    .opacity(isEnabled ? 1.0 : 0.45)
            }
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled || isLoading)
        .onHover { hovering in
            if isEnabled {
                withAnimation(ApexStyle.hoverTransition) {
                    isHovered = hovering
                }
            }
        }
    }
}

/// Pure-SwiftUI mini activity spinner avoiding `AppKitPlatformViewHost<AppKitProgressView>`
/// constraint inversions caused by fractional `.scaleEffect` + `.fixedSize()` on macOS 27+.
public struct ApexMiniSpinner: View {
    public let size: CGFloat
    public let lineWidth: CGFloat
    public let tint: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isSpinning = false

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
        ZStack {
            Circle()
                .stroke(tint.opacity(0.22), lineWidth: lineWidth)
            Circle()
                .trim(from: 0.08, to: 0.78)
                .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                // Leaf-scoped animation: strictly rotates this Circle without attaching
                // a repeatForever animation to the enclosing sheet or toolbar transaction.
                .animation(
                    (!reduceMotion && isSpinning)
                        ? .linear(duration: 0.85).repeatForever(autoreverses: false)
                        : nil
                ) { content in
                    content.rotationEffect(.degrees(isSpinning ? 360 : 0))
                }
        }
        .frame(width: size, height: size)
        .onAppear {
            guard !reduceMotion else { return }
            DispatchQueue.main.async {
                isSpinning = true
            }
        }
        .onDisappear {
            isSpinning = false
        }
        .accessibilityHidden(true)
    }
}

/// Pure-SwiftUI indeterminate linear progress capsule avoiding AppKit linear ProgressView
/// height-constraint inversion faults on macOS 27+.
public struct ApexIndeterminateProgressBar: View {
    public let tint: Color
    public let height: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isAnimating = false

    public init(tint: Color = ApexStyle.accent, height: CGFloat = 5) {
        self.tint = tint
        self.height = height
    }

    public var body: some View {
        GeometryReader { geo in
            let w = max(0, geo.size.width)
            let barW = max(24, w * 0.34)
            let targetOffset = reduceMotion
                ? max(0, (w - barW) * 0.5)
                : (isAnimating ? 0.72 * w : -0.35 * w)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(ApexStyle.primary.opacity(0.08))
                    .overlay(
                        Capsule()
                            .stroke(ApexStyle.border.opacity(0.45), lineWidth: 0.5)
                    )
                Capsule()
                    .fill(tint)
                    .frame(width: min(w, barW))
                    // Leaf-scoped animation: isolates repeatForever strictly to the bar offset.
                    .animation(
                        (!reduceMotion && isAnimating)
                            ? .easeInOut(duration: 1.15).repeatForever(autoreverses: true)
                            : nil
                    ) { content in
                        content.offset(x: targetOffset)
                    }
            }
            .clipShape(Capsule())
        }
        .frame(height: height)
        .onAppear {
            guard !reduceMotion else { return }
            DispatchQueue.main.async {
                isAnimating = true
            }
        }
        .onDisappear {
            isAnimating = false
        }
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
        .scaleEffect(isHovered ? 1.04 : 1.0)
        .animation(ApexStyle.springSnappy, value: isHovered)
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(ApexStyle.hoverTransition) {
                isHovered = hovering
            }
        }
        .help(label ?? "")
        .apexAccessibilityLabel(label)
    }
}

/// Tactile split divider handle with smooth hover expansion and accent glow conforming to macOS Liquid Class HIG
public struct ApexSplitDividerHandle: View {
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
                        .frame(width: isHovered ? 4 : 3, height: isHovered ? 38 : 30)
                        .shadow(color: isHovered ? ApexStyle.accent.opacity(0.5) : Color.clear, radius: 4)
                    Spacer()
                }
                .frame(width: 8)
            } else {
                HStack {
                    Spacer()
                    Capsule()
                        .fill(isHovered ? ApexStyle.accent : ApexStyle.secondary.opacity(0.45))
                        .frame(width: isHovered ? 42 : 34, height: isHovered ? 4 : 3)
                        .shadow(color: isHovered ? ApexStyle.accent.opacity(0.5) : Color.clear, radius: 4)
                    Spacer()
                }
                .frame(height: 8)
            }
        }
        .background(background ?? ApexStyle.surface)
        .contentShape(Rectangle())
        .animation(ApexStyle.springSnappy, value: isHovered)
        .onHover { hovering in
            withAnimation(ApexStyle.hoverTransition) {
                isHovered = hovering
            }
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
