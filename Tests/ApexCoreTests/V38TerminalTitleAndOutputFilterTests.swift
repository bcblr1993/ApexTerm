import XCTest
import os
@testable import ApexCore

/// Pure in-memory `UserDefaults` double so `swift test` never touches `cfprefsd`
/// or leaks orphaned `.plist` files in `~/Library/Preferences/`.
private final class V38InMemoryUserDefaults: UserDefaults, @unchecked Sendable {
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

    override func stringArray(forKey defaultName: String) -> [String]? {
        object(forKey: defaultName) as? [String]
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
final class V38TerminalTitleAndOutputFilterTests: XCTestCase {

    // MARK: - 1. CommandBlockStatusFilter Metadata & Codable Round-Trip

    func testCommandBlockStatusFilterMetadataAndCodableRoundtrip() throws {
        XCTAssertEqual(
            CommandBlockStatusFilter.allCases,
            [.all, .failedOnly, .bookmarked]
        )
        XCTAssertEqual(CommandBlockStatusFilter.all.displayName, "全部")
        XCTAssertEqual(CommandBlockStatusFilter.failedOnly.displayName, "仅失败")
        XCTAssertEqual(CommandBlockStatusFilter.bookmarked.displayName, "已收藏")

        for filter in CommandBlockStatusFilter.allCases {
            XCTAssertFalse(filter.id.isEmpty)
            XCTAssertFalse(filter.iconName.isEmpty)
            let encoded = try JSONEncoder().encode(filter)
            let decoded = try JSONDecoder().decode(CommandBlockStatusFilter.self, from: encoded)
            XCTAssertEqual(decoded, filter)
        }
    }

    // MARK: - 2. Status Filtering (.all / .failedOnly / .bookmarked)

    func testStatusFilteringAllFailedOnlyAndBookmarked() {
        let baseDate = Date(timeIntervalSince1970: 1_765_000_000)
        let okRecord = CommandBlockSnapshot(
            commandText: "kubectl get pods -n prod",
            workingDirectory: "/home/ops",
            startedAt: baseDate,
            finishedAt: baseDate.addingTimeInterval(0.45),
            durationMs: 450,
            exitCode: 0
        )
        let failedRecord = CommandBlockSnapshot(
            commandText: "systemctl restart nginx",
            workingDirectory: "/etc/nginx",
            startedAt: baseDate.addingTimeInterval(10),
            finishedAt: baseDate.addingTimeInterval(11.2),
            durationMs: 1200,
            exitCode: 1
        )
        let killedRecord = CommandBlockSnapshot(
            commandText: "python3 train.py --batch 512",
            workingDirectory: "/srv/ml",
            startedAt: baseDate.addingTimeInterval(20),
            finishedAt: baseDate.addingTimeInterval(85),
            durationMs: 65_000,
            exitCode: 137
        )
        let runningRecord = CommandBlockSnapshot(
            commandText: "tail -f /var/log/syslog",
            workingDirectory: "/var/log",
            startedAt: baseDate.addingTimeInterval(90),
            finishedAt: nil,
            durationMs: nil,
            exitCode: nil
        )
        let records = [okRecord, failedRecord, killedRecord, runningRecord]

        var inspector = CommandBlockInspectorModel()
        let paneID = UUID()
        _ = inspector.toggleBookmark(for: okRecord, scopeID: paneID)

        let allFiltered = inspector.filter(records, statusFilter: .all, query: "", scopeID: paneID)
        XCTAssertEqual(allFiltered.map(\.id), [okRecord.id, failedRecord.id, killedRecord.id, runningRecord.id])

        // .failedOnly strictly includes exitCode != nil && exitCode != 0 (excludes 0 and nil in-flight)
        let failedFiltered = inspector.filter(records, statusFilter: .failedOnly, query: "", scopeID: paneID)
        XCTAssertEqual(failedFiltered.map(\.id), [failedRecord.id, killedRecord.id])

        let bookmarkedFiltered = inspector.filter(records, statusFilter: .bookmarked, query: "", scopeID: paneID)
        XCTAssertEqual(bookmarkedFiltered.map(\.id), [okRecord.id])
    }

    // MARK: - 3. Keyword Search Across Command + Working Directory + Output Preview

    func testKeywordFilteringAcrossCommandWorkingDirectoryAndOutputPreview() {
        let baseDate = Date(timeIntervalSince1970: 1_765_000_000)
        let r1 = CommandBlockSnapshot(
            commandText: "curl -i http://127.0.0.1:8080/healthz",
            workingDirectory: "/srv/payments-api",
            startedAt: baseDate,
            durationMs: 120,
            exitCode: 7
        )
        let r2 = CommandBlockSnapshot(
            commandText: "dmesg -T | tail -n 50",
            workingDirectory: "/root",
            startedAt: baseDate.addingTimeInterval(5),
            durationMs: 35,
            exitCode: 0
        )
        let r3 = CommandBlockSnapshot(
            commandText: "nginx -t",
            workingDirectory: "/etc/nginx/conf.d",
            startedAt: baseDate.addingTimeInterval(10),
            durationMs: 18,
            exitCode: 1
        )
        let outputs: [UUID: String] = [
            r1.id: "curl: (7) Failed to connect to 127.0.0.1 port 8080: Connection refused",
            r2.id: "[14:02:11] Out of memory: Killed process 4412 (java) oom-killer",
            r3.id: "nginx: [emerg] unknown directive \"proxy_passs\" in /etc/nginx/conf.d/upstreams.conf:19"
        ]
        let records = [r1, r2, r3]
        let inspector = CommandBlockInspectorModel()

        // Match via output preview + command token (with leading `!` Command Palette prefix)
        let oomHits = inspector.filter(
            records,
            statusFilter: .all,
            query: "!oom-killer dmesg",
            outputPreviewProvider: { outputs[$0.id] }
        )
        XCTAssertEqual(oomHits.map(\.id), [r2.id])

        // Match via working directory + output preview token
        let paymentHits = inspector.filter(
            records,
            statusFilter: .failedOnly,
            query: "!/srv/payments refused",
            outputPreviewProvider: { outputs[$0.id] }
        )
        XCTAssertEqual(paymentHits.map(\.id), [r1.id])

        // Combined .failedOnly + output keyword excludes exitCode 0 record even if query is broad
        let failedConfHits = inspector.filter(
            records,
            statusFilter: .failedOnly,
            query: "upstreams.conf",
            outputPreviewProvider: { outputs[$0.id] }
        )
        XCTAssertEqual(failedConfHits.map(\.id), [r3.id])

        // Boundary: maxResults <= 0 returns empty
        XCTAssertTrue(
            inspector.filter(records, statusFilter: .all, query: "!", maxResults: 0).isEmpty
        )
    }

    // MARK: - 4. Per-Pane Bookmark Scope & Optional Persisted Starred Commands

    func testBookmarkTogglePerPaneScopeAndPersistedStarredCommandsIsolation() {
        let memDefaults = V38InMemoryUserDefaults()
        let paneA = UUID()
        let paneB = UUID()

        let recA = CommandBlockSnapshot(
            commandText: "kubectl rollout status deploy/core-gateway",
            workingDirectory: "/home/ops",
            startedAt: Date(),
            durationMs: 820,
            exitCode: 0
        )
        let recSameCmdNewRun = CommandBlockSnapshot(
            commandText: "  kubectl rollout status deploy/core-gateway  ",
            workingDirectory: "/home/ops",
            startedAt: Date().addingTimeInterval(30),
            durationMs: 610,
            exitCode: 0
        )
        let recEmptyCmd = CommandBlockSnapshot(
            commandText: "   ",
            workingDirectory: "/tmp",
            startedAt: Date(),
            durationMs: 10,
            exitCode: 1
        )

        var inspector = CommandBlockInspectorModel(defaults: memDefaults)

        // 1. In-memory bookmark isolated to paneA
        XCTAssertTrue(inspector.toggleBookmark(for: recA, scopeID: paneA, persistCommand: false))
        XCTAssertTrue(inspector.isBookmarked(recA, scopeID: paneA))
        XCTAssertFalse(inspector.isBookmarked(recA, scopeID: paneB))
        XCTAssertFalse(inspector.isBookmarked(recSameCmdNewRun, scopeID: paneA))

        // 2. Empty command record can still be bookmarked in-memory by ID without polluting starredCommands
        XCTAssertTrue(inspector.toggleBookmark(for: recEmptyCmd, scopeID: paneA, persistCommand: true, defaults: memDefaults))
        XCTAssertTrue(inspector.isBookmarked(recEmptyCmd, scopeID: paneA))
        XCTAssertTrue(inspector.starredCommands.isEmpty)

        // 3. Persisting a starred command makes future runs & reloaded models recognize it, and unbookmarking clears both
        _ = inspector.toggleBookmark(for: recA, scopeID: paneA, persistCommand: false) // unstar first
        XCTAssertFalse(inspector.isBookmarked(recA, scopeID: paneA))

        XCTAssertTrue(inspector.toggleBookmark(for: recA, scopeID: paneA, persistCommand: true, defaults: memDefaults))
        XCTAssertTrue(inspector.isBookmarked(recA, scopeID: paneA))
        XCTAssertTrue(inspector.isBookmarked(recSameCmdNewRun, scopeID: paneB))

        let reloaded = CommandBlockInspectorModel(defaults: memDefaults)
        XCTAssertTrue(reloaded.isBookmarked(recSameCmdNewRun, scopeID: paneB))

        // Clearing paneA scope removes recEmptyCmd ID bookmark but keeps persisted starred command
        inspector.clearScope(paneA)
        XCTAssertFalse(inspector.isBookmarked(recEmptyCmd, scopeID: paneA))
        XCTAssertTrue(inspector.isBookmarked(recSameCmdNewRun, scopeID: paneA))

        // Unstarring a record matched via starredCommands removes it cleanly and persists removal
        XCTAssertFalse(inspector.toggleBookmark(for: recSameCmdNewRun, scopeID: paneB, persistCommand: true, defaults: memDefaults))
        XCTAssertFalse(inspector.isBookmarked(recSameCmdNewRun, scopeID: paneB))
        XCTAssertFalse(CommandBlockInspectorModel(defaults: memDefaults).isBookmarked(recA, scopeID: paneA))
    }

    // MARK: - 5. 1-Click Incident Markdown Export & Secret Redaction / Fence Safety

    func testIncidentMarkdownReportFormattingRedactionAndFenceEscapeSafety() {
        let started = Date(timeIntervalSince1970: 1_765_100_000)
        let record = CommandBlockSnapshot(
            commandText: "curl -H \"Authorization: Bearer sk-live-9988776655\" https://admin:hunter2@api.internal/v1/deploy\u{001B}[0m",
            workingDirectory: "/srv/deploy",
            startedAt: started,
            finishedAt: started.addingTimeInterval(2.35),
            durationMs: 2350,
            exitCode: 22
        )
        let rawOutput = """
        \u{001B}[31mHTTP/1.1 500 Internal Server Error\u{001B}[0m\r
        api_key=super_secret_value_123\r
        Response snippet:
        ```json
        {"error": "upstream timeout"}
        ```
        -----BEGIN RSA PRIVATE KEY-----
        MIIEpAIBAAKCAQEAtestkeypayload
        -----END RSA PRIVATE KEY-----
        """

        let utc = TimeZone(secondsFromGMT: 0)!
        let redactedReport = CommandBlockInspectorModel.formatMarkdownReport(
            for: record,
            hostLabel: "ops@prod-gw-01:22",
            output: rawOutput,
            redactSecrets: true,
            timeZone: utc
        )

        // Metadata assertions
        XCTAssertTrue(redactedReport.contains("ops@prod-gw-01:22"))
        XCTAssertTrue(redactedReport.contains("/srv/deploy"))
        XCTAssertTrue(redactedReport.contains("2.35s"))
        XCTAssertTrue(redactedReport.contains("22"))

        // Secret redaction assertions (zero plaintext secret leakage + ANSI stripped)
        XCTAssertFalse(redactedReport.contains("sk-live-9988776655"))
        XCTAssertFalse(redactedReport.contains("hunter2"))
        XCTAssertFalse(redactedReport.contains("super_secret_value_123"))
        XCTAssertFalse(redactedReport.contains("MIIEpAIBAAKCAQEAtestkeypayload"))
        XCTAssertFalse(redactedReport.contains("\u{001B}["))
        XCTAssertTrue(redactedReport.contains("[REDACTED"))

        // Fence breakout safety: because output contains ```json ... ```, outer console fence widens to ````console
        XCTAssertTrue(redactedReport.contains("````console\n"))
        XCTAssertTrue(redactedReport.hasSuffix("\n````") || redactedReport.contains("\n````\n"))

        // Standard 3-backtick fence when output has no backtick runs & optional unredacted mode
        let simpleRecord = CommandBlockSnapshot(
            commandText: "uname -sr",
            workingDirectory: "~",
            startedAt: started,
            durationMs: 12,
            exitCode: 0
        )
        let plainReport = CommandBlockInspectorModel.formatMarkdownReport(
            for: simpleRecord,
            hostLabel: "本地终端",
            output: "Darwin 25.0.0\ntoken=keep_when_disabled",
            redactSecrets: false,
            timeZone: utc
        )
        XCTAssertTrue(plainReport.contains("```console\n$ uname -sr\nDarwin 25.0.0\ntoken=keep_when_disabled\n```"))
    }

    // MARK: - 6. Dynamic Remote Terminal Title (OSC 0/2) Sanitization & Duplicate Hiding

    func testDynamicTerminalTitleSanitizationAndDuplicateSuppression() {
        // Strips ANSI escapes, C0/C1 controls, BEL, newlines, and Bidi Trojan-Source overrides
        let maliciousRaw = "  \u{001B}[32mops@web01:\u{0007}\u{202E}vim\r\n/etc/nginx/nginx.conf\u{009B}0m  "
        let sanitized = TerminalDynamicTitleFormatter.sanitize(maliciousRaw)
        XCTAssertEqual(sanitized, "ops@web01:vim /etc/nginx/nginx.conf")

        // Empty / control-only titles sanitize to nil
        XCTAssertNil(TerminalDynamicTitleFormatter.sanitize(nil))
        XCTAssertNil(TerminalDynamicTitleFormatter.sanitize(""))
        XCTAssertNil(TerminalDynamicTitleFormatter.sanitize("   \r\n\t\u{0007}\u{202E}  "))

        // Overlong titles clamp cleanly without crashing on multi-scalar emoji grapheme clusters
        let longEmojiTitle = String(repeating: "🚀", count: 200)
        let clamped = TerminalDynamicTitleFormatter.sanitize(longEmojiTitle)
        XCTAssertNotNil(clamped)
        XCTAssertLessThanOrEqual(clamped?.count ?? 999, TerminalDynamicTitleFormatter.maxDisplayLength + 1)

        // Hidden when showDynamicTerminalTitle is disabled
        XCTAssertNil(
            TerminalDynamicTitleFormatter.resolvedDisplayTitle(
                rawDynamicTitle: "htop",
                sessionTitle: "Prod Web 01",
                customTabTitle: nil,
                paneTitle: "Prod Web 01",
                isEnabled: false
            )
        )

        // Hidden when identical to sessionTitle, customTabTitle, or split paneTitle
        XCTAssertNil(
            TerminalDynamicTitleFormatter.resolvedDisplayTitle(
                rawDynamicTitle: "  Prod Web 01  ",
                sessionTitle: "Prod Web 01",
                customTabTitle: nil,
                paneTitle: "Prod Web 01",
                isEnabled: true
            )
        )
        XCTAssertNil(
            TerminalDynamicTitleFormatter.resolvedDisplayTitle(
                rawDynamicTitle: "Custom Alias",
                sessionTitle: "Prod Web 01",
                customTabTitle: "Custom Alias",
                paneTitle: "Prod Web 01",
                isEnabled: true
            )
        )
        XCTAssertNil(
            TerminalDynamicTitleFormatter.resolvedDisplayTitle(
                rawDynamicTitle: "Prod Web 01 (分屏)",
                sessionTitle: "Prod Web 01",
                customTabTitle: nil,
                paneTitle: "Prod Web 01 (分屏)",
                isEnabled: true
            )
        )

        // Displayed when enabled and distinct
        XCTAssertEqual(
            TerminalDynamicTitleFormatter.resolvedDisplayTitle(
                rawDynamicTitle: "nvim /srv/app/config.yaml",
                sessionTitle: "Prod Web 01",
                customTabTitle: nil,
                paneTitle: "Prod Web 01 (分屏)",
                isEnabled: true
            ),
            "nvim /srv/app/config.yaml"
        )
    }

    // MARK: - 7. AppSettings.showDynamicTerminalTitle Persistence & resetToDefaults()

    func testAppSettingsShowDynamicTerminalTitlePersistenceAndResetToDefaults() {
        let memDefaults = V38InMemoryUserDefaults()
        let settings = AppSettings(defaults: memDefaults)

        // Default is true
        XCTAssertTrue(settings.showDynamicTerminalTitle)

        let changeNotifications = OSAllocatedUnfairLock(initialState: 0)
        let token = NotificationCenter.default.addObserver(
            forName: AppSettings.didChangeNotification,
            object: settings,
            queue: nil
        ) { _ in
            changeNotifications.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        settings.showDynamicTerminalTitle = false
        XCTAssertFalse(settings.showDynamicTerminalTitle)
        XCTAssertGreaterThanOrEqual(changeNotifications.withLock { $0 }, 1)

        // Persisted in injected in-memory UserDefaults
        let reloaded = AppSettings(defaults: memDefaults)
        XCTAssertFalse(reloaded.showDynamicTerminalTitle)

        // resetToDefaults() restores true
        reloaded.resetToDefaults()
        XCTAssertTrue(reloaded.showDynamicTerminalTitle)
        XCTAssertTrue(AppSettings(defaults: memDefaults).showDynamicTerminalTitle)
    }

    // MARK: - 8. Prompt Jump Notification Names & Key-Window Guard

    func testPromptJumpNotificationsAndKeyWindowGuard() {
        XCTAssertEqual(Notification.Name.aetherTermJumpPreviousPrompt.rawValue, "aetherTermJumpPreviousPrompt")
        XCTAssertEqual(Notification.Name.aetherTermJumpNextPrompt.rawValue, "aetherTermJumpNextPrompt")

        let center = NotificationCenter()
        let receivedNames = OSAllocatedUnfairLock(initialState: [String]())
        let prevObs = center.addObserver(forName: .aetherTermJumpPreviousPrompt, object: nil, queue: nil) { note in
            let raw = note.name.rawValue
            receivedNames.withLock { $0.append(raw) }
        }
        let nextObs = center.addObserver(forName: .aetherTermJumpNextPrompt, object: nil, queue: nil) { note in
            let raw = note.name.rawValue
            receivedNames.withLock { $0.append(raw) }
        }
        defer {
            center.removeObserver(prevObs)
            center.removeObserver(nextObs)
        }

        // Suppressed when locked, not workspace window, no key window, or modal sheet attached
        XCTAssertFalse(
            PromptJumpDispatcher.postIfEligible(
                direction: .previous,
                isLocked: true,
                isWorkspaceWindow: true,
                hasEligibleKeyWindow: true,
                notificationCenter: center
            )
        )
        XCTAssertFalse(
            PromptJumpDispatcher.postIfEligible(
                direction: .previous,
                isLocked: false,
                isWorkspaceWindow: false,
                hasEligibleKeyWindow: true,
                notificationCenter: center
            )
        )
        XCTAssertFalse(
            PromptJumpDispatcher.postIfEligible(
                direction: .next,
                isLocked: false,
                isWorkspaceWindow: true,
                hasEligibleKeyWindow: false,
                notificationCenter: center
            )
        )
        XCTAssertTrue(receivedNames.withLock { $0.isEmpty })

        // Dispatches cleanly when unlocked + active workspace key window
        XCTAssertTrue(
            PromptJumpDispatcher.postIfEligible(
                direction: .previous,
                isLocked: false,
                isWorkspaceWindow: true,
                hasEligibleKeyWindow: true,
                notificationCenter: center
            )
        )
        XCTAssertTrue(
            PromptJumpDispatcher.postIfEligible(
                direction: .next,
                isLocked: false,
                isWorkspaceWindow: true,
                hasEligibleKeyWindow: true,
                notificationCenter: center
            )
        )
        XCTAssertEqual(receivedNames.withLock { $0 }, ["aetherTermJumpPreviousPrompt", "aetherTermJumpNextPrompt"])
    }
}
