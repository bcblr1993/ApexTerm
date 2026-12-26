import Foundation
import CoreFoundation

/// Pure in-memory `UserDefaults` double (including `dictionaryRepresentation()`) that never
/// talks to `cfprefsd` or writes `.plist` files to `~/Library/Preferences/`.
final class InMemoryTestUserDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Any] = [:]

    override init?(suiteName suitename: String?) {
        super.init(suiteName: nil)
    }

    convenience init() {
        self.init(suiteName: nil)!
    }

    override func object(forKey defaultName: String) -> Any? {
        lock.withLock { storage[defaultName] }
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        lock.withLock {
            if let value {
                storage[defaultName] = value
            } else {
                _ = storage.removeValue(forKey: defaultName)
            }
        }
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
        lock.withLock { _ = storage.removeValue(forKey: defaultName) }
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

    override func dictionaryRepresentation() -> [String: Any] {
        lock.withLock { storage }
    }

    override func removePersistentDomain(forName domainName: String) {
        lock.withLock { storage.removeAll() }
    }
}

/// Shared test helper for isolated `UserDefaults(suiteName:)` cleanup that explicitly clears
/// both `AnyHost` and `CurrentHost` `CFPreferences` key sets before synchronizing `cfprefsd`
/// and unlinking `~/Library/Preferences/<suite>.plist`, preventing asynchronous 42-byte empty `.plist` leaks.
enum TestUserDefaultsCleanup {
    static func cleanup(suiteName: String, defaults: UserDefaults) {
        let appID = suiteName as CFString
        for host in [kCFPreferencesAnyHost, kCFPreferencesCurrentHost] {
            if let keys = CFPreferencesCopyKeyList(appID, kCFPreferencesCurrentUser, host) {
                CFPreferencesSetMultiple(nil, keys, appID, kCFPreferencesCurrentUser, host)
            }
            _ = CFPreferencesSynchronize(appID, kCFPreferencesCurrentUser, host)
        }
        defaults.removePersistentDomain(forName: suiteName)
        for host in [kCFPreferencesAnyHost, kCFPreferencesCurrentHost] {
            if let keys = CFPreferencesCopyKeyList(appID, kCFPreferencesCurrentUser, host) {
                CFPreferencesSetMultiple(nil, keys, appID, kCFPreferencesCurrentUser, host)
            }
            _ = CFPreferencesSynchronize(appID, kCFPreferencesCurrentUser, host)
        }
        _ = CFPreferencesAppSynchronize(appID)
        let plistURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(suiteName).plist")
        try? FileManager.default.removeItem(at: plistURL)
    }
}
