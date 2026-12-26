import XCTest
import os
@testable import ApexCore

/// Pure in-memory `UserDefaults` double so `swift test` never touches `cfprefsd`
/// or leaks orphaned `.plist` files in `~/Library/Preferences/`.
private final class V37InMemoryUserDefaults: UserDefaults, @unchecked Sendable {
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
final class V37MenuBarAndLocalShellTests: XCTestCase {

    // MARK: - 1. Presets, Policies & Codable Round-Trip

    func testLocalShellPresetAndStartupPolicyMetadataAndCodableRoundtrip() throws {
        XCTAssertEqual(
            LocalShellPreset.allCases,
            [.loginShell, .zsh, .bash, .fish, .custom]
        )
        XCTAssertEqual(
            LocalStartupDirectoryPolicy.allCases,
            [.home, .custom]
        )
        XCTAssertEqual(
            LocalShellProfile.fishCandidatePaths,
            ["/opt/homebrew/bin/fish", "/usr/local/bin/fish", "/usr/bin/fish"]
        )

        for preset in LocalShellPreset.allCases {
            XCTAssertFalse(preset.displayName.isEmpty)
            let data = try JSONEncoder().encode(preset)
            let decoded = try JSONDecoder().decode(LocalShellPreset.self, from: data)
            XCTAssertEqual(decoded, preset)
        }

        for policy in LocalStartupDirectoryPolicy.allCases {
            XCTAssertFalse(policy.displayName.isEmpty)
            let data = try JSONEncoder().encode(policy)
            let decoded = try JSONDecoder().decode(LocalStartupDirectoryPolicy.self, from: data)
            XCTAssertEqual(decoded, policy)
        }

        let profile = LocalShellProfile(
            preset: .custom,
            customShellPath: "/opt/homebrew/bin/nu",
            startupDirectoryPolicy: .custom,
            customStartupDirectory: "~/Workspace"
        )
        let encodedProfile = try JSONEncoder().encode(profile)
        let decodedProfile = try JSONDecoder().decode(LocalShellProfile.self, from: encodedProfile)
        XCTAssertEqual(decodedProfile, profile)
    }

    // MARK: - 2. Custom Shell Executable Security Validation

    func testCustomShellPathStrictSecurityValidation() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("V37ShellValidation_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let execScript = tempDir.appendingPathComponent("valid-shell")
        try "#!/bin/sh\nexit 0\n".write(to: execScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execScript.path)

        let nonExecFile = tempDir.appendingPathComponent("non-exec-shell")
        try "plain text".write(to: nonExecFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: nonExecFile.path)

        // Valid absolute executable paths (including leading/trailing ASCII spaces)
        XCTAssertEqual(
            LocalShellProfile.validateCustomShellPath(execScript.path),
            .valid(execScript.path)
        )
        XCTAssertEqual(
            LocalShellProfile.validateCustomShellPath("  \(execScript.path)  "),
            .valid(execScript.path)
        )

        // Empty / whitespace
        XCTAssertNotEqual(LocalShellProfile.validateCustomShellPath(""), .valid(""))
        XCTAssertFalse(LocalShellProfile.validateCustomShellPath("   ").isValid)

        // Relative paths & unexpanded tilde must be rejected (strictly absolute paths only)
        for relative in ["bin/zsh", "./zsh", "zsh", "~/bin/fish", "../bin/sh"] {
            let res = LocalShellProfile.validateCustomShellPath(relative)
            XCTAssertFalse(res.isValid, "Relative/non-absolute path must be rejected: \(relative)")
        }

        // Path traversal components (`..`) must be rejected
        for traversal in ["/bin/../bin/zsh", "\(tempDir.path)/../\(tempDir.lastPathComponent)/valid-shell"] {
            let res = LocalShellProfile.validateCustomShellPath(traversal)
            XCTAssertFalse(res.isValid, "Path with '..' traversal component must be rejected: \(traversal)")
        }

        // Control characters, newlines, CR, tab, DEL, NUL must be rejected BEFORE any trimming
        let poisonedInputs = [
            "\(execScript.path)\n",
            "\(execScript.path)\r",
            "\(execScript.path)\n--evil",
            "\(execScript.path)\0",
            "\t\(execScript.path)",
            "\(execScript.path)\u{07}",
            "\(execScript.path)\u{7F}"
        ]
        for poisoned in poisonedInputs {
            let res = LocalShellProfile.validateCustomShellPath(poisoned)
            XCTAssertFalse(res.isValid, "Control/newline poisoned shell path must be rejected: \(poisoned.debugDescription)")
        }

        // Directories have +x search permission on POSIX, but MUST NOT pass shell executable validation
        XCTAssertFalse(LocalShellProfile.validateCustomShellPath(tempDir.path).isValid)
        XCTAssertFalse(LocalShellProfile.validateCustomShellPath("/tmp").isValid)

        // Non-executable file & missing binary must be rejected
        XCTAssertFalse(LocalShellProfile.validateCustomShellPath(nonExecFile.path).isValid)
        XCTAssertFalse(LocalShellProfile.validateCustomShellPath(tempDir.appendingPathComponent("missing").path).isValid)
    }

