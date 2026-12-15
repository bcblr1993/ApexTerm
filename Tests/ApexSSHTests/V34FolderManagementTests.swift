import XCTest
import AppKit
import SwiftUI
@testable import ApexCore
@testable import ApexSSH
@testable import ApexTerminal
@testable import ApexUI

@MainActor
final class V34FolderManagementTests: XCTestCase {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("apex_v34_folders_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testSessionFolderNormalizationAndDefaults() {
        XCTAssertEqual(SessionFolder.normalizedName("  生产环境 \n "), "生产环境")
        XCTAssertEqual(SessionFolder.normalizedName("  Core\nDB  "), "Core DB")
        XCTAssertEqual(SessionFolder.normalizedName("   \n  "), "")

        XCTAssertTrue(SessionFolder.isProtectedDefaultFolder(L10n.generalFolder))
        XCTAssertTrue(SessionFolder.isProtectedDefaultFolder("  \(L10n.generalFolder)  "))
        XCTAssertFalse(SessionFolder.isProtectedDefaultFolder("生产环境"))

        XCTAssertEqual(SessionFolder.defaultIcon(for: "生产环境"), "flame.fill")
        XCTAssertEqual(SessionFolder.defaultIcon(for: "测试环境"), "testtube.2")
        XCTAssertEqual(SessionFolder.defaultIcon(for: "数据库"), "cylinder.split.1x2.fill")
        XCTAssertEqual(SessionFolder.defaultIcon(for: "自定义分组"), "folder.fill")
    }

    func testCreatePersistReloadAndDuplicateRejection() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SessionStore(baseDirectory: dir)
        if case .invalidName = store.createFolder(name: "   \n ") {} else {
            XCTFail("Blank folder name should return .invalidName")
        }

        let created = store.createFolder(name: "  Aliyun Prod  ", icon: "cloud.fill", colorHex: "#0A84FF")
        guard case .created(let record) = created else {
            return XCTFail("Expected .created, got \(created)")
        }
        XCTAssertEqual(record.name, "Aliyun Prod")
        XCTAssertEqual(record.icon, "cloud.fill")
        XCTAssertEqual(record.colorHex, "#0A84FF")
        XCTAssertTrue(store.folders.contains("Aliyun Prod"))

        let dup = store.createFolder(name: "aliyun prod")
        guard case .alreadyExists(let existingName) = dup else {
            return XCTFail("Expected case-insensitive duplicate rejection, got \(dup)")
        }
        XCTAssertEqual(existingName, "Aliyun Prod")

