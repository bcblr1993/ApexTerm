import XCTest
import AppKit
import SwiftUI
import os
@testable import ApexCore
@testable import ApexSSH
@testable import ApexTerminal
@testable import ApexUI

final class V32TriggerAndURLSecurityTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("V32TriggerURLTests_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    // MARK: - TC-V32-10: Trigger CRUD, Ops Presets, Scope Filters, Codable Compat & Live Sandbox

    @MainActor
    func testTC_V32_10_TriggerCRUDOpsPresetsAndSandboxPreview() throws {
        // 1. Backwards-compatible Codable decoding for legacy JSON & forward-compatible unknown environmentFilter
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "LegacyRule",
          "regexPattern": "ERROR",
          "isCaseSensitive": false,
          "action": { "highlight": { "colorHex": "#FF453A" } },
          "isEnabled": true,
          "cooldownSeconds": 5,
          "environmentFilter": "unknown_future_tier"
        }
        """
        let legacyDecoded = try JSONDecoder().decode(Trigger.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacyDecoded.environmentFilter)
        XCTAssertNil(legacyDecoded.groupFilter)

        // 2. Roundtrip with environmentFilter & groupFilter + applies(to:)
        let scopedTrigger = Trigger(
            name: "Prod OOM",
            regexPattern: "Out of memory",
            action: .notify(title: "OOM"),
            environmentFilter: .prod,
            groupFilter: "CoreCluster"
        )
        let encoded = try JSONEncoder().encode(scopedTrigger)
        let decoded = try JSONDecoder().decode(Trigger.self, from: encoded)
        XCTAssertEqual(decoded.environmentFilter, .prod)
        XCTAssertEqual(decoded.groupFilter, "CoreCluster")

        let prodCore = Session(name: "n1", host: "192.0.2.10", username: "ops", folder: "corecluster", environmentTier: .prod)
        let devCore = Session(name: "n2", host: "192.0.2.11", username: "ops", folder: "CoreCluster", environmentTier: .dev)
        let prodOther = Session(name: "n3", host: "192.0.2.12", username: "ops", folder: "Sandbox", environmentTier: .prod)
        XCTAssertTrue(decoded.applies(to: prodCore))
        XCTAssertFalse(decoded.applies(to: devCore))
        XCTAssertFalse(decoded.applies(to: prodOther))

        // 3. Built-in ops preset library includes OOM, HTTP 5xx, Kernel/Go Panic, Disk Full
        let presetNamesAndPatterns = Trigger.opsPresets.map { ($0.name + " " + $0.regexPattern).lowercased() }.joined(separator: "\n")
        XCTAssertTrue(presetNamesAndPatterns.contains("out of memory"))
        XCTAssertTrue(presetNamesAndPatterns.contains("5xx"))
        XCTAssertTrue(presetNamesAndPatterns.contains("panic"))
        XCTAssertTrue(presetNamesAndPatterns.contains("no space left on device"))

        // 4. SessionStore Trigger CRUD & deduplicated preset import
        let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("trigger_store"))
        let initialCount = store.triggers.count
        XCTAssertGreaterThanOrEqual(initialCount, 3)

        let custom = Trigger(name: "Deadlock", regexPattern: "deadlock detected", action: .highlight(colorHex: "#FF9F0A"))
        store.addTrigger(custom)
        XCTAssertEqual(store.triggers.count, initialCount + 1)

        store.toggleTrigger(id: custom.id)
        XCTAssertEqual(store.triggers.first(where: { $0.id == custom.id })?.isEnabled, false)

        var edited = custom
        edited.name = "Deadlock Updated"
        edited.isEnabled = true
        edited.environmentFilter = .staging
        store.updateTrigger(edited)
        XCTAssertEqual(store.triggers.first(where: { $0.id == custom.id })?.name, "Deadlock Updated")
        XCTAssertEqual(store.triggers.first(where: { $0.id == custom.id })?.environmentFilter, .staging)

        let importedFirst = store.importPresetTriggers(Trigger.opsPresets)
        XCTAssertEqual(importedFirst, Trigger.opsPresets.count)
        let importedSecond = store.importPresetTriggers(Trigger.opsPresets)
        XCTAssertEqual(importedSecond, 0, "Re-importing ops presets must deduplicate cleanly")

        store.deleteTrigger(id: custom.id)
        XCTAssertFalse(store.triggers.contains(where: { $0.id == custom.id }))

        // 5. Live regex preview sandbox
        let matches = TriggerManagerSheet.previewMatches(
            pattern: "(?i)(out of memory|panic:|no space left on device)",
            caseSensitive: false,
            in: TriggerManagerSheet.defaultSandboxLogText
        )
        XCTAssertEqual(matches.count, 3)

        // 6. TriggerManagerSheet renders cleanly
        let sheet = TriggerManagerSheet(store: store, settings: AppSettings.shared)
        let host = NSHostingView(rootView: sheet.apexTheme())
        host.frame = NSRect(x: 0, y: 0, width: 720, height: 520)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.subviews.count, 0)
    }

    // MARK: - TC-V32-11: Session Extensions, BatchCommandTemplate iCloud v2 Sync & AppSettings Defaults

    @MainActor
    func testTC_V32_11_SessionFieldsBatchTemplateCloudSyncAndAppSettings() async throws {
        // 1. Legacy Session JSON backwards compatibility + new fields roundtrip
        let legacySessionJSON = """
        {
          "id": "22222222-2222-2222-2222-222222222222",
          "name": "LegacyHost",
          "host": "192.0.2.20",
          "port": 22,
          "username": "ops",
          "authMethod": { "agent": {} }
        }
        """
        let decodedLegacy = try JSONDecoder().decode(Session.self, from: Data(legacySessionJSON.utf8))
        XCTAssertFalse(decodedLegacy.isPinned)
        XCTAssertNil(decodedLegacy.lastConnectedAt)
        XCTAssertNil(decodedLegacy.shellIntegrationEnabled)
        XCTAssertNil(decodedLegacy.tmuxSessionName)

        let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("session_ext"))
        let s = Session(
            name: "EdgeNode",
            host: "198.51.100.15",
            username: "deploy",
            isPinned: false,
            shellIntegrationEnabled: true,
            tmuxSessionName: "ops-main"
        )
        store.addSession(s)
        XCTAssertFalse(store.sessions[0].isPinned)
        store.togglePin(sessionID: s.id)
        XCTAssertTrue(store.sessions[0].isPinned)
        let connectedAt = Date(timeIntervalSince1970: 1_765_000_000)
        store.markConnected(sessionID: s.id, at: connectedAt)
        XCTAssertEqual(store.sessions[0].lastConnectedAt, connectedAt)

        // 2. iCloud v2 roundtrip & Smart Merge with BatchCommandTemplate + new Trigger/Session fields
        let cloudDir = tempDir.appendingPathComponent("cloud_v32", isDirectory: true)
        let backend = FileSystemCloudStorageBackend(cloudDirectory: cloudDir)

        let suiteA = "v32.sync.A.\(UUID().uuidString)"
        let suiteB = "v32.sync.B.\(UUID().uuidString)"
        let defaultsA = UserDefaults(suiteName: suiteA)!
        let defaultsB = UserDefaults(suiteName: suiteB)!
        defer {
            defaultsA.removePersistentDomainAndPlist(forName: suiteA)
            defaultsB.removePersistentDomainAndPlist(forName: suiteB)
        }

        let tplStoreA = BatchCommandTemplateStore(defaults: defaultsA, storageKey: "tplA")
        let tplStoreB = BatchCommandTemplateStore(defaults: defaultsB, storageKey: "tplB")
        let customTpl = tplStoreA.addTemplate(name: "检查 Nginx", command: "nginx -t && systemctl reload nginx", category: "Web")

        let storeA = SessionStore(baseDirectory: tempDir.appendingPathComponent("macA"))
        storeA.addSession(Session(
            name: "Pinned-Prod",
            host: "203.0.113.10",
            username: "ops",
            environmentTier: .prod,
            isPinned: true,
            shellIntegrationEnabled: false,
            tmuxSessionName: "prod-tmux"
        ))
        storeA.addTrigger(Trigger(
            name: "Prod-Only-5xx",
            regexPattern: "502 Bad Gateway",
            action: .notify(title: "502 Alert"),
            environmentFilter: .prod,
            groupFilter: "Gateway"
        ))

        let managerA = iCloudSyncManager(
            storageBackend: backend,
            sessionStore: storeA,
            batchTemplateStore: tplStoreA,
            deviceId: "mac-a",
            deviceName: "Mac A"
        )
        _ = try await managerA.syncNow()

        let storeB = SessionStore(baseDirectory: tempDir.appendingPathComponent("macB"))
        let managerB = iCloudSyncManager(
            storageBackend: backend,
            sessionStore: storeB,
            batchTemplateStore: tplStoreB,
            deviceId: "mac-b",
            deviceName: "Mac B"
        )
        let preview = try await managerB.previewDiff()
        XCTAssertTrue(preview.added.contains(where: { $0.domain == .batchTemplate && $0.entityId == customTpl.id }))

        _ = try await managerB.syncNow()
        XCTAssertTrue(tplStoreB.customTemplates.contains(where: { $0.id == customTpl.id && $0.name == "检查 Nginx" }))
        let syncedSession = try XCTUnwrap(storeB.sessions.first(where: { $0.name == "Pinned-Prod" }))
        XCTAssertTrue(syncedSession.isPinned)
        XCTAssertEqual(syncedSession.shellIntegrationEnabled, false)
        XCTAssertEqual(syncedSession.tmuxSessionName, "prod-tmux")
        let syncedTrigger = try XCTUnwrap(storeB.triggers.first(where: { $0.name == "Prod-Only-5xx" }))
        XCTAssertEqual(syncedTrigger.environmentFilter, .prod)
        XCTAssertEqual(syncedTrigger.groupFilter, "Gateway")

        // 3. AppSettings defaults and resetToDefaults()
        let settings = AppSettings.shared
        let prevShell = settings.autoShellIntegrationEnabled
        let prevMulti = settings.multilinePasteGuardEnabled
        let prevProd = settings.prodPasteGuardEnabled
        defer {
            settings.autoShellIntegrationEnabled = prevShell
            settings.multilinePasteGuardEnabled = prevMulti
            settings.prodPasteGuardEnabled = prevProd
        }
        settings.autoShellIntegrationEnabled = false
        settings.multilinePasteGuardEnabled = false
        settings.prodPasteGuardEnabled = false
        settings.resetToDefaults()
        XCTAssertTrue(settings.autoShellIntegrationEnabled)
        XCTAssertTrue(settings.multilinePasteGuardEnabled)
        XCTAssertTrue(settings.prodPasteGuardEnabled)
    }

    // MARK: - TC-V32-16: IncomingURLRouter Parsing & Malicious Injection Rejection

    func testTC_V32_16_IncomingURLRouterParsingAndInjectionRejection() throws {
        // Valid ssh:// URLs
        let ssh1 = try IncomingURLRouter.parse(XCTUnwrap(URL(string: "ssh://ops@192.0.2.10:2222"))).get()
        XCTAssertEqual(ssh1.scheme, "ssh")
        XCTAssertEqual(ssh1.username, "ops")
        XCTAssertEqual(ssh1.host, "192.0.2.10")
        XCTAssertEqual(ssh1.port, 2222)

        let ssh2 = try IncomingURLRouter.parse(XCTUnwrap(URL(string: "ssh://bastion.example.test"))).get()
        XCTAssertNil(ssh2.username)
        XCTAssertEqual(ssh2.host, "bastion.example.test")
        XCTAssertEqual(ssh2.port, 22)

        // Valid aetherterm://connect URLs
        let targetID = UUID()
        let aether1 = try IncomingURLRouter.parse(
            XCTUnwrap(URL(string: "aetherterm://connect?host=198.51.100.5&user=deploy&port=2200&name=EdgeAPI"))
        ).get()
        XCTAssertEqual(aether1.host, "198.51.100.5")
        XCTAssertEqual(aether1.username, "deploy")
        XCTAssertEqual(aether1.port, 2200)
        XCTAssertEqual(aether1.displayName, "EdgeAPI")

        let aetherById = try IncomingURLRouter.parse(
            XCTUnwrap(URL(string: "aetherterm://connect?sessionId=\(targetID.uuidString)"))
        ).get()
        XCTAssertEqual(aetherById.sessionId, targetID)

        // Malicious URL injections MUST be rejected
        let maliciousURLs = [
            "ssh://ops@192.0.2.10:22?ProxyCommand=id",
            "ssh://ops@192.0.2.10:22?-o=ProxyCommand=touch%20/tmp/pwn",
            "ssh://-oProxyCommand=id@192.0.2.10",
            "ssh://ops@192.0.2.10;rm%20-rf%20/",
            "ssh://ops:plaintextpass@192.0.2.10",
            "aetherterm://connect?host=192.0.2.10&user=ops&ProxyCommand=nc",
            "aetherterm://connect?host=192.0.2.10&user=ops&LocalCommand=id",
            "aetherterm://connect?host=192.0.2.10%0aProxyCommand=id",
            "aetherterm://connect?host=192.0.2.10%26whoami",
            "aetherterm://connect?target=ssh%20-o%20ProxyCommand=id%20ops@192.0.2.10",
            "aetherterm://connect?host=192.0.2.10&port=70000"
        ]
        for raw in maliciousURLs {
            if let url = URL(string: raw) {
                let res = IncomingURLRouter.parse(url)
                if case .success = res {
                    XCTFail("Malicious URL must be rejected: \(raw)")
                }
            }
        }
    }

    // MARK: - TC-V32-17: Lock-Screen Deferral Queue, App/Packaging Registration & QuickConnect Parser

    @MainActor
    func testTC_V32_17_URLRouterLockDeferralPackagingAndQuickConnect() throws {
        // 1. Lock-screen deferral queue + NotificationCenter dispatch upon unlock
        let lockState = OSAllocatedUnfairLock(initialState: true)
        let nc = NotificationCenter()
        let router = IncomingURLRouter(
            isLockedProvider: { lockState.withLock { $0 } },
            notificationCenter: nc
        )
        let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("url_defer"))
        let saved = Session(name: "SavedProd", host: "203.0.113.44", port: 2222, username: "ops")
        store.addSession(saved)

        let dispatchedSessions = OSAllocatedUnfairLock<[Session]>(initialState: [])
        let token = nc.addObserver(forName: IncomingURLRouter.connectSessionNotification, object: nil, queue: nil) { note in
            if let session = note.object as? Session {
                dispatchedSessions.withLock { $0.append(session) }
            }
        }
        defer { nc.removeObserver(token) }

        let url = try XCTUnwrap(URL(string: "ssh://ops@203.0.113.44:2222"))
        XCTAssertTrue(router.handle(url: url, sessionStore: store))
        XCTAssertEqual(router.pendingRequests.count, 1)
        XCTAssertTrue(dispatchedSessions.withLock { $0.isEmpty }, "URL connection must stay queued while locked")

        lockState.withLock { $0 = false }
        router.flushPendingIfUnlocked(sessionStore: store)
        XCTAssertTrue(router.pendingRequests.isEmpty)
        XCTAssertEqual(dispatchedSessions.withLock { $0.count }, 1)
        XCTAssertEqual(dispatchedSessions.withLock { $0.first?.id }, saved.id, "Should resolve to saved matching session")

        // 2. QuickConnect parser (valid + injection rejection)
        let q1 = SessionStore.parseQuickConnect("ops@192.0.2.30")
        XCTAssertEqual(q1, QuickConnectTarget(username: "ops", host: "192.0.2.30", port: 22))

        let q2 = SessionStore.parseQuickConnect("ops@192.0.2.30:2222")
        XCTAssertEqual(q2, QuickConnectTarget(username: "ops", host: "192.0.2.30", port: 2222))

        let q3 = SessionStore.parseQuickConnect("ssh -p 2202 -i ~/.ssh/id_ed25519 deploy@app.example.test")
        XCTAssertEqual(q3, QuickConnectTarget(username: "deploy", host: "app.example.test", port: 2202, identityPath: "~/.ssh/id_ed25519"))

        XCTAssertNil(SessionStore.parseQuickConnect("ssh -o ProxyCommand=id ops@192.0.2.30"))
        XCTAssertNil(SessionStore.parseQuickConnect("ssh -oProxyCommand=id ops@192.0.2.30"))
        XCTAssertNil(SessionStore.parseQuickConnect("ssh -F /tmp/cfg ops@192.0.2.30"))
        XCTAssertNil(SessionStore.parseQuickConnect("ops@192.0.2.30; touch /tmp/x"))
        XCTAssertNil(SessionStore.parseQuickConnect("ssh ops@192.0.2.30 whoami"))
        XCTAssertNil(SessionStore.parseQuickConnect("ops@192.0.2.30:99999"))

        // 3. Packaging Info.plist URL schemes + ApexTermApp wiring
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let buildScript = try String(contentsOf: root.appendingPathComponent("scripts/build_app.sh"), encoding: .utf8)
        XCTAssertTrue(buildScript.contains("CFBundleURLTypes"))
        XCTAssertTrue(buildScript.contains("<string>ssh</string>"))
        XCTAssertTrue(buildScript.contains("<string>aetherterm</string>"))

        let appSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexTerm/ApexTermApp.swift"), encoding: .utf8)
        XCTAssertTrue(appSource.contains("IncomingURLRouter.shared.flushPendingIfUnlocked"))
        XCTAssertTrue(appSource.contains("IncomingURLRouter.isSupportedURL"))
    }

    // MARK: - TC-V32-20: Settings 6-Tab Invariant, L10n Coverage & Prominent Button Contrast

    @MainActor
    func testTC_V32_20_SettingsSixTabsAndL10nCleanup() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

        // 1. SettingsView preserves exact 6 tabs and >= 700pt width
        XCTAssertGreaterThanOrEqual(SettingsView.contentWidth, 700)
        let settingsSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexUI/Settings/SettingsView.swift"), encoding: .utf8)
        let tabItemCount = settingsSource.components(separatedBy: ".tabItem {").count - 1
        XCTAssertEqual(tabItemCount, 6, "SettingsView must keep strictly 6 toolbar tabs (TC-REV-14)")
        XCTAssertTrue(settingsSource.contains("TriggerManagerSheet("))
        XCTAssertTrue(settingsSource.contains("autoShellIntegrationEnabled"))
        XCTAssertTrue(settingsSource.contains("multilinePasteGuardEnabled"))
        XCTAssertTrue(settingsSource.contains("prodPasteGuardEnabled"))

        // 2. AppLockOverlayView & AboutView eliminate hardcoded Chinese strings and .apexProminentButton()
        let lockSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexUI/Security/AppLockOverlayView.swift"), encoding: .utf8)
        XCTAssertFalse(containsCJKCharacters(lockSource), "AppLockOverlayView must use L10n instead of hardcoded Chinese")

        let aboutSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexUI/About/AboutView.swift"), encoding: .utf8)
        XCTAssertFalse(containsCJKCharacters(aboutSource), "AboutView must use L10n instead of hardcoded Chinese")
        XCTAssertFalse(aboutSource.contains(".apexProminentButton()"), "AboutView should use ApexActionButton(..., isProminent: true)")

        let lockHost = NSHostingView(rootView: AppLockOverlayView().apexTheme())
        lockHost.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
        lockHost.layoutSubtreeIfNeeded()

        let aboutHost = NSHostingView(rootView: AboutView().apexTheme())
        aboutHost.frame = NSRect(x: 0, y: 0, width: 560, height: 460)
        aboutHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(aboutHost.subviews.count, 0)
    }

    private func containsCJKCharacters(_ text: String) -> Bool {
        // Strip comments before checking for hardcoded CJK UI literals
        let codeOnly = text
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        return codeOnly.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
        }
    }
}