    // MARK: - 3. Shell Resolution, Fish Auto-Detection & Guaranteed Login Fallback

    func testShellResolutionPresetsFishAutoDetectionAndSafeLoginFallback() {
        let executableSet: Set<String> = ["/bin/zsh", "/bin/bash", "/bin/sh", "/usr/local/bin/fish", "/usr/bin/fish"]
        let directorySet: Set<String> = ["/bin", "/usr/local/bin", "/tmp"]
        let isExec: (String) -> Bool = { executableSet.contains($0) || directorySet.contains($0) }
        let isDir: (String) -> Bool = { directorySet.contains($0) }

        // 1. Login shell resolution honors valid SHELL env and ignores poisoned/missing SHELL env
        let validLogin = LocalShellProfile.resolveSystemLoginShell(
            environment: ["SHELL": "/bin/bash"],
            pwShell: "/bin/zsh",
            isExecutableFile: isExec,
            isDirectory: isDir
        )
        XCTAssertEqual(validLogin, "/bin/bash")

        let poisonedEnvLogin = LocalShellProfile.resolveSystemLoginShell(
            environment: ["SHELL": "/bin/bash\n-c id"],
            pwShell: "/bin/zsh",
            isExecutableFile: isExec,
            isDirectory: isDir
        )
        XCTAssertEqual(poisonedEnvLogin, "/bin/zsh")

        let directoryEnvLogin = LocalShellProfile.resolveSystemLoginShell(
            environment: ["SHELL": "/tmp"],
            pwShell: "/nonexistent/shell",
            isExecutableFile: isExec,
            isDirectory: isDir
        )
        XCTAssertEqual(directoryEnvLogin, "/bin/zsh")

        // 2. Zsh & Bash presets
        let zshResolved = LocalShellProfile(preset: .zsh).resolveShell(
            loginShell: "/bin/sh",
            isExecutableFile: isExec,
            isDirectory: isDir
        )
        XCTAssertEqual(zshResolved.executablePath, "/bin/zsh")
        XCTAssertFalse(zshResolved.didFallback)

        let bashResolved = LocalShellProfile(preset: .bash).resolveShell(
            loginShell: "/bin/zsh",
            isExecutableFile: isExec,
            isDirectory: isDir
        )
        XCTAssertEqual(bashResolved.executablePath, "/bin/bash")
        XCTAssertFalse(bashResolved.didFallback)

        // 3. Fish preset priority: /opt/homebrew/bin/fish > /usr/local/bin/fish > /usr/bin/fish > login fallback
        let fishHomebrewAndLocal: Set<String> = ["/opt/homebrew/bin/fish", "/usr/local/bin/fish", "/bin/zsh"]
        let fish1 = LocalShellProfile(preset: .fish).resolveShell(
            loginShell: "/bin/zsh",
            isExecutableFile: { fishHomebrewAndLocal.contains($0) },
            isDirectory: { _ in false }
        )
        XCTAssertEqual(fish1.executablePath, "/opt/homebrew/bin/fish")
        XCTAssertFalse(fish1.didFallback)

        let fish2 = LocalShellProfile(preset: .fish).resolveShell(
            loginShell: "/bin/zsh",
            isExecutableFile: isExec,
            isDirectory: isDir
        )
        XCTAssertEqual(fish2.executablePath, "/usr/local/bin/fish")
        XCTAssertFalse(fish2.didFallback)

        let fishMissing = LocalShellProfile(preset: .fish).resolveShell(
            loginShell: "/bin/zsh",
            isExecutableFile: { $0 == "/bin/zsh" },
            isDirectory: { _ in false }
        )
        XCTAssertEqual(fishMissing.executablePath, "/bin/zsh")
        XCTAssertTrue(fishMissing.didFallback, "Missing fish binary must safely fall back to login shell")

        // 4. Custom preset valid vs missing/invalid fallback
        let customOK = LocalShellProfile(
            preset: .custom,
            customShellPath: "/usr/local/bin/fish"
        ).resolveShell(
            loginShell: "/bin/zsh",
            isExecutableFile: isExec,
            isDirectory: isDir
        )
        XCTAssertEqual(customOK.executablePath, "/usr/local/bin/fish")
        XCTAssertFalse(customOK.didFallback)

        let customMissing = LocalShellProfile(
            preset: .custom,
            customShellPath: "/opt/missing/nushell"
        ).resolveShell(
            loginShell: "/bin/zsh",
            isExecutableFile: isExec,
            isDirectory: isDir
        )
        XCTAssertEqual(customMissing.executablePath, "/bin/zsh")
        XCTAssertTrue(customMissing.didFallback, "Missing custom shell binary must fall back so terminal always opens")

        let customPoisoned = LocalShellProfile(
            preset: .custom,
            customShellPath: "/bin/zsh\n--malicious"
        ).resolveShell(
            loginShell: "/bin/zsh",
            isExecutableFile: isExec,
            isDirectory: isDir
        )
        XCTAssertEqual(customPoisoned.executablePath, "/bin/zsh")
        XCTAssertTrue(customPoisoned.didFallback)
    }

