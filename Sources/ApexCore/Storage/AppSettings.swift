import Foundation
import AppKit
import SwiftUI
import Combine
import os

/// Terminal monospace font weight presets mapped cleanly to AppKit & SwiftUI weights
public enum TerminalFontWeight: String, Codable, CaseIterable, Identifiable, Sendable {
    case light = "light"
    case regular = "regular"
    case medium = "medium"
    case semibold = "semibold"
    case bold = "bold"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .light: return "细体"
        case .regular: return "标准"
        case .medium: return "中等"
        case .semibold: return "半粗"
        case .bold: return "粗体"
        }
    }

    public var englishName: String {
        switch self {
        case .light: return "Light"
        case .regular: return "Regular"
        case .medium: return "Medium"
        case .semibold: return "Semibold"
        case .bold: return "Bold"
        }
    }

    public var nsFontWeight: NSFont.Weight {
        switch self {
        case .light: return .light
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        }
    }

    public var swiftUIWeight: Font.Weight {
        switch self {
        case .light: return .light
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        }
    }

    private static func descriptorWeight(_ descriptor: NSFontDescriptor) -> CGFloat {
        let traits = (descriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any]) ?? [:]
        if let weight = traits[.weight] as? CGFloat {
            return weight
        }
        let symbolic = (traits[.symbolic] as? UInt32).map(NSFontDescriptor.SymbolicTraits.init(rawValue:)) ?? []
        return symbolic.contains(.bold) ? NSFont.Weight.bold.rawValue : NSFont.Weight.regular.rawValue
    }

    private static func descriptorSymbolicTraits(_ descriptor: NSFontDescriptor) -> NSFontDescriptor.SymbolicTraits {
        let traits = (descriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any]) ?? [:]
        return (traits[.symbolic] as? UInt32).map(NSFontDescriptor.SymbolicTraits.init(rawValue:)) ?? []
    }

    /// Resolves an `NSFont` for the given monospace family name, point size, and weight,
    /// gracefully falling back to the closest available face or system monospaced font.
    public func resolveFont(familyName: String, size: CGFloat) -> NSFont {
        let resolvedSize = (size.isFinite && size > 0) ? size : CGFloat(AppSettings.defaultTerminalFontSize)
        let trimmedFamily = familyName.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmedFamily.isEmpty || trimmedFamily == "SF Mono" || trimmedFamily == "System Monospaced" {
            return NSFont.monospacedSystemFont(ofSize: resolvedSize, weight: nsFontWeight)
        }

        let familyDescriptor = NSFontDescriptor(fontAttributes: [.family: trimmedFamily])
        let matches = familyDescriptor.matchingFontDescriptors(withMandatoryKeys: [.family])
        if !matches.isEmpty {
            let uprightMatches = matches.filter { !Self.descriptorSymbolicTraits($0).contains(.italic) }
            let candidates = uprightMatches.isEmpty ? matches : uprightMatches
            let targetWeight = nsFontWeight.rawValue

            let best = candidates.min { lhs, rhs in
                let lhsDelta = abs(Self.descriptorWeight(lhs) - targetWeight)
                let rhsDelta = abs(Self.descriptorWeight(rhs) - targetWeight)
                if abs(lhsDelta - rhsDelta) > 0.001 {
                    return lhsDelta < rhsDelta
                }
                let lhsCondensed = Self.descriptorSymbolicTraits(lhs).contains(.condensed) ? 1 : 0
                let rhsCondensed = Self.descriptorSymbolicTraits(rhs).contains(.condensed) ? 1 : 0
                return lhsCondensed < rhsCondensed
            }

            if let best, let font = NSFont(descriptor: best, size: resolvedSize) {
                if (self == .bold || self == .semibold) && Self.descriptorWeight(best) < 0.15 {
                    return NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
                }
                return font
            }
        }

        if let direct = NSFont(name: trimmedFamily, size: resolvedSize) {
            if self == .bold || self == .semibold {
                return NSFontManager.shared.convert(direct, toHaveTrait: .boldFontMask)
            }
            return direct
        }

        return NSFont.monospacedSystemFont(ofSize: resolvedSize, weight: nsFontWeight)
    }

    /// Resolves a visibly heavier bold variant for ANSI bold spans so bold text remains distinct
    /// even when the user picks a medium, semibold, or bold base weight.
    public func resolveBoldVariant(for baseFont: NSFont, familyName: String) -> NSFont {
        let resolvedSize = baseFont.pointSize
        let trimmedFamily = familyName.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmedFamily.isEmpty || trimmedFamily == "SF Mono" || trimmedFamily == "System Monospaced" {
            let boldWeight: NSFont.Weight
            switch self {
            case .light: boldWeight = .semibold
            case .regular, .medium: boldWeight = .bold
            case .semibold, .bold: boldWeight = .heavy
            }
            return NSFont.monospacedSystemFont(ofSize: resolvedSize, weight: boldWeight)
        }

        let converted = NSFontManager.shared.convert(baseFont, toHaveTrait: .boldFontMask)
        if converted.fontName != baseFont.fontName {
            return converted
        }

        let baseWeight = Self.descriptorWeight(baseFont.fontDescriptor)
        let familyDescriptor = NSFontDescriptor(fontAttributes: [.family: trimmedFamily])
        let matches = familyDescriptor.matchingFontDescriptors(withMandatoryKeys: [.family])
        let heavierUpright = matches.filter { descriptor in
            let symbolic = Self.descriptorSymbolicTraits(descriptor)
            return !symbolic.contains(.italic) && Self.descriptorWeight(descriptor) > baseWeight + 0.05
        }
        let targetBoldWeight: CGFloat = (self == .semibold || self == .bold) ? NSFont.Weight.heavy.rawValue : NSFont.Weight.bold.rawValue
        if let best = heavierUpright.min(by: {
            abs(Self.descriptorWeight($0) - targetBoldWeight) < abs(Self.descriptorWeight($1) - targetBoldWeight)
        }), let font = NSFont(descriptor: best, size: resolvedSize) {
            return font
        }
        return converted
    }
}