        let reloaded = SessionStore(baseDirectory: dir)
        XCTAssertEqual(reloaded.folderRecords.count, 1)
        XCTAssertEqual(reloaded.folderRecords.first?.name, "Aliyun Prod")
        XCTAssertEqual(reloaded.folderRecords.first?.icon, "cloud.fill")
        XCTAssertEqual(reloaded.folderRecords.first?.colorHex, "#0A84FF")
        XCTAssertEqual(reloaded.folders, ["Aliyun Prod"])
    }

    func testRenameMergeAndProtectedFolderGuard() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SessionStore(baseDirectory: dir)
        store.createFolder(name: "Alpha")
        store.createFolder(name: "Beta")

        let s1 = Session(name: "web-1", host: "198.51.100.1", username: "ops", folder: "Alpha")
        let s2 = Session(name: "web-2", host: "198.51.100.2", username: "ops", folder: "Beta")
        store.addSession(s1)
        store.addSession(s2)

        // Protected default folder cannot be renamed or deleted
        XCTAssertEqual(store.renameFolder(from: L10n.generalFolder, to: "Other"), .protectedFolder)
        XCTAssertEqual(store.deleteFolder(named: L10n.generalFolder, mode: .moveSessionsToDefault), .protectedFolder)
        XCTAssertEqual(store.mergeFolder(from: L10n.generalFolder, into: "Beta"), .protectedFolder)

        // Rename collision blocked unless allowMerge = true
        XCTAssertEqual(store.renameFolderWouldMerge(from: "Alpha", to: "beta"), "Beta")
        XCTAssertEqual(store.renameFolder(from: "Alpha", to: "beta", allowMerge: false), .alreadyExists("Beta"))

        // Clean rename updates sessions & metadata
        let renamed = store.renameFolder(from: "Alpha", to: "Alpha-Renamed", allowMerge: false)
        XCTAssertEqual(renamed, .renamed(from: "Alpha", to: "Alpha-Renamed", updatedSessionCount: 1, merged: false))
        XCTAssertEqual(store.sessions.first(where: { $0.id == s1.id })?.folder, "Alpha-Renamed")
        XCTAssertNotNil(store.folderMetadata(for: "Alpha-Renamed"))
        XCTAssertNil(store.folderMetadata(for: "Alpha"))

        // Explicit merge moves sessions and removes source folder
        let merged = store.mergeFolder(from: "Alpha-Renamed", into: "Beta")
        XCTAssertEqual(merged, .merged(from: "Alpha-Renamed", into: "Beta", movedSessionCount: 1))
        XCTAssertEqual(store.sessions.first(where: { $0.id == s1.id })?.folder, "Beta")
        XCTAssertEqual(store.sessions.first(where: { $0.id == s2.id })?.folder, "Beta")
        XCTAssertNil(store.folderMetadata(for: "Alpha-Renamed"))
    }

    func testDeleteFolderModesCleanUpSessionsTunnelsAndSecrets() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SessionStore(baseDirectory: dir)
        let tunnelManager = SSHTunnelManager(baseDirectory: dir)

        // 1. Delete empty folder
        store.createFolder(name: "EmptyGroup")
        XCTAssertEqual(
            store.deleteFolder(named: "EmptyGroup", mode: .moveSessionsToDefault, tunnelManager: tunnelManager),
            .deleted(name: "EmptyGroup", affectedSessionCount: 0, mode: .moveSessionsToDefault)
        )
        XCTAssertNil(store.folderMetadata(for: "EmptyGroup"))

        // 2. Delete non-empty folder moving sessions to default
        store.createFolder(name: "Staging")
        let stagingSession = Session(name: "stg-1", host: "198.51.100.10", username: "ops", folder: "Staging")
        store.addSession(stagingSession)
        XCTAssertEqual(
            store.deleteFolder(named: "Staging", mode: .moveSessionsToDefault, tunnelManager: tunnelManager),
            .deleted(name: "Staging", affectedSessionCount: 1, mode: .moveSessionsToDefault)
        )
        XCTAssertEqual(store.sessions.first(where: { $0.id == stagingSession.id })?.folder, L10n.generalFolder)

        // 3. Delete non-empty folder WITH sessions cleans tunnels, jump refs, and Keychain secrets
        store.createFolder(name: "Ephemeral")
        let jumpId = UUID()
        let ref = "ssh_\(jumpId.uuidString)"
        let jumpHost = Session(
            id: jumpId,
            name: "bastion",
            host: "198.51.100.20",
            username: "ops",
            authMethod: .password(keychainRef: ref),
            folder: "Ephemeral"
        )
        let downstream = Session(
            name: "downstream",
            host: "198.51.100.21",
            username: "ops",
            folder: L10n.generalFolder,
            jumpServerId: jumpId,
            jumpServerChain: [jumpId]
        )
        store.addSession(jumpHost)
        store.addSession(downstream)
        try tunnelManager.addTunnel(SSHTunnel(
            name: "db-tunnel",
            type: .local,
            sessionId: jumpId,
            bindPort: 15432,
            targetHost: "127.0.0.1",
            targetPort: 5432
        ))

        var deletedSecrets: [String] = []
        let delResult = store.deleteFolder(
            named: "Ephemeral",
            mode: .deleteSessions,
            tunnelManager: tunnelManager,
            secretDeleter: { deletedSecrets.append($0) }
        )
        XCTAssertEqual(delResult, .deleted(name: "Ephemeral", affectedSessionCount: 1, mode: .deleteSessions))
        XCTAssertFalse(store.sessions.contains(where: { $0.id == jumpId }))
        XCTAssertEqual(deletedSecrets, [ref])
        XCTAssertTrue(tunnelManager.tunnels(for: jumpId).isEmpty)
        let updatedDownstream = try XCTUnwrap(store.sessions.first(where: { $0.id == downstream.id }))
        XCTAssertNil(updatedDownstream.jumpServerId)
        XCTAssertTrue(updatedDownstream.jumpServerChain.isEmpty)
    }

    func testMoveReorderPruneAndStyleUpdates() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SessionStore(baseDirectory: dir)
        store.createFolder(name: "Zeta")
        store.createFolder(name: "Alpha")
        store.createFolder(name: "EmptyExtra")

        let s = Session(name: "app-1", host: "198.51.100.30", username: "ops", folder: "Zeta")
        store.addSession(s)

        // Move session to Alpha and create style
        XCTAssertTrue(store.moveSession(id: s.id, toFolder: "Alpha"))
        XCTAssertEqual(store.sessions.first?.folder, "Alpha")
        XCTAssertTrue(store.updateFolderStyle(name: "Alpha", icon: "server.rack", colorHex: "#34C759"))

        // Custom order persists across reload
        store.reorderFolders(["Zeta", "Alpha", "EmptyExtra"])
        let ordered = SidebarView.orderedFolderNames(
            sessions: store.sessions,
            folderRecords: store.folderRecords,
            extraFolders: store.folders
        )
        XCTAssertEqual(ordered, ["Zeta", "Alpha", "EmptyExtra"])

        let reloaded = SessionStore(baseDirectory: dir)
        XCTAssertEqual(reloaded.folderMetadata(for: "Alpha")?.icon, "server.rack")
        XCTAssertEqual(reloaded.folderMetadata(for: "Alpha")?.colorHex, "#34C759")
        XCTAssertEqual(
            SidebarView.orderedFolderNames(
                sessions: reloaded.sessions,
                folderRecords: reloaded.folderRecords,
                extraFolders: reloaded.folders
            ),
            ["Zeta", "Alpha", "EmptyExtra"]
        )

        // Prune removes only empty custom folders
        let pruned = reloaded.pruneEmptyFolders()
        XCTAssertEqual(pruned, 2) // Zeta (after moving app-1 out) + EmptyExtra
        XCTAssertEqual(reloaded.folderRecords.map(\.name), ["Alpha"])
    }

    func testOrderedFolderNamesSearchHidingAndDragPayloadParsing() {
        let prodSession = Session(name: "prod-web", host: "203.0.113.1", username: "ops", folder: "Prod", environmentTier: .prod)
        let devSession = Session(name: "dev-web", host: "203.0.113.2", username: "ops", folder: "Dev", environmentTier: .dev)
        let records = [
            SessionFolder(name: "EmptyFolder", sortOrder: 0),
            SessionFolder(name: "Prod", sortOrder: 1),
            SessionFolder(name: "Dev", sortOrder: 2)
        ]

        XCTAssertEqual(
            SidebarView.orderedFolderNames(sessions: [prodSession, devSession], folderRecords: records),
            ["EmptyFolder", "Prod", "Dev"]
        )
        // Search & smart filters hide empty folders and non-matching groups
        XCTAssertEqual(
            SidebarView.orderedFolderNames(sessions: [prodSession, devSession], folderRecords: records, searchFilter: "prod-web"),
            ["Prod"]
        )
        XCTAssertEqual(
            SidebarView.orderedFolderNames(sessions: [prodSession, devSession], folderRecords: records, smartFilter: .dev),
            ["Dev"]
        )

        let id = UUID()
        XCTAssertEqual(SidebarView.parseDraggedSessionID(from: "\(SidebarView.dragSessionPrefix)\(id.uuidString)"), id)
        XCTAssertNil(SidebarView.parseDraggedSessionID(from: "invalid-payload"))
    }

    func testICloudPayloadBackwardCompatAndFolderSync() async throws {
        // 1. Legacy JSON without `folders` decodes cleanly
        let legacyJSON = """
        {
          "version": 2,
          "lastModified": "2026-12-01T00:00:00Z",
          "deviceId": "legacy-mac",
          "deviceName": "Legacy Mac",
          "appVersion": "1.32.0",
          "sessions": [],
          "snippets": [],
          "triggers": [],
          "bookmarks": [],
          "tunnels": [],
          "batchCommandTemplates": []
        }
        """
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let decodedLegacy = try dec.decode(iCloudSyncPayload.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decodedLegacy.folders)

        // 2. Smart merge syncs folders across two stores
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cloudDir = dir.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudDir, withIntermediateDirectories: true)
        let backend = FileSystemCloudStorageBackend(cloudDirectory: cloudDir)

        let storeA = SessionStore(baseDirectory: dir.appendingPathComponent("storeA"))
        storeA.createFolder(name: "云端同步组", icon: "cloud.fill", colorHex: "#64D2FF")
        let managerA = iCloudSyncManager(
            storageBackend: backend,
            sessionStore: storeA,
            deviceId: "mac-a",
            deviceName: "Mac A"
        )
        _ = try await managerA.syncNow()

        let storeB = SessionStore(baseDirectory: dir.appendingPathComponent("storeB"))
        let managerB = iCloudSyncManager(
            storageBackend: backend,
            sessionStore: storeB,
            deviceId: "mac-b",
            deviceName: "Mac B"
        )
        let preview = try await managerB.previewDiff()
        XCTAssertTrue(preview.added.contains(where: { $0.domain == .folder && $0.title == "云端同步组" }))
        _ = try await managerB.syncNow()

        let syncedFolder = try XCTUnwrap(storeB.folderMetadata(for: "云端同步组"))
        XCTAssertEqual(syncedFolder.icon, "cloud.fill")
        XCTAssertEqual(syncedFolder.colorHex, "#64D2FF")
    }

    func testCommandPaletteAndViewsHostCleanly() throws {
        XCTAssertTrue(CommandPaletteAppAction.allCases.contains(.manageFolders))
        XCTAssertTrue(CommandPaletteAppAction.allCases.contains(.newFolder))

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SessionStore(baseDirectory: dir)
        store.createFolder(name: "核心业务", icon: "flame.fill", colorHex: "#FF453A")

        let sheetHost = NSHostingView(rootView: FolderManagerSheet(store: store).apexTheme())
        let sidebarHost = NSHostingView(
            rootView: SidebarView(
                store: store,
                selectedSession: .constant(nil),
                onConnect: { _ in }
            ).apexTheme()
        )
        let modalHost = NSHostingView(
            rootView: SessionEditModal(session: nil, initialFolder: "核心业务") { _ in }.apexTheme()
        )

        for hostView in [sheetHost, sidebarHost, modalHost] {
            let window = NSWindow(
                contentRect: NSRect(x: 100, y: 100, width: 640, height: 480),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.contentView = hostView
            hostView.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(hostView.subviews.count, 0)
            window.orderOut(nil)
        }
    }
}