    // MARK: - 4. Startup Working Directory Resolution & $HOME Fallback

    func testStartupDirectoryResolutionSecurityAndHomeFallback() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("V37WorkDir_\(UUID().uuidString)", isDirectory: true)
        let fakeHome = tempRoot.appendingPathComponent("home", isDirectory: true)
        let projectsDir = fakeHome.appendingPathComponent("Projects", isDirectory: true)
        let sessionDir = tempRoot.appendingPathComponent("session-specific", isDirectory: true)
        let regularFile = fakeHome.appendingPathComponent("not-a-dir.txt")

        try FileManager.default.createDirectory(at: projectsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        try "hello".write(to: regularFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        // Default .home policy
        let homeProfile = LocalShellProfile(startupDirectoryPolicy: .home, customStartupDirectory: projectsDir.path)
        let resolvedHome = homeProfile.resolveWorkingDirectory(homeDirectory: fakeHome.path)
        XCTAssertEqual(resolvedHome.path, fakeHome.path)
        XCTAssertFalse(resolvedHome.didFallback)

        // Custom policy with valid absolute directory
        let customAbs = LocalShellProfile(startupDirectoryPolicy: .custom, customStartupDirectory: projectsDir.path)
        let resolvedCustomAbs = customAbs.resolveWorkingDirectory(homeDirectory: fakeHome.path)
        XCTAssertEqual(resolvedCustomAbs.path, projectsDir.path)
        XCTAssertFalse(resolvedCustomAbs.didFallback)

        // Custom policy with tilde `~/Projects` expands against provided homeDirectory
        let customTilde = LocalShellProfile(startupDirectoryPolicy: .custom, customStartupDirectory: "~/Projects")
        let resolvedCustomTilde = customTilde.resolveWorkingDirectory(homeDirectory: fakeHome.path)
        XCTAssertEqual(resolvedCustomTilde.path, projectsDir.path)
        XCTAssertFalse(resolvedCustomTilde.didFallback)

        // Custom policy with non-existent directory falls back to $HOME
        let customMissing = LocalShellProfile(
            startupDirectoryPolicy: .custom,
            customStartupDirectory: fakeHome.appendingPathComponent("missing-dir").path
        )
        let resolvedMissing = customMissing.resolveWorkingDirectory(homeDirectory: fakeHome.path)
        XCTAssertEqual(resolvedMissing.path, fakeHome.path)
        XCTAssertTrue(resolvedMissing.didFallback)

        // Custom policy pointing to regular file, relative path, or newline-injected path falls back to $HOME
        for badDir in [regularFile.path, "relative/subdir", "\(projectsDir.path)\n/tmp", ""] {
            let prof = LocalShellProfile(startupDirectoryPolicy: .custom, customStartupDirectory: badDir)
            let res = prof.resolveWorkingDirectory(homeDirectory: fakeHome.path)
            XCTAssertEqual(res.path, fakeHome.path, "Invalid custom startup dir must fall back to $HOME: \(badDir.debugDescription)")
            XCTAssertTrue(res.didFallback)
        }

        // Explicit session.initialWorkingDirectory wins when valid, falls back to profile when invalid
        let resolvedSessionOverride = customAbs.resolveWorkingDirectory(
            sessionOverride: sessionDir.path,
            homeDirectory: fakeHome.path
        )
        XCTAssertEqual(resolvedSessionOverride.path, sessionDir.path)

        let invalidSessionOverride = customAbs.resolveWorkingDirectory(
            sessionOverride: "/nonexistent/override/\(UUID().uuidString)",
            homeDirectory: fakeHome.path
        )
        XCTAssertEqual(invalidSessionOverride.path, projectsDir.path)
    }

    // MARK: - 5. AppSettings Persistence, Notifications & resetToDefaults() (0 .plist Leak)

    func testAppSettingsPersistenceNotificationsAndResetToDefaultsZeroPlistLeak() {
        let prefsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences", isDirectory: true)
        let beforePlists = Set((try? FileManager.default.contentsOfDirectory(atPath: prefsDir.path)) ?? [])

        let defaults = V37InMemoryUserDefaults()
        let settings = AppSettings(defaults: defaults)

        // Defaults check
        XCTAssertEqual(settings.localShellPreset, .loginShell)
        XCTAssertEqual(settings.customLocalShellPath, "")
        XCTAssertEqual(settings.localStartupDirectoryPolicy, .home)
        XCTAssertEqual(settings.customLocalStartupDirectory, "")
        XCTAssertTrue(settings.menuBarQuickAccessEnabled)
        XCTAssertEqual(
            settings.localShellProfile,
            LocalShellProfile(
                preset: .loginShell,
                customShellPath: "",
                startupDirectoryPolicy: .home,
                customStartupDirectory: ""
            )
        )

        let changeCount = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: AppSettings.didChangeNotification,
            object: settings,
            queue: nil
        ) { _ in
            changeCount.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        settings.localShellPreset = .fish
        settings.customLocalShellPath = "/opt/homebrew/bin/nu"
        settings.localStartupDirectoryPolicy = .custom
        settings.customLocalStartupDirectory = "~/Code"
        settings.menuBarQuickAccessEnabled = false

        XCTAssertEqual(changeCount.withLock { $0 }, 5)

        // Reload from same UserDefaults verifies full persistence
        let reloaded = AppSettings(defaults: defaults)
        XCTAssertEqual(reloaded.localShellPreset, .fish)
        XCTAssertEqual(reloaded.customLocalShellPath, "/opt/homebrew/bin/nu")
        XCTAssertEqual(reloaded.localStartupDirectoryPolicy, .custom)
        XCTAssertEqual(reloaded.customLocalStartupDirectory, "~/Code")
        XCTAssertFalse(reloaded.menuBarQuickAccessEnabled)

        // Corrupted raw values fall back cleanly
        let corruptedDefaults = V37InMemoryUserDefaults()
        corruptedDefaults.set("unknown-shell", forKey: "settings.localShell.preset")
        corruptedDefaults.set("unknown-policy", forKey: "settings.localShell.startupDirectoryPolicy")
        let recovered = AppSettings(defaults: corruptedDefaults)
        XCTAssertEqual(recovered.localShellPreset, .loginShell)
        XCTAssertEqual(recovered.localStartupDirectoryPolicy, .home)

        // resetToDefaults restores all 5 settings
        settings.resetToDefaults()
        XCTAssertEqual(settings.localShellPreset, .loginShell)
        XCTAssertEqual(settings.customLocalShellPath, "")
        XCTAssertEqual(settings.localStartupDirectoryPolicy, .home)
        XCTAssertEqual(settings.customLocalStartupDirectory, "")
        XCTAssertTrue(settings.menuBarQuickAccessEnabled)

        let afterResetReloaded = AppSettings(defaults: defaults)
        XCTAssertEqual(afterResetReloaded.localShellPreset, .loginShell)
        XCTAssertEqual(afterResetReloaded.customLocalShellPath, "")
        XCTAssertEqual(afterResetReloaded.localStartupDirectoryPolicy, .home)
        XCTAssertEqual(afterResetReloaded.customLocalStartupDirectory, "")
        XCTAssertTrue(afterResetReloaded.menuBarQuickAccessEnabled)

        let afterPlists = Set((try? FileManager.default.contentsOfDirectory(atPath: prefsDir.path)) ?? [])
        let leakedTestPlists = afterPlists.subtracting(beforePlists).filter { $0.contains("apexterm.tests") }
        XCTAssertTrue(leakedTestPlists.isEmpty, "Zero test .plist files may leak: \(leakedTestPlists)")
    }

    // MARK: - 6. MenuBarQuickConnectModel Host Ranking, Top Folders, Cap & Instant Search

    func testMenuBarQuickConnectModelHostRankingSearchAndCap() {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let localSession = Session.local(name: "Local Mac")

        let pinnedRecent = Session(
            name: "Prod Core API",
            host: "10.0.1.10",
            port: 22,
            username: "ops",
            folder: "Production",
            tags: ["k8s", "gateway"],
            environmentTier: .prod,
            isPinned: true,
            createdAt: baseDate,
            lastConnectedAt: baseDate.addingTimeInterval(500)
        )
        let pinnedOlder = Session(
            name: "Prod Bastion",
            host: "10.0.1.1",
            port: 2222,
            username: "jump",
            folder: "Production",
            isPinned: true,
            createdAt: baseDate,
            lastConnectedAt: baseDate.addingTimeInterval(100)
        )

        var unpinnedSessions: [Session] = []
        for idx in 1...8 {
            let folder = idx <= 4 ? "Production" : (idx <= 6 ? "Staging" : nil)
            let lastConn: Date? = idx <= 5 ? baseDate.addingTimeInterval(Double(idx * 60)) : nil
            unpinnedSessions.append(
                Session(
                    name: "Node-\(idx)",
                    host: "192.168.10.\(idx)",
                    port: 22,
                    username: "ubuntu",
                    folder: folder,
                    tags: idx == 3 ? ["redis"] : [],
                    environmentTier: idx <= 4 ? .prod : .staging,
                    isPinned: false,
                    createdAt: baseDate.addingTimeInterval(Double(idx)),
                    lastConnectedAt: lastConn
                )
            )
        }

        let allSessions = [localSession] + unpinnedSessions + [pinnedOlder, pinnedRecent]

        // Default ranking: excludes local, pinned first (newest lastConnectedAt first), then recent/top-folder, capped at 8
        let ranked = MenuBarQuickConnectModel.rankedQuickSessions(from: allSessions, searchQuery: "", maxCount: 8)
        XCTAssertEqual(ranked.count, 8)
        XCTAssertFalse(ranked.contains(where: \.isLocal), "Local sessions must be excluded from quick SSH host list")
        XCTAssertEqual(ranked[0].id, pinnedRecent.id)
        XCTAssertEqual(ranked[1].id, pinnedOlder.id)
        // Next should be most recently connected unpinned session (Node-5 has lastConnectedAt +300)
        XCTAssertEqual(ranked[2].name, "Node-5")
        XCTAssertEqual(ranked[3].name, "Node-4")

        // Categorized split preserves pinned vs recent partition without duplicates
        let categorized = MenuBarQuickConnectModel.categorizedQuickSessions(from: allSessions, searchQuery: "", maxCount: 8)
        XCTAssertEqual(categorized.pinned.map(\.id), [pinnedRecent.id, pinnedOlder.id])
        XCTAssertEqual(categorized.recent.count, 6)
        XCTAssertTrue(Set(categorized.pinned.map(\.id)).isDisjoint(with: Set(categorized.recent.map(\.id))))

        // Instant search filter by name, host, port, user@host, tag, folder, and tier
        let byPort = MenuBarQuickConnectModel.rankedQuickSessions(from: allSessions, searchQuery: "2222")
        XCTAssertEqual(byPort.map(\.id), [pinnedOlder.id])

        let byTag = MenuBarQuickConnectModel.rankedQuickSessions(from: allSessions, searchQuery: "REDIS")
        XCTAssertEqual(byTag.map(\.name), ["Node-3"])

        let byUserHost = MenuBarQuickConnectModel.rankedQuickSessions(from: allSessions, searchQuery: "ops@10.0.1.10")
        XCTAssertEqual(byUserHost.map(\.id), [pinnedRecent.id])

        let byFolder = MenuBarQuickConnectModel.rankedQuickSessions(from: allSessions, searchQuery: "staging")
        XCTAssertTrue(byFolder.allSatisfy { $0.folder == "Staging" || $0.environmentTier == .staging })

        let noMatch = MenuBarQuickConnectModel.rankedQuickSessions(from: allSessions, searchQuery: "nonexistent-host-xyz")
        XCTAssertTrue(noMatch.isEmpty)
    }

    // MARK: - 7. Tunnels Ordering, Sync Summary, UI-Test Guard & Request Dispatcher

    func testMenuBarQuickConnectModelTunnelsSyncSummaryNotificationsAndUITestGuard() {
        let sessionID = UUID()
        let tStopped = SSHTunnel(name: "Alpha Tunnel", type: .local, sessionId: sessionID, bindPort: 15432, targetPort: 5432)
        let tActive = SSHTunnel(name: "Zulu Tunnel", type: .dynamic, sessionId: sessionID, bindPort: 1080, targetPort: 1080)
        let tFailed = SSHTunnel(name: "Beta Tunnel", type: .remote, sessionId: sessionID, bindPort: 8080, targetPort: 80)
        let states: [UUID: SSHTunnelState] = [
            tStopped.id: .stopped,
            tActive.id: .active,
            tFailed.id: .failed("端口冲突")
        ]

        let ordered = MenuBarQuickConnectModel.orderedTunnels([tStopped, tFailed, tActive], states: states)
        XCTAssertEqual(ordered.map(\.id), [tActive.id, tFailed.id, tStopped.id])
        XCTAssertEqual(MenuBarQuickConnectModel.activeTunnelCount([tStopped, tFailed, tActive], states: states), 1)

        // Sync status summary formatting
        let syncingSummary = MenuBarQuickConnectModel.syncStatusSummary(
            sourceName: "iCloud Drive",
            status: .syncing(step: "拉取远端配置"),
            lastSyncSummary: nil,
            hasConflict: false
        )
        XCTAssertTrue(syncingSummary.isSyncing)
        XCTAssertFalse(syncingSummary.isErrorOrWarning)
        XCTAssertTrue(syncingSummary.text.contains("同步中"))

        let conflictSummary = MenuBarQuickConnectModel.syncStatusSummary(
            sourceName: "GitHub Gist",
            status: .idle(lastSyncDate: Date()),
            lastSyncSummary: "已同步 4 个会话",
            hasConflict: true
        )
        XCTAssertFalse(conflictSummary.isSyncing)
        XCTAssertTrue(conflictSummary.isErrorOrWarning)
        XCTAssertTrue(conflictSummary.text.contains("冲突"))

        let errorSummary = MenuBarQuickConnectModel.syncStatusSummary(
            sourceName: "SFTP",
            status: .error("认证失败"),
            lastSyncSummary: nil,
            hasConflict: false
        )
        XCTAssertTrue(errorSummary.isErrorOrWarning)
        XCTAssertTrue(errorSummary.text.contains("认证失败"))

        let successSummary = MenuBarQuickConnectModel.syncStatusSummary(
            sourceName: "iCloud Drive",
            status: .success(timestamp: Date(), count: 12),
            lastSyncSummary: nil,
            hasConflict: false
        )
        XCTAssertFalse(successSummary.isSyncing)
        XCTAssertFalse(successSummary.isErrorOrWarning)
        XCTAssertTrue(successSummary.text.contains("12"))

        // UI-test & preference guard for MenuBarExtra insertion
        XCTAssertTrue(
            MenuBarQuickConnectModel.shouldInsertMenuBarExtra(
                menuBarQuickAccessEnabled: true,
                arguments: ["/Applications/AetherTerm.app/Contents/MacOS/ApexTerm"],
                environment: [:]
            )
        )
        XCTAssertFalse(
            MenuBarQuickConnectModel.shouldInsertMenuBarExtra(
                menuBarQuickAccessEnabled: false,
                arguments: ["/Applications/AetherTerm.app/Contents/MacOS/ApexTerm"],
                environment: [:]
            )
        )
        XCTAssertFalse(
            MenuBarQuickConnectModel.shouldInsertMenuBarExtra(
                menuBarQuickAccessEnabled: true,
                arguments: ["ApexTerm", "-UITestMode"],
                environment: [:]
            )
        )
        XCTAssertFalse(
            MenuBarQuickConnectModel.shouldInsertMenuBarExtra(
                menuBarQuickAccessEnabled: true,
                arguments: ["ApexTerm"],
                environment: ["APEX_UI_TEST_REOPEN": "1"]
            )
        )
        XCTAssertFalse(
            MenuBarQuickConnectModel.shouldInsertMenuBarExtra(
                menuBarQuickAccessEnabled: true,
                arguments: ["ApexTerm"],
                environment: ["APEX_QA_UI_RUN_ID": "run-123"]
            )
        )

        // Notification names & single-consumption dispatcher
        XCTAssertEqual(Notification.Name.aetherTermMenuBarConnectSession.rawValue, "AetherTermMenuBarConnectSession")
        XCTAssertEqual(Notification.Name.aetherTermMenuBarNewLocalTerminal.rawValue, "AetherTermMenuBarNewLocalTerminal")

        let dispatcher = MenuBarQuickConnectDispatcher()
        let host = Session(name: "MenuHost", host: "10.0.0.8", username: "root")
        let reqID = dispatcher.enqueueConnectSession(host)
        XCTAssertEqual(dispatcher.consumeRequest(id: reqID), .connectSession(host))
        XCTAssertNil(dispatcher.consumeRequest(id: reqID), "Consuming same request ID twice must return nil to prevent duplicate tabs")

        let localReqID = dispatcher.enqueueNewLocalTerminal()
        XCTAssertEqual(dispatcher.consumeAllPendingRequests(), [.newLocalTerminal])
        XCTAssertNil(dispatcher.consumeRequest(id: localReqID))
    }
}
