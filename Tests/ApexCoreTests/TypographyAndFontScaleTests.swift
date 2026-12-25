import XCTest
import AppKit
import os
@testable import ApexCore

/// Pure in-memory `UserDefaults` test double that never invokes `cfprefsd`,
/// guaranteeing zero leaked `.plist` files in `~/Library/Preferences/`.
private final class InMemoryUserDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Any] = [:]

    override init?(suiteName suitename: String?) {
        super.init(suiteName: nil)
    }

    convenience init() {
        self.init(suiteName: nil)!
    }

    override func object(forKey defaultName: String) -> Any? {
        lock.lock()
        defer { lock.unlock() }
        return storage[defaultName]
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        lock.lock()
        defer { lock.unlock() }
        if let value {
            storage[defaultName] = value
        } else {
            storage.removeValue(forKey: defaultName)
        }
    }

    override func set(_ value: Double, forKey defaultName: String) {
        set(NSNumber(value: value), forKey: defaultName)
    }

    override func set(_ value: Bool, forKey defaultName: String) {
        set(NSNumber(value: value), forKey: defaultName)
    }

    override func set(_ value: Int, forKey defaultName: String) {
        set(NSNumber(value: value), forKey: defaultName)
    }

    override func removeObject(forKey defaultName: String) {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: defaultName)
    }

    override func string(forKey defaultName: String) -> String? {
        object(forKey: defaultName) as? String
    }

    override func double(forKey defaultName: String) -> Double {
        if let num = object(forKey: defaultName) as? NSNumber { return num.doubleValue }
        if let str = object(forKey: defaultName) as? String, let val = Double(str) { return val }
        return 0
    }

    override func bool(forKey defaultName: String) -> Bool {
        if let num = object(forKey: defaultName) as? NSNumber { return num.boolValue }
        return false
    }

    override func integer(forKey defaultName: String) -> Int {
        if let num = object(forKey: defaultName) as? NSNumber { return num.intValue }
        if let str = object(forKey: defaultName) as? String, let val = Int(str) { return val }
        return 0
    }
}

@MainActor
final class TypographyAndFontScaleTests: XCTestCase {
    private func withIsolatedDefaults(_ body: (UserDefaults, String) throws -> Void) throws {
        let suite = "com.apexterm.tests.typography.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults()
        try body(defaults, suite)
    }

    // MARK: - 1. Terminal Font Size Clamping & Zoom Helpers

    func testTerminalFontSizeDefaultsBoundsClampingAndZoomHelpers() throws {
        try withIsolatedDefaults { defaults, _ in
            let settings = AppSettings(defaults: defaults)

            XCTAssertEqual(AppSettings.minTerminalFontSize, 9.0)
            XCTAssertEqual(AppSettings.maxTerminalFontSize, 32.0)
            XCTAssertEqual(AppSettings.defaultTerminalFontSize, 13.0)
            XCTAssertEqual(AppSettings.terminalFontSizePresets, [12, 13, 14, 16, 18])
            XCTAssertEqual(settings.fontSize, 13.0)

            // Direct clamping at lower and upper bounds
            settings.fontSize = 4.0
            XCTAssertEqual(settings.fontSize, 9.0)
            settings.fontSize = -12.0
            XCTAssertEqual(settings.fontSize, 9.0)
            settings.fontSize = 48.0
            XCTAssertEqual(settings.fontSize, 32.0)
            settings.fontSize = .nan
            XCTAssertEqual(settings.fontSize, 13.0)
            settings.fontSize = .infinity
            XCTAssertEqual(settings.fontSize, 13.0)

            // Zoom in / out / reset helpers
            settings.resetTerminalFontSize()
            XCTAssertEqual(settings.fontSize, 13.0)

            settings.increaseTerminalFontSize()
            XCTAssertEqual(settings.fontSize, 14.0)

            settings.decreaseTerminalFontSize()
            XCTAssertEqual(settings.fontSize, 13.0)

            // Upper bound zoom guard
            settings.fontSize = 31.0
            settings.increaseTerminalFontSize()
            XCTAssertEqual(settings.fontSize, 32.0)
            settings.increaseTerminalFontSize()
            XCTAssertEqual(settings.fontSize, 32.0)

            // Lower bound zoom guard
            settings.fontSize = 10.0
            settings.decreaseTerminalFontSize()
            XCTAssertEqual(settings.fontSize, 9.0)
            settings.decreaseTerminalFontSize()
            XCTAssertEqual(settings.fontSize, 9.0)

            // Reset from extreme bound
            settings.resetTerminalFontSize()
            XCTAssertEqual(settings.fontSize, 13.0)

            // Persistence round-trip & reload clamping of out-of-range stored values
            settings.fontSize = 18.0
            let reloaded = AppSettings(defaults: defaults)
            XCTAssertEqual(reloaded.fontSize, 18.0)

            defaults.set(5.0, forKey: "settings.terminal.fontSize")
            XCTAssertEqual(AppSettings(defaults: defaults).fontSize, 9.0)

            defaults.set(64.0, forKey: "settings.terminal.fontSize")
            XCTAssertEqual(AppSettings(defaults: defaults).fontSize, 32.0)
        }
    }

