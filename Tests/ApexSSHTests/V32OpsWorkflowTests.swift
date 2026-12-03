import XCTest
import AppKit
import SwiftUI
@testable import ApexCore
@testable import ApexSSH
@testable import ApexTerminal
@testable import ApexUI

final class V32OpsWorkflowTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("V32OpsWorkflowTests_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    // MARK: - TC-V32-14: Sidebar Smart Filters, Pinning Sort & Quick Connect Ephemeral-to-Saved Flow

    @MainActor
    func testTC_V32_14_SidebarSmartFiltersPinSortAndQuickConnectSaveFlow() throws {
        let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("sidebar_store"))

        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let devOld = Session(
            name: "dev-worker-01",
            host: "10.10.0.1",
            username: "dev",
            folder: "Backend",
            environmentTier: .dev,
            isPinned: false,
            lastConnectedAt: now.addingTimeInterval(-3600)
        )
        let prodRecent = Session(
            name: "prod-api-01",
            host: "10.20.0.1",
            username: "ops",
            folder: "Backend",
            environmentTier: .prod,
            isPinned: false,
            lastConnectedAt: now.addingTimeInterval(-60)
        )
        let stagingPinned = Session(
            name: "staging-gw",
            host: "10.30.0.1",
            username: "deploy",
            folder: "Backend",
            environmentTier: .staging,
            isPinned: true,
            lastConnectedAt: nil
        )
        let prodOffline = Session(
            name: "prod-db-01",
            host: "10.20.0.2",
            username: "dba",
            folder: "Database",
            environmentTier: .prod,
            isPinned: false,
            lastConnectedAt: nil
        )

        store.addSession(devOld)
        store.addSession(prodRecent)
        store.addSession(stagingPinned)
        store.addSession(prodOffline)

        let onlineIDs: Set<UUID> = [prodRecent.id]

        // 1. Pinned filter & pin-first sorting
        let allInBackend = SidebarView.sessions(
            in: "Backend",
            from: store.sessions,
            searchFilter: "",
            smartFilter: .all,
            connectedSessionIDs: onlineIDs
        )
        XCTAssertEqual(allInBackend.first?.id, stagingPinned.id, "Pinned sessions must always sort first")
        XCTAssertEqual(allInBackend[1].id, prodRecent.id, "Online sessions should sort before offline unpinned sessions")

        let pinnedOnly = SidebarView.sessions(
            in: "Backend",
            from: store.sessions,
            searchFilter: "",
            smartFilter: .pinned,
            connectedSessionIDs: onlineIDs
        )
        XCTAssertEqual(pinnedOnly.map(\.id), [stagingPinned.id])

        // 2. Toggle pin via SessionStore
        store.togglePin(sessionID: prodOffline.id)
        XCTAssertTrue(store.sessions.first(where: { $0.id == prodOffline.id })?.isPinned == true)

        // 3. Recent filter sorts descending by lastConnectedAt (with pinned first)
        let recentBackend = SidebarView.sessions(
            in: "Backend",
            from: store.sessions,
            searchFilter: "",
            smartFilter: .recent,
            connectedSessionIDs: onlineIDs
        )
        XCTAssertEqual(recentBackend.map(\.id), [prodRecent.id, devOld.id])

        // 4. Online filter hides folders with no active connections
        let onlineFolders = SidebarView.folderNames(
            sessions: store.sessions,
            extraFolders: ["EmptyGroup"],
            searchFilter: "",
            smartFilter: .online,
            connectedSessionIDs: onlineIDs
        )
        XCTAssertEqual(onlineFolders, ["Backend"])

        // 5. Environment tier filters (PROD / STAGING / DEV)
        let prodFolders = SidebarView.folderNames(
            sessions: store.sessions,
            extraFolders: [],
            searchFilter: "",
            smartFilter: .prod,
            connectedSessionIDs: onlineIDs
        )
        XCTAssertEqual(prodFolders, ["Backend", "Database"])

        let stagingSessions = SidebarView.sessions(
            in: "Backend",
            from: store.sessions,
            searchFilter: "",
            smartFilter: .staging,
            connectedSessionIDs: onlineIDs
        )
        XCTAssertEqual(stagingSessions.map(\.id), [stagingPinned.id])

        let devSessions = SidebarView.sessions(
            in: "Backend",
            from: store.sessions,
            searchFilter: "",
            smartFilter: .dev,
            connectedSessionIDs: onlineIDs
        )
        XCTAssertEqual(devSessions.map(\.id), [devOld.id])

        // 6. Quick Connect ephemeral creation -> does not pollute store until explicitly saved
        let quickSession = try XCTUnwrap(
            SidebarView.buildQuickConnectSession(from: "ssh -p 2222 -i ~/.ssh/id_ed25519 deploy@198.51.100.77")
        )
        XCTAssertEqual(quickSession.username, "deploy")
        XCTAssertEqual(quickSession.host, "198.51.100.77")
        XCTAssertEqual(quickSession.port, 2222)
        XCTAssertTrue(WorkspaceView.isUnsavedQuickConnectSession(quickSession, savedSessions: store.sessions))
        XCTAssertFalse(WorkspaceView.isUnsavedQuickConnectSession(Session.local(), savedSessions: store.sessions))
        XCTAssertNil(SidebarView.buildQuickConnectSession(from: "ssh -o ProxyCommand=id ops@198.51.100.77"))

        // Explicit save into SessionStore
        let saved = WorkspaceView.saveTemporarySession(quickSession, to: store)
        XCTAssertEqual(saved.id, quickSession.id)
        XCTAssertFalse(WorkspaceView.isUnsavedQuickConnectSession(quickSession, savedSessions: store.sessions))
        // Calling save again must be idempotent
        let countBefore = store.sessions.count
        _ = WorkspaceView.saveTemporarySession(quickSession, to: store)
        XCTAssertEqual(store.sessions.count, countBefore)

        // Smart filter partition & zero-clipping single-row layout invariants
        XCTAssertEqual(SidebarSmartFilter.primaryFilters, [.all, .pinned, .recent, .online])
        XCTAssertEqual(SidebarSmartFilter.environmentFilters, [.prod, .staging, .dev])
        XCTAssertFalse(SidebarSmartFilter.all.isEnvironmentFilter)
        XCTAssertTrue(SidebarSmartFilter.prod.isEnvironmentFilter)
        XCTAssertTrue(SidebarSmartFilter.staging.isEnvironmentFilter)
        XCTAssertTrue(SidebarSmartFilter.dev.isEnvironmentFilter)

        // Render check for SidebarView at narrow (220pt) and default (260pt) widths without horizontal overflow
        let sidebar = SidebarView(
            store: store,
            selectedSession: .constant(nil),
            onConnect: { _ in },
            initialConnectedSessionIDs: onlineIDs
        )
        for targetWidth in [CGFloat(220), CGFloat(260)] {
            let host = NSHostingView(rootView: sidebar.apexTheme())
            host.frame = NSRect(x: 0, y: 0, width: targetWidth, height: 480)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.subviews.count, 0)
            XCTAssertLessThanOrEqual(host.fittingSize.width, 260, "Sidebar must fit cleanly without horizontal overflow at width \(targetWidth)")
        }

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sidebarSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/ApexUI/Sidebar/SidebarView.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(sidebarSource.contains("ScrollView(.horizontal"), "smartFilterBar must not horizontally scroll/clip filter pills")
        XCTAssertTrue(sidebarSource.contains("SidebarSmartFilter.primaryFilters"))
        XCTAssertTrue(sidebarSource.contains("SidebarSmartFilter.environmentFilters"))
    }

    // MARK: - TC-V32-15: BatchOutputClusterer Normalization, Baseline Diff & Tunnel Summary Formatting

    func testTC_V32_15_BatchOutputClustererAndTunnelSummaryFormatting() throws {
        // 1. Normalization clusters heterogeneous timestamps, hostnames, and UUIDs into a single baseline
        let baselineHosts = (1...18).map { idx in
            let name = String(format: "web-%02d", idx)
            let uuid = String(format: "550e8400-e29b-41d4-a716-44665544%04d", idx)
            let sec = String(format: "%02d", idx)
            return BatchOutputHostSample(
                id: UUID(),
                hostName: name,
                hostAddress: "ops@\(name).prod.internal:22",
                stdout: "2026-12-01T10:15:\(sec)Z [\(name)] req=\(uuid)\nservice=nginx\nstatus=active\r\n"
            )
        }
        let driftHosts = (19...20).map { idx in
            let name = String(format: "web-%02d", idx)
            let uuid = String(format: "6ba7b810-9dad-11d1-80b4-00c04fd4%04d", idx)
            return BatchOutputHostSample(
                id: UUID(),
                hostName: name,
                hostAddress: "ops@\(name).prod.internal:22",
                stdout: "2026-12-01T10:16:00Z [\(name)] req=\(uuid)\nservice=nginx\nstatus=degraded\nworkers=2\n",
                stderr: "upstream timeout",
                exitCode: 1,
                isSucceeded: false
            )
        }

        let report = BatchOutputClusterer.cluster(samples: baselineHosts + driftHosts, options: .default)
        XCTAssertEqual(report.totalHostCount, 20)
        XCTAssertEqual(report.baselineHostCount, 18)
        XCTAssertEqual(report.driftHostCount, 2)
        XCTAssertEqual(report.clusters.count, 2)
        XCTAssertEqual(report.consistencyRate, 0.9, accuracy: 0.0001)
        XCTAssertEqual(report.consistencyPercentText, "90%")
        XCTAssertTrue(report.summaryText.contains("18 台基准一致"))
        XCTAssertTrue(report.summaryText.contains("2 台漂移"))

        let driftCluster = try XCTUnwrap(report.driftClusters.first)
        XCTAssertEqual(driftCluster.hostCount, 2)
        XCTAssertEqual(driftCluster.unchangedLineCount, 2) // timestamp/host/uuid line + service=nginx
        XCTAssertEqual(driftCluster.removedLineCount, 1)   // status=active
        XCTAssertEqual(driftCluster.addedLineCount, 2)     // status=degraded + workers=2
        XCTAssertTrue(driftCluster.diffFromBaseline.contains { $0.kind == .removed && $0.text == "status=active" })
        XCTAssertTrue(driftCluster.diffFromBaseline.contains { $0.kind == .added && $0.text == "status=degraded" })
        XCTAssertTrue(driftCluster.diffFromBaseline.contains { $0.kind == .added && $0.text == "workers=2" })

        // Strict mode preserves timestamps/hostnames/UUIDs so all 20 diverge
        let strictReport = BatchOutputClusterer.cluster(samples: baselineHosts + driftHosts, options: .strict)
        XCTAssertEqual(strictReport.clusters.count, 20)

        // Numeric normalization mode
        let numNorm = BatchOutputClusterer.normalize(
            "pid=4321 load=0.85",
            options: [.whitespaceAndLineEndings, .ignoreNumbers]
        )
        XCTAssertEqual(numNorm, "pid=<NUM> load=<NUM>")

        // 2. Tunnel status summary formatting & safe URL / proxy command generation
        let sid = UUID()
        let localTunnel = SSHTunnel(
            name: "Grafana",
            type: .local,
            sessionId: sid,
            bindHost: "0.0.0.0",
            bindPort: 3000,
            targetHost: "127.0.0.1",
            targetPort: 3000
        )
        let remoteTunnel = SSHTunnel(
            name: "Webhook",
            type: .remote,
            sessionId: sid,
            bindHost: "127.0.0.1",
            bindPort: 9000,
            targetHost: "127.0.0.1",
            targetPort: 9000
        )
        let socksTunnel = SSHTunnel(
            name: "Corp SOCKS5",
            type: .dynamic,
            sessionId: sid,
            bindHost: "127.0.0.1",
            bindPort: 1080
        )

        // Empty
        let emptySummary = WorkspaceTunnelStatusSummary.make(tunnels: [], states: [:])
        XCTAssertEqual(emptySummary.severity, .none)
        XCTAssertEqual(emptySummary.badgeText, "隧道")

        // Active
        let activeSummary = WorkspaceTunnelStatusSummary.make(
            tunnels: [localTunnel, socksTunnel],
            states: [localTunnel.id: .active, socksTunnel.id: .stopped]
        )
        XCTAssertEqual(activeSummary.severity, .active)
        XCTAssertEqual(activeSummary.activeCount, 1)
        XCTAssertEqual(activeSummary.badgeText, "隧道 1 活跃")

        // Reconnecting (amber)
        let reconnectingSummary = WorkspaceTunnelStatusSummary.make(
            tunnels: [localTunnel, socksTunnel],
            states: [localTunnel.id: .active, socksTunnel.id: .starting],
            reconnectAttempts: [socksTunnel.id: 2]
        )
        XCTAssertEqual(reconnectingSummary.severity, .reconnecting)
        XCTAssertEqual(reconnectingSummary.reconnectingCount, 1)
        XCTAssertTrue(reconnectingSummary.badgeText.contains("重连中"))

        // Failed (red)
        let failedSummary = WorkspaceTunnelStatusSummary.make(
            tunnels: [localTunnel, socksTunnel],
            states: [localTunnel.id: .active, socksTunnel.id: .failed("connection refused")]
        )
        XCTAssertEqual(failedSummary.severity, .failed)
        XCTAssertEqual(failedSummary.failedCount, 1)
        XCTAssertEqual(failedSummary.badgeText, "隧道 1 活跃 · 1 异常")

        // Local HTTP/HTTPS URL only for .local tunnels
        XCTAssertEqual(
            WorkspaceTunnelStatusSummary.localHTTPURL(for: localTunnel)?.absoluteString,
            "http://127.0.0.1:3000"
        )
        XCTAssertEqual(
            WorkspaceTunnelStatusSummary.localHTTPURL(for: localTunnel, useHTTPS: true)?.absoluteString,
            "https://127.0.0.1:3000"
        )
        XCTAssertNil(WorkspaceTunnelStatusSummary.localHTTPURL(for: remoteTunnel))
        XCTAssertNil(WorkspaceTunnelStatusSummary.localHTTPURL(for: socksTunnel))

        // Proxy export command only for .dynamic tunnels
        XCTAssertEqual(
            WorkspaceTunnelStatusSummary.proxyExportCommand(for: socksTunnel),
            "export ALL_PROXY=socks5://127.0.0.1:1080"
        )
        XCTAssertNil(WorkspaceTunnelStatusSummary.proxyExportCommand(for: localTunnel))
        XCTAssertNil(WorkspaceTunnelStatusSummary.proxyExportCommand(for: remoteTunnel))
    }

    // MARK: - TC-V32-19: H2 Production Guard, Responsive Sheet Sizing & Command Palette Actions

    @MainActor
    func testTC_V32_19_BatchProdTierGuardResponsiveSizingAndCommandPaletteActions() throws {
        // 1. environmentTier == .prod MUST trigger production confirmation regardless of tag/color/folder
        let prodByTierOnly = Session(
            name: "core-api-01",
            host: "198.51.100.10",
            username: "ops",
            folder: "Default",
            tags: [],
            colorHex: "#0A84FF",
            environmentTier: .prod
        )
        let stagingByTier = Session(
            name: "stg-api-01",
            host: "198.51.100.11",
            username: "ops",
            environmentTier: .staging
        )
        let prodByColor = Session(
            name: "legacy-red",
            host: "198.51.100.12",
            username: "ops",
            colorHex: "#FF453A"
        )
        let prodByTag = Session(
            name: "legacy-tag",
            host: "198.51.100.13",
            username: "ops",
            tags: ["PROD"]
        )
        let prodByFolder = Session(
            name: "legacy-folder",
            host: "198.51.100.14",
            username: "ops",
            folder: "生产环境"
        )

        XCTAssertTrue(BatchOperationsSheet.isProductionSession(prodByTierOnly))
        XCTAssertFalse(BatchOperationsSheet.isProductionSession(stagingByTier))
        XCTAssertTrue(BatchOperationsSheet.isProductionSession(prodByColor))
        XCTAssertTrue(BatchOperationsSheet.isProductionSession(prodByTag))
        XCTAssertTrue(BatchOperationsSheet.isProductionSession(prodByFolder))

        // 2. Responsive sizing constraints fit inside 600x400 half-screen tiled windows
        XCTAssertLessThanOrEqual(BatchOperationsSheet.minSheetWidth, ApexStyle.minWindowWidth)
        XCTAssertLessThanOrEqual(BatchOperationsSheet.minSheetHeight, ApexStyle.minWindowHeight)
        XCTAssertGreaterThanOrEqual(BatchOperationsSheet.idealSheetWidth, 800)
        XCTAssertGreaterThanOrEqual(BatchOperationsSheet.idealSheetHeight, 600)

        let batchSheet = BatchOperationsSheet(
            availableSessions: [prodByTierOnly, stagingByTier],
            initialSelectedIDs: [prodByTierOnly.id]
        )
        let batchHost = NSHostingView(rootView: batchSheet.apexTheme())
        batchHost.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        batchHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(batchHost.subviews.count, 0)

        // 3. Command Palette includes "Manage Triggers" & "Quick Connect" actions and matches queries
        XCTAssertTrue(CommandPaletteAppAction.allCases.contains(.manageTriggers))
        XCTAssertTrue(CommandPaletteAppAction.allCases.contains(.quickConnect))

        let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("palette_store"))
        let paletteItems = CommandPaletteModalView.buildItems(store: store, snapshots: [])

        let triggerMatches = CommandPaletteSearchEngine.search(items: paletteItems, query: ">Manage Triggers")
        XCTAssertTrue(
            triggerMatches.contains(where: { $0.action == .executeAppAction(.manageTriggers) }),
            "Command Palette must match 'Manage Triggers' under '>' action filter"
        )

        let triggerZhMatches = CommandPaletteSearchEngine.search(items: paletteItems, query: "触发器")
        XCTAssertTrue(triggerZhMatches.contains(where: { $0.action == .executeAppAction(.manageTriggers) }))

        let quickConnectMatches = CommandPaletteSearchEngine.search(items: paletteItems, query: ">Quick Connect")
        XCTAssertTrue(
            quickConnectMatches.contains(where: { $0.action == .executeAppAction(.quickConnect) }),
            "Command Palette must match 'Quick Connect' under '>' action filter"
        )

        let quickConnectZhMatches = CommandPaletteSearchEngine.search(items: paletteItems, query: "快速直连")
        XCTAssertTrue(quickConnectZhMatches.contains(where: { $0.action == .executeAppAction(.quickConnect) }))

        // 4. WorkspaceView renders cleanly at 600x400 with Quick Connect unsaved tab & status bar tunnel capsule
        let tab = TerminalTabItem(session: prodByTierOnly, sshClient: MockSSHSession(session: prodByTierOnly))
        defer { tab.tearDown() }
        let workspace = WorkspaceView(
            store: store,
            activeTabs: .constant([tab]),
            selectedTabId: .constant(tab.id)
        )
        let wsHost = NSHostingView(rootView: workspace.apexTheme())
        wsHost.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        wsHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(wsHost.subviews.count, 0)
    }
}
