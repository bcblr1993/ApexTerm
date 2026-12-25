import Foundation
import CoreFoundation

/// Shared test helper for isolated `UserDefaults(suiteName:)` cleanup that synchronously flushes
/// `cfprefsd` before unlinking `~/Library/Preferences/<suite>.plist` so `swift test` never leaks
/// orphaned 42-byte `.plist` files.
enum TestUserDefaultsCleanup {
    static func cleanup(suiteName: String, defaults: UserDefaults) {
        defaults.removePersistentDomain(forName: suiteName)
        _ = defaults.synchronize()
        _ = CFPreferencesAppSynchronize(suiteName as CFString)
        let plistURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(suiteName).plist")
        try? FileManager.default.removeItem(at: plistURL)
    }
}