/// Global interface typography scale multiplier
public enum UIFontScale: String, Codable, CaseIterable, Identifiable, Sendable {
    case compact = "compact"
    case standard = "standard"
    case comfortable = "comfortable"
    case large = "large"

    public var id: String { rawValue }

    public var multiplier: CGFloat {
        switch self {
        case .compact: return 0.92
        case .standard: return 1.00
        case .comfortable: return 1.10
        case .large: return 1.22
        }
    }

    public var displayName: String {
        switch self {
        case .compact: return "紧凑"
        case .standard: return "标准"
        case .comfortable: return "舒适"
        case .large: return "大号"
        }
    }

    public var percentageLabel: String {
        "\(Int((multiplier * 100).rounded()))%"
    }

    public var dynamicTypeSize: DynamicTypeSize {
        switch self {
        case .compact: return .medium
        case .standard: return .large
        case .comfortable: return .xLarge
        case .large: return .xxLarge
        }
    }

    public func scaledSize(_ baseSize: CGFloat) -> CGFloat {
        baseSize * multiplier
    }
}

/// Cursor visual styles
public enum TerminalCursorShape: String, CaseIterable, Identifiable, Sendable {
    case bar = "bar"
    case block = "block"
    case underline = "underline"
    
    public var id: String { rawValue }
    
    public var displayName: String {
        switch self {
        case .bar: return "竖线 (Bar)"
        case .block: return "方块 (Block)"
        case .underline: return "下划线 (Underline)"
        }
    }
}

/// Terminal bell notification mode
public enum TerminalBellMode: String, CaseIterable, Identifiable, Sendable {
    case audible = "audible"
    case visual = "visual"
    case none = "none"
    
    public var id: String { rawValue }
    
    public var displayName: String {
        switch self {
        case .audible: return "声音提示 (Audible)"
        case .visual: return "视觉闪烁 (Visual Flash)"
        case .none: return "静音 (Silent)"
        }
    }
}

/// Security policy for remote terminal clipboard writes (OSC 52).
/// Clipboard read queries (`OSC 52 ; c ; ?`) are always rejected regardless of policy.
public enum OSC52ClipboardPolicy: String, CaseIterable, Identifiable, Sendable {
    case deny = "deny"
    case ask = "ask"
    case allow = "allow"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .deny: return "拒绝 (Deny)"
        case .ask: return "每次询问 (Ask)"
        case .allow: return "允许写入 (Allow)"
        }
    }
}

/// Terminal theme presets
public enum TerminalThemePreset: String, CaseIterable, Identifiable, Sendable {
    case nativeLight = "经典白色（默认）"
    case modern = "VS Code Dark Modern"
    case tokyo = "Tokyo Night"
    case mocha = "Catppuccin Mocha"
    case nord = "Nord"
    case dracula = "Dracula"
    case latte = "Catppuccin Latte"
    case onedark = "One Dark Pro"
    case gruvbox = "Gruvbox Dark"
    case everforest = "Everforest"
    case rosepine = "Rosé Pine"
    case solarized = "Solarized Light"
    // Preserve saved legacy presets.
    case apexDark = "Apex Dark"
    case oledBlack = "OLED Black"
    case solarizedDark = "Solarized Dark"
    case monokai = "Monokai Pro"
    case oneDark = "One Dark"
    public static let selectablePresets: [Self] = [.nativeLight, .modern, .tokyo, .mocha, .nord, .dracula, .latte, .onedark, .gruvbox, .everforest, .rosepine, .solarized]
    public var id: String { rawValue }
    public var palette: ThemePalette { ThemePalette.forPreset(self) }
    public var isDark: Bool { ![Self.nativeLight, .latte, .solarized].contains(self) }
    public var backgroundColorHex: String { palette.terminal }
    public var foregroundColorHex: String { palette.foreground }
    public var cursorColorHex: String { palette.accent }
}

/// Central application settings manager with reactive publishing and UserDefaults persistence
@MainActor
public final class AppSettings: ObservableObject {
    public static let shared = AppSettings()

    public nonisolated static let minTerminalFontSize: Double = 9.0
    public nonisolated static let maxTerminalFontSize: Double = 32.0
    public nonisolated static let defaultTerminalFontSize: Double = 13.0
    public nonisolated static let terminalFontSizePresets: [Double] = [12, 13, 14, 16, 18]

    public nonisolated static func clampedTerminalFontSize(_ size: Double) -> Double {
        guard size.isFinite else { return defaultTerminalFontSize }
        return min(max(size, minTerminalFontSize), maxTerminalFontSize)
    }
    
    private let defaults: UserDefaults
    
