import Foundation
import CoreFoundation
import os

/// Suite-keyed pure in-memory `UserDefaults` double for `ApexSSHTests` that preserves
/// multi-instance suite semantics and `dictionaryRepresentation()` without touching `cfprefsd`
/// or leaking 42-byte `.plist` files in `~/Library/Preferences/`.
final class InMemoryTestUserDefaults: UserDefaults, @unchecked Sendable {
    private final class SuiteRegistry: @unchecked Sendable {
        private let lock = NSLock()
        private var suites: [String: [String: Any]] = [:]

        func get(suite: String, key: String) -> Any? {
            lock.withLock { suites[suite]?[key] }
        }

        func set(suite: String, key: String, value: Any?) {
            lock.withLock {
                var dict = suites[suite] ?? [:]
                if let value {
                    dict[key] = value
                } else {
                    _ = dict.removeValue(forKey: key)
                }
                suites[suite] = dict
            }
        }

        func snapshot(suite: String) -> [String: Any] {
            lock.withLock { suites[suite] ?? [:] }
        }

        func removeDomain(_ domain: String, fallbackSuite: String) {
            lock.withLock {
                _ = suites.removeValue(forKey: domain)
                if domain == fallbackSuite {
                    _ = suites.removeValue(forKey: fallbackSuite)
                }
            }
        }
    }

    private static let registry = SuiteRegistry()

    private let suiteKey: String

    override init?(suiteName suitename: String?) {
        self.suiteKey = suitename ?? "inmemory.\(UUID().uuidString)"
        super.init(suiteName: nil)
    }

    convenience init() {
        self.init(suiteName: nil)!
    }

    override func object(forKey defaultName: String) -> Any? {
        Self.registry.get(suite: suiteKey, key: defaultName)
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        Self.registry.set(suite: suiteKey, key: defaultName, value: value)
    }

    override func set(_ value: Bool, forKey defaultName: String) {
        set(NSNumber(value: value), forKey: defaultName)
    }

    override func set(_ value: Int, forKey defaultName: String) {
        set(NSNumber(value: value), forKey: defaultName)
    }

    override func set(_ value: Double, forKey defaultName: String) {
        set(NSNumber(value: value), forKey: defaultName)
    }

    override func removeObject(forKey defaultName: String) {
        Self.registry.set(suite: suiteKey, key: defaultName, value: nil)
    }

    override func string(forKey defaultName: String) -> String? {
        object(forKey: defaultName) as? String
    }

    override func bool(forKey defaultName: String) -> Bool {
        (object(forKey: defaultName) as? NSNumber)?.boolValue ?? (object(forKey: defaultName) as? Bool) ?? false
    }

    override func integer(forKey defaultName: String) -> Int {
        (object(forKey: defaultName) as? NSNumber)?.intValue ?? 0
    }

    override func double(forKey defaultName: String) -> Double {
        (object(forKey: defaultName) as? NSNumber)?.doubleValue ?? 0
    }

    override func data(forKey defaultName: String) -> Data? {
        object(forKey: defaultName) as? Data
    }

    override func array(forKey defaultName: String) -> [Any]? {
        object(forKey: defaultName) as? [Any]
    }

    override func stringArray(forKey defaultName: String) -> [String]? {
        object(forKey: defaultName) as? [String]
    }

    override func dictionary(forKey defaultName: String) -> [String: Any]? {
        object(forKey: defaultName) as? [String: Any]
    }

    override func dictionaryRepresentation() -> [String: Any] {
        Self.registry.snapshot(suite: suiteKey)
    }

    override func removePersistentDomain(forName domainName: String) {
        Self.registry.removeDomain(domainName, fallbackSuite: suiteKey)
    }
}

extension UserDefaults {
    /// Removes all keys across both `AnyHost` and `CurrentHost` `CFPreferences` containers,
    /// synchronizes `cfprefsd`, and unlinks `~/Library/Preferences/<suite>.plist` so macOS `cfprefsd`
    /// never flushes an asynchronous 42-byte empty `.plist` after teardown.
    func removePersistentDomainAndPlist(forName suiteName: String) {
        if self is InMemoryTestUserDefaults {
            removePersistentDomain(forName: suiteName)
            return
        }
        let appID = suiteName as CFString
        for host in [kCFPreferencesAnyHost, kCFPreferencesCurrentHost] {
            if let keys = CFPreferencesCopyKeyList(appID, kCFPreferencesCurrentUser, host) {
                CFPreferencesSetMultiple(nil, keys, appID, kCFPreferencesCurrentUser, host)
            }
            _ = CFPreferencesSynchronize(appID, kCFPreferencesCurrentUser, host)
        }
        removePersistentDomain(forName: suiteName)
        for host in [kCFPreferencesAnyHost, kCFPreferencesCurrentHost] {
            if let keys = CFPreferencesCopyKeyList(appID, kCFPreferencesCurrentUser, host) {
                CFPreferencesSetMultiple(nil, keys, appID, kCFPreferencesCurrentUser, host)
            }
            _ = CFPreferencesSynchronize(appID, kCFPreferencesCurrentUser, host)
        }
        _ = CFPreferencesAppSynchronize(appID)
        let prefsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences", isDirectory: true)
        let plistURL = prefsDir.appendingPathComponent("\(suiteName).plist", isDirectory: false)
        try? FileManager.default.removeItem(at: plistURL)
    }
}