    // MARK: - 2. Terminal Font Weight Persistence, Codable & NSFont Resolution

    func testTerminalFontWeightAllCasesPersistenceCodableAndNSFontResolution() throws {
        XCTAssertEqual(
            TerminalFontWeight.allCases,
            [.light, .regular, .medium, .semibold, .bold]
        )

        let expectedNSWeights: [(TerminalFontWeight, NSFont.Weight, String)] = [
            (.light, .light, "细体"),
            (.regular, .regular, "标准"),
            (.medium, .medium, "中等"),
            (.semibold, .semibold, "半粗"),
            (.bold, .bold, "粗体")
        ]

        for (weight, expectedNSWeight, expectedLabel) in expectedNSWeights {
            XCTAssertEqual(weight.nsFontWeight, expectedNSWeight)
            XCTAssertEqual(weight.displayName, expectedLabel)
            let encoded = try JSONEncoder().encode(weight)
            let decoded = try JSONDecoder().decode(TerminalFontWeight.self, from: encoded)
            XCTAssertEqual(decoded, weight)
        }

        try withIsolatedDefaults { defaults, _ in
            let settings = AppSettings(defaults: defaults)
            XCTAssertEqual(settings.terminalFontWeight, .regular)

            for weight in TerminalFontWeight.allCases {
                settings.terminalFontWeight = weight
                let reloaded = AppSettings(defaults: defaults)
                XCTAssertEqual(reloaded.terminalFontWeight, weight, "Weight \(weight.rawValue) must persist")
            }

            // Corrupted stored value falls back cleanly to .regular
            defaults.set("ultra-unknown-weight", forKey: "settings.terminal.fontWeight")
            XCTAssertEqual(AppSettings(defaults: defaults).terminalFontWeight, .regular)
        }

        // NSFont resolution across built-in & fallback families
        let families = ["SF Mono", "Menlo", "Monaco", "Courier New", "NonExistentMonoFont-XYZ"]
        for family in families {
            for weight in TerminalFontWeight.allCases {
                let font = weight.resolveFont(familyName: family, size: 15.0)
                XCTAssertEqual(font.pointSize, 15.0, accuracy: 0.01, "Resolved font size mismatch for \(family) / \(weight.rawValue)")

                let boldVariant = weight.resolveBoldVariant(for: font, familyName: family)
                XCTAssertEqual(boldVariant.pointSize, 15.0, accuracy: 0.01, "Bold variant size mismatch for \(family) / \(weight.rawValue)")
            }
        }

        // SF Mono weight ordering: light < regular < bold
        func weightTrait(of font: NSFont) -> CGFloat {
            let traits = (font.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any]) ?? [:]
            return (traits[.weight] as? CGFloat) ?? 0
        }
        let sfLight = TerminalFontWeight.light.resolveFont(familyName: "SF Mono", size: 14)
        let sfRegular = TerminalFontWeight.regular.resolveFont(familyName: "SF Mono", size: 14)
        let sfBold = TerminalFontWeight.bold.resolveFont(familyName: "SF Mono", size: 14)
        XCTAssertLessThan(weightTrait(of: sfLight), weightTrait(of: sfRegular))
        XCTAssertGreaterThan(weightTrait(of: sfBold), weightTrait(of: sfRegular))
    }

    // MARK: - 3. Global UI Font Scale Persistence, Multiplier Math & Codable

    func testUIFontScaleAllCasesPersistenceMultiplierMathCodableAndFallback() throws {
        XCTAssertEqual(
            UIFontScale.allCases,
            [.compact, .standard, .comfortable, .large]
        )

        let expectedScales: [(UIFontScale, CGFloat, String)] = [
            (.compact, 0.92, "紧凑"),
            (.standard, 1.00, "标准"),
            (.comfortable, 1.10, "舒适"),
            (.large, 1.22, "大号")
        ]

        for (scale, expectedMultiplier, expectedName) in expectedScales {
            XCTAssertEqual(scale.multiplier, expectedMultiplier, accuracy: 0.0001)
            XCTAssertEqual(scale.displayName, expectedName)
            XCTAssertEqual(scale.scaledSize(10.0), 10.0 * expectedMultiplier, accuracy: 0.0001)
            XCTAssertEqual(scale.scaledSize(13.0), 13.0 * expectedMultiplier, accuracy: 0.0001)

            let encoded = try JSONEncoder().encode(scale)
            let decoded = try JSONDecoder().decode(UIFontScale.self, from: encoded)
            XCTAssertEqual(decoded, scale)
        }

        try withIsolatedDefaults { defaults, _ in
            let settings = AppSettings(defaults: defaults)
            XCTAssertEqual(settings.uiFontScale, .standard)

            for scale in UIFontScale.allCases {
                settings.uiFontScale = scale
                let reloaded = AppSettings(defaults: defaults)
                XCTAssertEqual(reloaded.uiFontScale, scale, "UIFontScale \(scale.rawValue) must persist")
            }

            // Corrupted stored value falls back cleanly to .standard
            defaults.set("giant-invalid-scale", forKey: "settings.appearance.uiFontScale")
            XCTAssertEqual(AppSettings(defaults: defaults).uiFontScale, .standard)
        }
    }

    // MARK: - 4. didChangeNotification Emission

    func testDidChangeNotificationEmittedOnTypographyAndScaleChanges() throws {
        try withIsolatedDefaults { defaults, _ in
            let settings = AppSettings(defaults: defaults)
            let notificationCount = OSAllocatedUnfairLock(initialState: 0)
            let token = NotificationCenter.default.addObserver(
                forName: AppSettings.didChangeNotification,
                object: settings,
                queue: nil
            ) { _ in
                notificationCount.withLock { $0 += 1 }
            }
            defer { NotificationCenter.default.removeObserver(token) }

            settings.increaseTerminalFontSize()
            XCTAssertEqual(notificationCount.withLock { $0 }, 1)

            settings.decreaseTerminalFontSize()
            XCTAssertEqual(notificationCount.withLock { $0 }, 2)

            settings.fontSize = 18.0
            XCTAssertEqual(notificationCount.withLock { $0 }, 3)

            settings.resetTerminalFontSize()
            XCTAssertEqual(notificationCount.withLock { $0 }, 4)

            settings.terminalFontWeight = .medium
            XCTAssertEqual(notificationCount.withLock { $0 }, 5)

            settings.uiFontScale = .comfortable
            XCTAssertEqual(notificationCount.withLock { $0 }, 6)
        }
    }

    // MARK: - 5. resetToDefaults() Restoration

    func testResetToDefaultsRestoresAllTypographyAndScaleSettings() throws {
        try withIsolatedDefaults { defaults, _ in
            let settings = AppSettings(defaults: defaults)
            settings.fontName = "Menlo"
            settings.fontSize = 20.0
            settings.terminalFontWeight = .semibold
            settings.uiFontScale = .large
            settings.ligaturesEnabled = true
            settings.lineHeightMultiple = 1.35
            settings.environmentWatermarkEnabled = false

            settings.resetToDefaults()

            XCTAssertEqual(settings.fontName, "SF Mono")
            XCTAssertEqual(settings.fontSize, 13.0)
            XCTAssertEqual(settings.terminalFontWeight, .regular)
            XCTAssertEqual(settings.uiFontScale, .standard)
            XCTAssertFalse(settings.ligaturesEnabled)
            XCTAssertEqual(settings.lineHeightMultiple, 1.0, accuracy: 0.0001)
            XCTAssertTrue(settings.environmentWatermarkEnabled)

            let reloaded = AppSettings(defaults: defaults)
            XCTAssertEqual(reloaded.fontName, "SF Mono")
            XCTAssertEqual(reloaded.fontSize, 13.0)
            XCTAssertEqual(reloaded.terminalFontWeight, .regular)
            XCTAssertEqual(reloaded.uiFontScale, .standard)
        }
    }
}