    // MARK: - Keys
    private enum Keys {
        static let fontName = "settings.terminal.fontName"
        static let fontSize = "settings.terminal.fontSize"
        static let terminalFontWeight = "settings.terminal.fontWeight"
        static let uiFontScale = "settings.appearance.uiFontScale"
        static let ligaturesEnabled = "settings.terminal.ligaturesEnabled"
        static let lineHeightMultiple = "settings.terminal.lineHeightMultiple"
        static let environmentWatermarkEnabled = "settings.terminal.environmentWatermarkEnabled"
        static let showDynamicTerminalTitle = "settings.terminal.showDynamicTitle"
        static let cursorShape = "settings.terminal.cursorShape"
        static let isCursorBlinkEnabled = "settings.terminal.cursorBlink"
        // Global appearance starts white even if an older terminal-only preset was saved.
        static let themePreset = "settings.appearance.themePreset"
        static let isCopyOnSelectEnabled = "settings.terminal.copyOnSelect"
        static let isRightClickPasteEnabled = "settings.terminal.rightClickPaste"
        static let optionAsMeta = "settings.terminal.optionAsMeta"
        static let autoConvertCJKPunctuation = "settings.terminal.autoConvertCJKPunctuation"
        static let scrollbackMaxLines = "settings.terminal.scrollbackLines"
        static let bellMode = "settings.terminal.bellMode"
        static let osc52ClipboardPolicy = "settings.terminal.osc52Policy"
        static let sensitiveClipboardAutoClearSeconds = "settings.security.sensitiveClipboardAutoClearSeconds"
        static let showHiddenFiles = "settings.sftp.showHiddenFiles"
        static let sftpAutoSyncEnabled = "settings.sftp.autoSync"
        static let defaultDownloadDirectory = "settings.sftp.downloadDir"
        static let maxConcurrentTransfers = "settings.sftp.maxTransfers"
        static let zmodemEnabled = "settings.terminal.zmodemEnabled"
        static let checkForUpdatesOnLaunch = "settings.updates.checkOnLaunch"
        static let isSessionLoggingEnabled = "settings.logging.enabled"
        static let sessionLogFormat = "settings.logging.format"
        static let sessionLogDirectory = "settings.logging.directory"
        static let sessionLogMaxFileSizeMB = "settings.logging.maxFileSizeMB"
        static let sessionLogRedactSecrets = "settings.logging.redactSecrets"
        static let isAutoReconnectEnabled = "settings.ssh.autoReconnect"
        static let isKeepAliveEnhanced = "settings.ssh.keepAliveEnhanced"
        static let controlMasterPoolEnabled = "settings.ssh.controlMasterPoolEnabled"
        static let triggerAutoResponseEnabled = "settings.terminal.triggerAutoResponseEnabled"
        static let autoShellIntegrationEnabled = "settings.terminal.autoShellIntegrationEnabled"
        static let multilinePasteGuardEnabled = "settings.terminal.multilinePasteGuardEnabled"
        static let prodPasteGuardEnabled = "settings.terminal.prodPasteGuardEnabled"
        static let restoreWorkspaceOnLaunch = "settings.workspace.restoreOnLaunch"
        static let localShellPreset = "settings.localShell.preset"
        static let customLocalShellPath = "settings.localShell.customPath"
        static let localStartupDirectoryPolicy = "settings.localShell.startupDirectoryPolicy"
        static let customLocalStartupDirectory = "settings.localShell.customStartupDirectory"
        static let menuBarQuickAccessEnabled = "settings.menubar.quickAccessEnabled"
        static let metricCapsuleFields = "settings.monitor.metricCapsuleFields"
    }

    private nonisolated static func loadLocalShellProfile(from defaults: UserDefaults) -> LocalShellProfile {
        let preset = defaults.string(forKey: Keys.localShellPreset)
            .flatMap(LocalShellPreset.init(rawValue:)) ?? .loginShell
        let customPath = defaults.string(forKey: Keys.customLocalShellPath) ?? ""
        let dirPolicy = defaults.string(forKey: Keys.localStartupDirectoryPolicy)
            .flatMap(LocalStartupDirectoryPolicy.init(rawValue:)) ?? .home
        let customDir = defaults.string(forKey: Keys.customLocalStartupDirectory) ?? ""
        return LocalShellProfile(
            preset: preset,
            customShellPath: customPath,
            startupDirectoryPolicy: dirPolicy,
            customStartupDirectory: customDir
        )
    }

    private nonisolated static let localShellProfileSyncLock = OSAllocatedUnfairLock(
        initialState: AppSettings.loadLocalShellProfile(from: .standard)
    )
    public nonisolated static var localShellProfileSync: LocalShellProfile {
        localShellProfileSyncLock.withLock { $0 }
    }

