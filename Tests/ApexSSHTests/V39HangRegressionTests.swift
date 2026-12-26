import XCTest
import Combine
@testable import ApexCore

/// v1.39.1 P0 launch-hang regression (`TC-V391-HANG-01 ~ 06`).
///
/// Root cause (from `sample` + two macOS `.hang` stackshots of v1.39.0 on macOS 27.0.1):
/// `AppDelegate.appGraphDidChange()` -> `AppMenuBarExtrasController.updateMenuBarExtras` ->
/// `MenuBarExtraController.updateConfiguration` -> `_NSSetBoolValueAndNotify` (`NSStatusItem.isVisible`
/// KVO) -> `MenuBarExtraController.observeValue` -> `MenuBarExtra(isInserted:)` Binding setter ->
/// unconditional `AppSettings.menuBarQuickAccessEnabled = newValue` -> `@Published` `objectWillChange`
/// ("Publishing changes from within view updates") -> App scene graph invalidated -> `appGraphDidChange()`
/// again ... an infinite main-thread feedback loop (96.8% CPU, 569 MB footprint growth from os_log backtraces).
private final class V391InMemoryUserDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Any] = [:]

    override init?(suiteName suitename: String?) {
        super.init(suiteName: nil)
    }

    convenience init() {
        self.init(suiteName: nil)!
    }

    override func object(forKey defaultName: String) -> Any? {
        lock.lock(); defer { lock.unlock() }
        return storage[defaultName]
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        lock.lock(); defer { lock.unlock() }
        storage[defaultName] = value
    }

    override func set(_ value: Bool, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    override func set(_ value: Int, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    override func set(_ value: Double, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    override func set(_ value: Float, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }

    override func removeObject(forKey defaultName: String) {
        lock.lock(); defer { lock.unlock() }
        storage.removeValue(forKey: defaultName)
    }

    override func bool(forKey defaultName: String) -> Bool { (object(forKey: defaultName) as? Bool) ?? false }
    override func integer(forKey defaultName: String) -> Int { (object(forKey: defaultName) as? Int) ?? 0 }
    override func double(forKey defaultName: String) -> Double { (object(forKey: defaultName) as? Double) ?? 0 }
    override func string(forKey defaultName: String) -> String? { object(forKey: defaultName) as? String }
    override func data(forKey defaultName: String) -> Data? { object(forKey: defaultName) as? Data }
    override func array(forKey defaultName: String) -> [Any]? { object(forKey: defaultName) as? [Any] }
    override func dictionary(forKey defaultName: String) -> [String: Any]? { object(forKey: defaultName) as? [String: Any] }
    override func stringArray(forKey defaultName: String) -> [String]? { object(forKey: defaultName) as? [String] }
}

@MainActor
final class V39HangRegressionTests: XCTestCase {
    private let appArgs = ["/Applications/AetherTerm.app/Contents/MacOS/ApexTerm"]

    /// Simulates SwiftUI's `MenuBarExtraController`: every scene-graph invalidation (`objectWillChange`)
    /// re-applies `NSStatusItem.isVisible`, whose KVO notification calls the `isInserted` Binding setter
    /// with the (unchanged) current value. Returns the number of re-entrant graph invalidations observed.
    private func simulateMenuBarExtraKVOLoop(
        settings: AppSettings,
        cap: Int = 500,
        setter: @escaping (Bool) -> Void
    ) -> Int {
        var invalidations = 0
        var reentrancyDepth = 0
        var cancellable: AnyCancellable?
        cancellable = settings.objectWillChange.sink { _ in
            invalidations += 1
            guard invalidations < cap, reentrancyDepth < cap else { return }
            reentrancyDepth += 1
            // updateMenuBarExtras -> updateConfiguration -> isVisible KVO -> Binding.set(current)
            let current = MenuBarQuickConnectModel.shouldInsertMenuBarExtra(
                menuBarQuickAccessEnabled: settings.menuBarQuickAccessEnabled,
                arguments: self.appArgs,
                environment: [:]
            )
            setter(current)
            reentrancyDepth -= 1
        }
        // Initial launch: the App scene is built once and the status item is configured once.
        setter(MenuBarQuickConnectModel.shouldInsertMenuBarExtra(
            menuBarQuickAccessEnabled: settings.menuBarQuickAccessEnabled,
            arguments: appArgs,
            environment: [:]
        ))
        cancellable?.cancel()
        return invalidations
    }

    // TC-V391-HANG-01: documents the v1.39.0 defect — an unconditional write-back setter never converges.
    func testUnconditionalWriteBackSetterReproducesInfiniteLoop() {
        let settings = AppSettings(defaults: V391InMemoryUserDefaults())
        settings.menuBarQuickAccessEnabled = true
        let invalidations = simulateMenuBarExtraKVOLoop(settings: settings) { newValue in
            settings.menuBarQuickAccessEnabled = newValue   // v1.39.0 behaviour
        }
        XCTAssertGreaterThanOrEqual(invalidations, 500, "Naive setter must reproduce the unbounded feedback loop")
    }

    // TC-V391-HANG-02: the gated setter used by `ApexTermApp.menuBarInsertionBinding` emits ZERO invalidations
    // when the system echoes back the current insertion state.
    func testGatedSetterBreaksKVOEchoLoopWithZeroInvalidations() {
        for enabled in [true, false] {
            let settings = AppSettings(defaults: V391InMemoryUserDefaults())
            settings.menuBarQuickAccessEnabled = enabled
            let invalidations = simulateMenuBarExtraKVOLoop(settings: settings) { newValue in
                MenuBarQuickConnectModel.applyMenuBarInsertionWrite(
                    proposed: newValue,
                    menuBarQuickAccessEnabled: settings.menuBarQuickAccessEnabled,
                    arguments: self.appArgs,
                    environment: [:]
                ) { settings.menuBarQuickAccessEnabled = $0 }
            }
            XCTAssertEqual(invalidations, 0, "KVO echo of unchanged isVisible must not publish (enabled=\(enabled))")
            XCTAssertEqual(settings.menuBarQuickAccessEnabled, enabled)
        }
    }

    // TC-V391-HANG-03: genuine user removal (⌘-drag the status item out of the menu bar) is still honoured exactly once.
    func testGenuineUserRemovalIsPersistedExactlyOnce() {
        let settings = AppSettings(defaults: V391InMemoryUserDefaults())
        settings.menuBarQuickAccessEnabled = true
        var writes = 0
        let apply: (Bool) -> Void = { newValue in
            MenuBarQuickConnectModel.applyMenuBarInsertionWrite(
                proposed: newValue,
                menuBarQuickAccessEnabled: settings.menuBarQuickAccessEnabled,
                arguments: self.appArgs,
                environment: [:]
            ) { writes += 1; settings.menuBarQuickAccessEnabled = $0 }
        }
        apply(false)
        apply(false)
        apply(false)
        XCTAssertEqual(writes, 1)
        XCTAssertFalse(settings.menuBarQuickAccessEnabled)
    }

    // TC-V391-HANG-04: pure resolver — no-op on echoes, honours real changes.
    func testResolverReturnsNilForEchoesAndValueForRealChanges() {
        XCTAssertNil(MenuBarQuickConnectModel.resolvedMenuBarInsertionWrite(
            proposed: true, menuBarQuickAccessEnabled: true, arguments: appArgs, environment: [:]))
        XCTAssertNil(MenuBarQuickConnectModel.resolvedMenuBarInsertionWrite(
            proposed: false, menuBarQuickAccessEnabled: false, arguments: appArgs, environment: [:]))
        XCTAssertEqual(MenuBarQuickConnectModel.resolvedMenuBarInsertionWrite(
            proposed: false, menuBarQuickAccessEnabled: true, arguments: appArgs, environment: [:]), false)
        XCTAssertEqual(MenuBarQuickConnectModel.resolvedMenuBarInsertionWrite(
            proposed: true, menuBarQuickAccessEnabled: false, arguments: appArgs, environment: [:]), true)
    }

    // TC-V391-HANG-05: UI-test suppression never persists the forced `false` into the user's preference
    // (and never ping-pongs between the suppressed and preferred state).
    func testSuppressedUITestModeNeverPersistsOrOscillates() {
        XCTAssertNil(MenuBarQuickConnectModel.resolvedMenuBarInsertionWrite(
            proposed: false, menuBarQuickAccessEnabled: true, arguments: ["ApexTerm", "-UITestMode"], environment: [:]))
        XCTAssertNil(MenuBarQuickConnectModel.resolvedMenuBarInsertionWrite(
            proposed: true, menuBarQuickAccessEnabled: true, arguments: ["ApexTerm"], environment: ["APEX_QA_UI_RUN_ID": "r1"]))
        XCTAssertNil(MenuBarQuickConnectModel.resolvedMenuBarInsertionWrite(
            proposed: false, menuBarQuickAccessEnabled: true, arguments: ["ApexTerm"], environment: ["XCTestBundlePath": "/x"]))
    }

    // TC-V391-HANG-06: the App scene wires the `MenuBarExtra(isInserted:)` setter through the idempotent gate,
    // defers the write out of the view-update transaction, and never writes the preference unconditionally.
    func testAppSceneMenuBarBindingUsesIdempotentDeferredGate() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/ApexTerm/ApexTermApp.swift"),
            encoding: .utf8
        )
        guard let start = source.range(of: "private var menuBarInsertionBinding: Binding<Bool>"),
              let end = source.range(of: "var body: some Scene", range: start.upperBound..<source.endIndex) else {
            return XCTFail("menuBarInsertionBinding not found")
        }
        let bindingSource = String(source[start.lowerBound..<end.lowerBound])
        XCTAssertTrue(bindingSource.contains("MenuBarQuickConnectModel.resolvedMenuBarInsertionWrite("))
        XCTAssertTrue(bindingSource.contains("DispatchQueue.main.async"))
        XCTAssertFalse(
            bindingSource.contains("settings.menuBarQuickAccessEnabled = newValue"),
            "Unconditional write-back from the KVO-driven isInserted setter causes the v1.39.0 launch hang"
        )
    }
}
