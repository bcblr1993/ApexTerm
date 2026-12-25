import Foundation

extension UserDefaults {
    /// Removes the persistent domain AND unlinks the backing `~/Library/Preferences/<suite>.plist`
    /// file that macOS `cfprefsd` otherwise leaves behind as a 42-byte empty plist.
    func removePersistentDomainAndPlist(forName suiteName: String) {
        removePersistentDomain(forName: suiteName)
        CFPreferencesAppSynchronize(suiteName as CFString)
        let prefsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences", isDirectory: true)
        let plistURL = prefsDir.appendingPathComponent("\(suiteName).plist", isDirectory: false)
        try? FileManager.default.removeItem(at: plistURL)
    }
}