    private nonisolated static let triggerAutoResponseSyncLock = OSAllocatedUnfairLock(initialState: false)
    public nonisolated static var isTriggerAutoResponseEnabledSync: Bool {
        triggerAutoResponseSyncLock.withLock { $0 }
    }
    private nonisolated static let autoShellIntegrationSyncLock = OSAllocatedUnfairLock(
        initialState: UserDefaults.standard.object(forKey: Keys.autoShellIntegrationEnabled) != nil
            ? UserDefaults.standard.bool(forKey: Keys.autoShellIntegrationEnabled)
            : true
    )
    public nonisolated static var isAutoShellIntegrationEnabledSync: Bool {
        autoShellIntegrationSyncLock.withLock { $0 }
    }
    private nonisolated static let zmodemEnabledSyncLock = OSAllocatedUnfairLock(
        initialState: UserDefaults.standard.object(forKey: Keys.zmodemEnabled) != nil
            ? UserDefaults.standard.bool(forKey: Keys.zmodemEnabled)
            : true
    )
    public nonisolated static var isZmodemEnabledSync: Bool {
        zmodemEnabledSyncLock.withLock { $0 }
    }
    private nonisolated static let defaultDownloadDirectorySyncLock = OSAllocatedUnfairLock(
        initialState: UserDefaults.standard.string(forKey: Keys.defaultDownloadDirectory)
            ?? (FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path ?? "~/Downloads")
    )
    public nonisolated static var defaultDownloadDirectoryURLSync: URL {
        let raw = defaultDownloadDirectorySyncLock.withLock { $0 }
        let expanded = (raw as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded, isDirectory: true)
    }
    
    // MARK: - Notification
    public static let didChangeNotification = Notification.Name("ApexSettingsDidChange")
    public static let didResetToDefaultsNotification = Notification.Name("ApexSettingsDidResetToDefaults")
    
    // MARK: - Published Properties
    
    // Terminal Appearance
    @Published public var fontName: String {
        didSet {
            defaults.set(fontName, forKey: Keys.fontName)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var fontSize: Double {
        didSet {
            let clamped = Self.clampedTerminalFontSize(fontSize)
            if clamped != fontSize {
                fontSize = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.fontSize)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var terminalFontWeight: TerminalFontWeight {
        didSet {
            defaults.set(terminalFontWeight.rawValue, forKey: Keys.terminalFontWeight)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var uiFontScale: UIFontScale {
        didSet {
            defaults.set(uiFontScale.rawValue, forKey: Keys.uiFontScale)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var ligaturesEnabled: Bool {
        didSet {
            defaults.set(ligaturesEnabled, forKey: Keys.ligaturesEnabled)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var lineHeightMultiple: Double {
        didSet {
            let clamped = min(max(lineHeightMultiple, 1.0), 1.5)
            if clamped != lineHeightMultiple {
                lineHeightMultiple = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.lineHeightMultiple)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var environmentWatermarkEnabled: Bool {
        didSet {
            defaults.set(environmentWatermarkEnabled, forKey: Keys.environmentWatermarkEnabled)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var showDynamicTerminalTitle: Bool {
        didSet {
            defaults.set(showDynamicTerminalTitle, forKey: Keys.showDynamicTerminalTitle)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var cursorShape: TerminalCursorShape {
        didSet {
            defaults.set(cursorShape.rawValue, forKey: Keys.cursorShape)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var isCursorBlinkEnabled: Bool {
        didSet {
            defaults.set(isCursorBlinkEnabled, forKey: Keys.isCursorBlinkEnabled)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var themePreset: TerminalThemePreset {
        didSet {
            defaults.set(themePreset.rawValue, forKey: Keys.themePreset)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    
    @Published public var followsSystemAppearance: Bool {
        didSet {
            defaults.set(followsSystemAppearance, forKey: "settings.appearance.followSystem")
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    // Terminal Behavior
    @Published public var isCopyOnSelectEnabled: Bool {
        didSet {
            defaults.set(isCopyOnSelectEnabled, forKey: Keys.isCopyOnSelectEnabled)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var isRightClickPasteEnabled: Bool {
        didSet {
            defaults.set(isRightClickPasteEnabled, forKey: Keys.isRightClickPasteEnabled)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var optionAsMeta: Bool {
        didSet {
            defaults.set(optionAsMeta, forKey: Keys.optionAsMeta)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var autoConvertCJKPunctuation: Bool {
        didSet {
            defaults.set(autoConvertCJKPunctuation, forKey: Keys.autoConvertCJKPunctuation)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var scrollbackMaxLines: Int {
        didSet {
            defaults.set(scrollbackMaxLines, forKey: Keys.scrollbackMaxLines)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var bellMode: TerminalBellMode {
        didSet { defaults.set(bellMode.rawValue, forKey: Keys.bellMode) }
    }
    @Published public var osc52ClipboardPolicy: OSC52ClipboardPolicy {
        didSet { defaults.set(osc52ClipboardPolicy.rawValue, forKey: Keys.osc52ClipboardPolicy) }
    }
    @Published public var sensitiveClipboardAutoClearSeconds: Int {
        didSet {
            let clamped = max(0, sensitiveClipboardAutoClearSeconds)
            if clamped != sensitiveClipboardAutoClearSeconds {
                sensitiveClipboardAutoClearSeconds = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.sensitiveClipboardAutoClearSeconds)
            if defaults === UserDefaults.standard {
                SensitivePasteboardHelper.shared.autoClearSeconds = TimeInterval(clamped)
            }
        }
    }
    
    // SFTP & Files
    @Published public var showHiddenFiles: Bool {
        didSet { defaults.set(showHiddenFiles, forKey: Keys.showHiddenFiles) }
    }
    @Published public var sftpAutoSyncEnabled: Bool {
        didSet { defaults.set(sftpAutoSyncEnabled, forKey: Keys.sftpAutoSyncEnabled) }
    }
    @Published public var defaultDownloadDirectory: String {
        didSet {
            let value = defaultDownloadDirectory
            if defaults === UserDefaults.standard {
                Self.defaultDownloadDirectorySyncLock.withLock { $0 = value }
            }
            defaults.set(value, forKey: Keys.defaultDownloadDirectory)
        }
    }
    @Published public var maxConcurrentTransfers: Int {
        didSet { defaults.set(maxConcurrentTransfers, forKey: Keys.maxConcurrentTransfers) }
    }
    @Published public var zmodemEnabled: Bool {
        didSet {
            let value = zmodemEnabled
            if defaults === UserDefaults.standard {
                Self.zmodemEnabledSyncLock.withLock { $0 = value }
            }
            defaults.set(value, forKey: Keys.zmodemEnabled)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    
    // Updates
    @Published public var checkForUpdatesOnLaunch: Bool {
        didSet { defaults.set(checkForUpdatesOnLaunch, forKey: Keys.checkForUpdatesOnLaunch) }
    }
    
    // Session Audit Logging
    @Published public var isSessionLoggingEnabled: Bool {
        didSet { defaults.set(isSessionLoggingEnabled, forKey: Keys.isSessionLoggingEnabled) }
    }
    @Published public var sessionLogFormat: SessionLogFormat {
        didSet { defaults.set(sessionLogFormat.rawValue, forKey: Keys.sessionLogFormat) }
    }
    @Published public var sessionLogDirectory: String {
        didSet { defaults.set(sessionLogDirectory, forKey: Keys.sessionLogDirectory) }
    }
    @Published public var sessionLogMaxFileSizeMB: Int {
        didSet { defaults.set(sessionLogMaxFileSizeMB, forKey: Keys.sessionLogMaxFileSizeMB) }
    }
    @Published public var redactSecrets: Bool {
        didSet { defaults.set(redactSecrets, forKey: Keys.sessionLogRedactSecrets) }
    }
    
    // Connection Keep-Alive & Auto-Reconnect
    @Published public var isAutoReconnectEnabled: Bool {
        didSet { defaults.set(isAutoReconnectEnabled, forKey: Keys.isAutoReconnectEnabled) }
    }
    @Published public var isKeepAliveEnhanced: Bool {
        didSet { defaults.set(isKeepAliveEnhanced, forKey: Keys.isKeepAliveEnhanced) }
    }
    @Published public var controlMasterPoolEnabled: Bool {
        didSet {
            defaults.set(controlMasterPoolEnabled, forKey: Keys.controlMasterPoolEnabled)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var triggerAutoResponseEnabled: Bool {
        didSet {
            let value = triggerAutoResponseEnabled
            if defaults === UserDefaults.standard {
                Self.triggerAutoResponseSyncLock.withLock { $0 = value }
            }
            defaults.set(value, forKey: Keys.triggerAutoResponseEnabled)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var autoShellIntegrationEnabled: Bool {
        didSet {
            let value = autoShellIntegrationEnabled
            if defaults === UserDefaults.standard {
                Self.autoShellIntegrationSyncLock.withLock { $0 = value }
            }
            defaults.set(value, forKey: Keys.autoShellIntegrationEnabled)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var multilinePasteGuardEnabled: Bool {
        didSet {
            defaults.set(multilinePasteGuardEnabled, forKey: Keys.multilinePasteGuardEnabled)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var prodPasteGuardEnabled: Bool {
        didSet {
            defaults.set(prodPasteGuardEnabled, forKey: Keys.prodPasteGuardEnabled)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var restoreWorkspaceOnLaunch: Bool {
        didSet { defaults.set(restoreWorkspaceOnLaunch, forKey: Keys.restoreWorkspaceOnLaunch) }
    }

    // Local Shell Profile & Menu Bar Quick Access
    @Published public var localShellPreset: LocalShellPreset {
        didSet {
            defaults.set(localShellPreset.rawValue, forKey: Keys.localShellPreset)
            syncStandardLocalShellProfileIfNeeded()
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var customLocalShellPath: String {
        didSet {
            defaults.set(customLocalShellPath, forKey: Keys.customLocalShellPath)
            syncStandardLocalShellProfileIfNeeded()
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var localStartupDirectoryPolicy: LocalStartupDirectoryPolicy {
        didSet {
            defaults.set(localStartupDirectoryPolicy.rawValue, forKey: Keys.localStartupDirectoryPolicy)
            syncStandardLocalShellProfileIfNeeded()
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var customLocalStartupDirectory: String {
        didSet {
            defaults.set(customLocalStartupDirectory, forKey: Keys.customLocalStartupDirectory)
            syncStandardLocalShellProfileIfNeeded()
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var menuBarQuickAccessEnabled: Bool {
        didSet {
            defaults.set(menuBarQuickAccessEnabled, forKey: Keys.menuBarQuickAccessEnabled)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    @Published public var metricCapsuleFields: [MetricCapsuleField] {
        didSet {
            let normalized = MetricCapsuleField.normalized(metricCapsuleFields)
            if normalized != metricCapsuleFields {
                metricCapsuleFields = normalized
                return
            }
            defaults.set(normalized.map(\.rawValue), forKey: Keys.metricCapsuleFields)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    public func toggleMetricCapsuleField(_ field: MetricCapsuleField) {
        if metricCapsuleFields.contains(field) {
            guard metricCapsuleFields.count > 1 else { return }
            metricCapsuleFields = MetricCapsuleField.normalized(metricCapsuleFields.filter { $0 != field })
        } else {
            metricCapsuleFields = MetricCapsuleField.normalized(metricCapsuleFields + [field])
        }
    }

    public func setMetricCapsuleFields(_ fields: [MetricCapsuleField]) {
        let normalized = MetricCapsuleField.normalized(fields)
        guard normalized != metricCapsuleFields else { return }
        metricCapsuleFields = normalized
    }

    public var localShellProfile: LocalShellProfile {
        LocalShellProfile(
            preset: localShellPreset,
            customShellPath: customLocalShellPath,
            startupDirectoryPolicy: localStartupDirectoryPolicy,
            customStartupDirectory: customLocalStartupDirectory
        )
    }

    private func syncStandardLocalShellProfileIfNeeded() {
        guard defaults === UserDefaults.standard else { return }
        let snapshot = localShellProfile
        Self.localShellProfileSyncLock.withLock { $0 = snapshot }
    }
    
    // MARK: - Font Zoom Helpers
    public func increaseTerminalFontSize(step: Double = 1.0) {
        let next = Self.clampedTerminalFontSize(fontSize + step)
        guard next != fontSize else { return }
        fontSize = next
    }

    public func decreaseTerminalFontSize(step: Double = 1.0) {
        let next = Self.clampedTerminalFontSize(fontSize - step)
        guard next != fontSize else { return }
        fontSize = next
    }

    public func resetTerminalFontSize() {
        guard fontSize != Self.defaultTerminalFontSize else { return }
        fontSize = Self.defaultTerminalFontSize
    }

    // MARK: - Init
    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let isStandardDefaults = (defaults === UserDefaults.standard)
        let defaultDownloadPath = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path ?? "~/Downloads"
        let defaultLogDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("AetherTerm/Logs", isDirectory: true).path ?? "~/Documents/AetherTerm/Logs"
        
        self.fontName = defaults.string(forKey: Keys.fontName) ?? "SF Mono"
        let persistedFontSize = defaults.object(forKey: Keys.fontSize) != nil ? defaults.double(forKey: Keys.fontSize) : Self.defaultTerminalFontSize
        self.fontSize = persistedFontSize > 0 ? Self.clampedTerminalFontSize(persistedFontSize) : Self.defaultTerminalFontSize
        if let rawWeight = defaults.string(forKey: Keys.terminalFontWeight),
           let weight = TerminalFontWeight(rawValue: rawWeight) {
            self.terminalFontWeight = weight
        } else {
            self.terminalFontWeight = .regular
        }
        if let rawScale = defaults.string(forKey: Keys.uiFontScale),
           let scale = UIFontScale(rawValue: rawScale) {
            self.uiFontScale = scale
        } else {
            self.uiFontScale = .standard
        }
        self.ligaturesEnabled = defaults.object(forKey: Keys.ligaturesEnabled) != nil
            ? defaults.bool(forKey: Keys.ligaturesEnabled)
            : false
        let persistedLineHeight = defaults.object(forKey: Keys.lineHeightMultiple) != nil
            ? defaults.double(forKey: Keys.lineHeightMultiple)
            : 1.0
        self.lineHeightMultiple = min(max(persistedLineHeight, 1.0), 1.5)
        self.environmentWatermarkEnabled = defaults.object(forKey: Keys.environmentWatermarkEnabled) != nil
            ? defaults.bool(forKey: Keys.environmentWatermarkEnabled)
            : true
        self.showDynamicTerminalTitle = defaults.object(forKey: Keys.showDynamicTerminalTitle) != nil
            ? defaults.bool(forKey: Keys.showDynamicTerminalTitle)
            : true
        
        if let rawShape = defaults.string(forKey: Keys.cursorShape), let shape = TerminalCursorShape(rawValue: rawShape) {
            self.cursorShape = shape
        } else {
            self.cursorShape = .bar
        }
        
        self.isCursorBlinkEnabled = defaults.object(forKey: Keys.isCursorBlinkEnabled) != nil
            ? defaults.bool(forKey: Keys.isCursorBlinkEnabled)
            : true
        
        self.followsSystemAppearance = defaults.bool(forKey: "settings.appearance.followSystem")
        if let rawTheme = defaults.string(forKey: Keys.themePreset), let theme = TerminalThemePreset(rawValue: rawTheme) {
            self.themePreset = theme
        } else {
            self.themePreset = .nativeLight
        }
        
        self.isCopyOnSelectEnabled = defaults.object(forKey: Keys.isCopyOnSelectEnabled) != nil
            ? defaults.bool(forKey: Keys.isCopyOnSelectEnabled)
            : true
            
        self.isRightClickPasteEnabled = defaults.object(forKey: Keys.isRightClickPasteEnabled) != nil
            ? defaults.bool(forKey: Keys.isRightClickPasteEnabled)
            : true

        self.optionAsMeta = defaults.object(forKey: Keys.optionAsMeta) != nil
            ? defaults.bool(forKey: Keys.optionAsMeta)
            : false

        self.autoConvertCJKPunctuation = defaults.object(forKey: Keys.autoConvertCJKPunctuation) != nil
            ? defaults.bool(forKey: Keys.autoConvertCJKPunctuation)
            : true
            
        let persistedScrollback = defaults.object(forKey: Keys.scrollbackMaxLines) != nil
            ? defaults.integer(forKey: Keys.scrollbackMaxLines)
            : 10_000
        self.scrollbackMaxLines = max(100, persistedScrollback)
            
        if let rawBell = defaults.string(forKey: Keys.bellMode), let bell = TerminalBellMode(rawValue: rawBell) {
            self.bellMode = bell
        } else {
            self.bellMode = .audible
        }

        if let rawPolicy = defaults.string(forKey: Keys.osc52ClipboardPolicy), let policy = OSC52ClipboardPolicy(rawValue: rawPolicy) {
            self.osc52ClipboardPolicy = policy
        } else {
            self.osc52ClipboardPolicy = .ask
        }

        let persistedAutoClear: Int
        if defaults.object(forKey: Keys.sensitiveClipboardAutoClearSeconds) != nil {
            persistedAutoClear = max(0, defaults.integer(forKey: Keys.sensitiveClipboardAutoClearSeconds))
        } else {
            persistedAutoClear = max(0, Int(SensitivePasteboardHelper.shared.autoClearSeconds))
        }
        self.sensitiveClipboardAutoClearSeconds = persistedAutoClear
        if isStandardDefaults {
            SensitivePasteboardHelper.shared.autoClearSeconds = TimeInterval(persistedAutoClear)
        }
        
        self.showHiddenFiles = defaults.object(forKey: Keys.showHiddenFiles) != nil
            ? defaults.bool(forKey: Keys.showHiddenFiles)
            : true
            
        self.sftpAutoSyncEnabled = defaults.object(forKey: Keys.sftpAutoSyncEnabled) != nil
            ? defaults.bool(forKey: Keys.sftpAutoSyncEnabled)
            : true
            
        let resolvedDownloadDir = defaults.string(forKey: Keys.defaultDownloadDirectory) ?? defaultDownloadPath
        self.defaultDownloadDirectory = resolvedDownloadDir
        if isStandardDefaults {
            Self.defaultDownloadDirectorySyncLock.withLock { $0 = resolvedDownloadDir }
        }
        
        self.isSessionLoggingEnabled = defaults.bool(forKey: Keys.isSessionLoggingEnabled)
        if let rawFormat = defaults.string(forKey: Keys.sessionLogFormat), let format = SessionLogFormat(rawValue: rawFormat) {
            self.sessionLogFormat = format
        } else {
            self.sessionLogFormat = .plainText
        }
        self.sessionLogDirectory = defaults.string(forKey: Keys.sessionLogDirectory) ?? defaultLogDir
        let persistedMaxLogMB = defaults.object(forKey: Keys.sessionLogMaxFileSizeMB) != nil ? defaults.integer(forKey: Keys.sessionLogMaxFileSizeMB) : 50
        self.sessionLogMaxFileSizeMB = max(1, persistedMaxLogMB)
        self.redactSecrets = defaults.object(forKey: Keys.sessionLogRedactSecrets) != nil
            ? defaults.bool(forKey: Keys.sessionLogRedactSecrets)
            : true
        
        let persistedTransfers = defaults.object(forKey: Keys.maxConcurrentTransfers) != nil
            ? defaults.integer(forKey: Keys.maxConcurrentTransfers)
            : 3
        self.maxConcurrentTransfers = max(1, persistedTransfers)

        let persistedZmodemEnabled = defaults.object(forKey: Keys.zmodemEnabled) != nil
            ? defaults.bool(forKey: Keys.zmodemEnabled)
            : true
        self.zmodemEnabled = persistedZmodemEnabled
        if isStandardDefaults {
            Self.zmodemEnabledSyncLock.withLock { $0 = persistedZmodemEnabled }
        }
            
        self.checkForUpdatesOnLaunch = defaults.object(forKey: Keys.checkForUpdatesOnLaunch) != nil
            ? defaults.bool(forKey: Keys.checkForUpdatesOnLaunch)
            : true
            
        self.isAutoReconnectEnabled = defaults.object(forKey: Keys.isAutoReconnectEnabled) != nil
            ? defaults.bool(forKey: Keys.isAutoReconnectEnabled)
            : true
            
        self.isKeepAliveEnhanced = defaults.object(forKey: Keys.isKeepAliveEnhanced) != nil
            ? defaults.bool(forKey: Keys.isKeepAliveEnhanced)
            : true

        self.controlMasterPoolEnabled = defaults.object(forKey: Keys.controlMasterPoolEnabled) != nil
            ? defaults.bool(forKey: Keys.controlMasterPoolEnabled)
            : true

        let persistedTriggerAutoResponse = defaults.object(forKey: Keys.triggerAutoResponseEnabled) != nil
            ? defaults.bool(forKey: Keys.triggerAutoResponseEnabled)
            : false
        self.triggerAutoResponseEnabled = persistedTriggerAutoResponse
        if isStandardDefaults {
            Self.triggerAutoResponseSyncLock.withLock { $0 = persistedTriggerAutoResponse }
        }

        let persistedAutoShellIntegration = defaults.object(forKey: Keys.autoShellIntegrationEnabled) != nil
            ? defaults.bool(forKey: Keys.autoShellIntegrationEnabled)
            : true
        self.autoShellIntegrationEnabled = persistedAutoShellIntegration
        if isStandardDefaults {
            Self.autoShellIntegrationSyncLock.withLock { $0 = persistedAutoShellIntegration }
        }

        self.multilinePasteGuardEnabled = defaults.object(forKey: Keys.multilinePasteGuardEnabled) != nil
            ? defaults.bool(forKey: Keys.multilinePasteGuardEnabled)
            : true

        self.prodPasteGuardEnabled = defaults.object(forKey: Keys.prodPasteGuardEnabled) != nil
            ? defaults.bool(forKey: Keys.prodPasteGuardEnabled)
            : true

        self.restoreWorkspaceOnLaunch = defaults.object(forKey: Keys.restoreWorkspaceOnLaunch) != nil
            ? defaults.bool(forKey: Keys.restoreWorkspaceOnLaunch)
            : false

        if let rawShellPreset = defaults.string(forKey: Keys.localShellPreset),
           let shellPreset = LocalShellPreset(rawValue: rawShellPreset) {
            self.localShellPreset = shellPreset
        } else {
            self.localShellPreset = .loginShell
        }
        self.customLocalShellPath = defaults.string(forKey: Keys.customLocalShellPath) ?? ""
        if let rawDirPolicy = defaults.string(forKey: Keys.localStartupDirectoryPolicy),
           let dirPolicy = LocalStartupDirectoryPolicy(rawValue: rawDirPolicy) {
            self.localStartupDirectoryPolicy = dirPolicy
        } else {
            self.localStartupDirectoryPolicy = .home
        }
        self.customLocalStartupDirectory = defaults.string(forKey: Keys.customLocalStartupDirectory) ?? ""
        self.menuBarQuickAccessEnabled = defaults.object(forKey: Keys.menuBarQuickAccessEnabled) != nil
            ? defaults.bool(forKey: Keys.menuBarQuickAccessEnabled)
            : true
        if let rawCapsuleFields = defaults.object(forKey: Keys.metricCapsuleFields) as? [String] {
            let parsedFields = rawCapsuleFields.compactMap(MetricCapsuleField.init(rawValue:))
            self.metricCapsuleFields = MetricCapsuleField.normalized(parsedFields)
        } else {
            self.metricCapsuleFields = [.cpu]
        }
        if isStandardDefaults {
            let profileSnapshot = LocalShellProfile(
                preset: self.localShellPreset,
                customShellPath: self.customLocalShellPath,
                startupDirectoryPolicy: self.localStartupDirectoryPolicy,
                customStartupDirectory: self.customLocalStartupDirectory
            )
            Self.localShellProfileSyncLock.withLock { $0 = profileSnapshot }
        }
    }
    
    /// Reset all settings to factory default
    public func resetToDefaults() {
        let defaultDownloadPath = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path ?? "~/Downloads"
        let defaultLogDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("AetherTerm/Logs", isDirectory: true).path ?? "~/Documents/AetherTerm/Logs"
        
        fontName = "SF Mono"
        fontSize = Self.defaultTerminalFontSize
        terminalFontWeight = .regular
        uiFontScale = .standard
        ligaturesEnabled = false
        lineHeightMultiple = 1.0
        environmentWatermarkEnabled = true
        showDynamicTerminalTitle = true
        cursorShape = .bar
        isCursorBlinkEnabled = true
        themePreset = .nativeLight
        followsSystemAppearance = false
        isCopyOnSelectEnabled = true
        isRightClickPasteEnabled = true
        optionAsMeta = false
        autoConvertCJKPunctuation = true
        scrollbackMaxLines = 10_000
        bellMode = .audible
        osc52ClipboardPolicy = .ask
        sensitiveClipboardAutoClearSeconds = Int(SensitivePasteboardHelper.defaultAutoClearSeconds)
        showHiddenFiles = true
        sftpAutoSyncEnabled = true
        defaultDownloadDirectory = defaultDownloadPath
        maxConcurrentTransfers = 3
        zmodemEnabled = true
        checkForUpdatesOnLaunch = true
        isSessionLoggingEnabled = false
        sessionLogFormat = .plainText
        sessionLogDirectory = defaultLogDir
        sessionLogMaxFileSizeMB = 50
        redactSecrets = true
        isAutoReconnectEnabled = true
        isKeepAliveEnhanced = true
        controlMasterPoolEnabled = true
        triggerAutoResponseEnabled = false
        autoShellIntegrationEnabled = true
        multilinePasteGuardEnabled = true
        prodPasteGuardEnabled = true
        restoreWorkspaceOnLaunch = false
        localShellPreset = .loginShell
        customLocalShellPath = ""
        localStartupDirectoryPolicy = .home
        customLocalStartupDirectory = ""
        menuBarQuickAccessEnabled = true
        metricCapsuleFields = [.cpu]

        defaults.removeObject(forKey: "externalEdit.preferredEditorBundleID")
        defaults.removeObject(forKey: "externalEdit.autoUploadOnSave")
        if defaults === UserDefaults.standard {
            SensitivePasteboardHelper.shared.resetPreferences()
            DesktopNotificationManager.shared.resetPreferences()
            iCloudSyncManager.shared.resetPreferences()
            AppLockManager.shared.resetNonSecurityPreferences()
        }
        NotificationCenter.default.post(name: Self.didResetToDefaultsNotification, object: self)
    }
}
