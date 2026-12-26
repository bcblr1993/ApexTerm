import XCTest
import Foundation
import Quartz
import os
@testable import ApexCore
@testable import ApexSSH
@testable import ApexUI

final class V37SFTPQuickLookAndCompareTests: XCTestCase {

    private var tempDir: URL!
    private var defaultsSuiteName: String!
    private var testDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("V37SFTPTests_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        defaultsSuiteName = "com.apexterm.tests.v37.sftp.\(UUID().uuidString)"
        testDefaults = InMemoryTestUserDefaults(suiteName: defaultsSuiteName)
    }

    override func tearDown() {
        if let suite = defaultsSuiteName {
            testDefaults?.removePersistentDomainAndPlist(forName: suite)
        }
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 3.0,
        condition: @MainActor () -> Bool
    ) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    // MARK: - TC-V37-SFTP-01: O(N) Directory Comparator Classification & Summary Counts

    func testTC_V37_SFTP_01_DirectoryComparatorClassifiesAllDiffStatusesAndSkipsDotEntries() {
        let baseDate = Date(timeIntervalSince1970: 1_735_000_000)

        let localItems: [SFTPItem] = [
            SFTPItem(name: ".", path: "/local/.", isDirectory: true),
            SFTPItem(name: "..", path: "/local/..", isDirectory: true),
            SFTPItem(name: "only_local.swift", path: "/local/only_local.swift", isDirectory: false, size: 1200, modificationDate: baseDate),
            SFTPItem(name: "same.txt", path: "/local/same.txt", isDirectory: false, size: 512, modificationDate: baseDate),
            SFTPItem(name: "same_dir", path: "/local/same_dir", isDirectory: true, size: 64, modificationDate: baseDate),
            SFTPItem(name: "local_newer.yml", path: "/local/local_newer.yml", isDirectory: false, size: 256, modificationDate: baseDate.addingTimeInterval(15)),
            SFTPItem(name: "remote_newer.yml", path: "/local/remote_newer.yml", isDirectory: false, size: 256, modificationDate: baseDate.addingTimeInterval(-20)),
            SFTPItem(name: "size_diff_same_time.bin", path: "/local/size_diff_same_time.bin", isDirectory: false, size: 1024, modificationDate: baseDate.addingTimeInterval(1.0)),
            SFTPItem(name: "conflict_dir_vs_file", path: "/local/conflict_dir_vs_file", isDirectory: true, size: 64, modificationDate: baseDate),
            SFTPItem(name: "conflict_symlink_vs_file", path: "/local/conflict_symlink_vs_file", isDirectory: false, isSymlink: false, size: 80, modificationDate: baseDate),
            SFTPItem(name: ".hidden_local", path: "/local/.hidden_local", isDirectory: false, size: 16, modificationDate: baseDate)
        ]

        let remoteItems: [SFTPItem] = [
            SFTPItem(name: ".", path: "/remote/.", isDirectory: true),
            SFTPItem(name: "..", path: "/remote/..", isDirectory: true),
            SFTPItem(name: "only_remote.conf", path: "/remote/only_remote.conf", isDirectory: false, size: 890, modificationDate: baseDate),
            // Within 2s tolerance -> identical
            SFTPItem(name: "same.txt", path: "/remote/same.txt", isDirectory: false, size: 512, modificationDate: baseDate.addingTimeInterval(1.8)),
            // Both directories (even with different directory inode sizes & timestamps) -> identical
            SFTPItem(name: "same_dir", path: "/remote/same_dir", isDirectory: true, size: 4096, modificationDate: baseDate.addingTimeInterval(300)),
            SFTPItem(name: "local_newer.yml", path: "/remote/local_newer.yml", isDirectory: false, size: 256, modificationDate: baseDate),
            SFTPItem(name: "remote_newer.yml", path: "/remote/remote_newer.yml", isDirectory: false, size: 256, modificationDate: baseDate),
            SFTPItem(name: "size_diff_same_time.bin", path: "/remote/size_diff_same_time.bin", isDirectory: false, size: 2048, modificationDate: baseDate),
            SFTPItem(name: "conflict_dir_vs_file", path: "/remote/conflict_dir_vs_file", isDirectory: false, size: 300, modificationDate: baseDate),
            SFTPItem(name: "conflict_symlink_vs_file", path: "/remote/conflict_symlink_vs_file", isDirectory: false, isSymlink: true, size: 12, modificationDate: baseDate)
        ]

        let result = SFTPDirectoryComparator.compare(
            localItems: localItems,
            remoteItems: remoteItems,
            includeHidden: true,
            timestampTolerance: 2.0
        )

        XCTAssertFalse(result.entries.contains(where: { $0.name == "." || $0.name == ".." }))

        let byName = Dictionary(uniqueKeysWithValues: result.entries.map { ($0.name, $0) })
        XCTAssertEqual(byName["only_local.swift"]?.status, .onlyLocal)
        XCTAssertEqual(byName[".hidden_local"]?.status, .onlyLocal)
        XCTAssertEqual(byName["only_remote.conf"]?.status, .onlyRemote)
        XCTAssertEqual(byName["same.txt"]?.status, .identical)
        XCTAssertEqual(byName["same_dir"]?.status, .identical)

        XCTAssertEqual(byName["local_newer.yml"]?.status, .modified)
        XCTAssertEqual(byName["local_newer.yml"]?.newerSide, .localNewer)

        XCTAssertEqual(byName["remote_newer.yml"]?.status, .modified)
        XCTAssertEqual(byName["remote_newer.yml"]?.newerSide, .remoteNewer)

        XCTAssertEqual(byName["size_diff_same_time.bin"]?.status, .modified)
        XCTAssertEqual(byName["size_diff_same_time.bin"]?.newerSide, .sameTimestamp)
        XCTAssertTrue(byName["size_diff_same_time.bin"]?.sizeDiffers == true)

        XCTAssertEqual(byName["conflict_dir_vs_file"]?.status, .typeMismatch)
        XCTAssertEqual(byName["conflict_symlink_vs_file"]?.status, .typeMismatch)

        XCTAssertEqual(result.summary.onlyLocalCount, 2)
        XCTAssertEqual(result.summary.onlyRemoteCount, 1)
        XCTAssertEqual(result.summary.modifiedCount, 3)
        XCTAssertEqual(result.summary.typeMismatchCount, 2)
        XCTAssertEqual(result.summary.identicalCount, 2)
        XCTAssertEqual(result.summary.differenceCount, 8)

        // Filtering out hidden files excludes .hidden_local
        let noHidden = SFTPDirectoryComparator.compare(
            localItems: localItems,
            remoteItems: remoteItems,
            includeHidden: false
        )
        XCTAssertFalse(noHidden.entries.contains(where: { $0.name == ".hidden_local" }))
        XCTAssertEqual(noHidden.summary.onlyLocalCount, 1)
    }

    // MARK: - TC-V37-SFTP-02: Sync Direction Presets & Non-Destructive TypeMismatch Safety

    func testTC_V37_SFTP_02_SyncDirectionPresetsAndTypeMismatchNonDestructiveSafety() {
        let now = Date(timeIntervalSince1970: 1_735_100_000)
        let localItems = [
            SFTPItem(name: "add_local.txt", path: "/l/add_local.txt", isDirectory: false, size: 100, modificationDate: now),
            SFTPItem(name: "newer_local.txt", path: "/l/newer_local.txt", isDirectory: false, size: 200, modificationDate: now.addingTimeInterval(30)),
            SFTPItem(name: "newer_remote.txt", path: "/l/newer_remote.txt", isDirectory: false, size: 200, modificationDate: now.addingTimeInterval(-30)),
            SFTPItem(name: "ambiguous_size.txt", path: "/l/ambiguous_size.txt", isDirectory: false, size: 100, modificationDate: now),
            SFTPItem(name: "mismatch_item", path: "/l/mismatch_item", isDirectory: true, size: 64, modificationDate: now),
            SFTPItem(name: "equal.txt", path: "/l/equal.txt", isDirectory: false, size: 50, modificationDate: now)
        ]
        let remoteItems = [
            SFTPItem(name: "add_remote.txt", path: "/r/add_remote.txt", isDirectory: false, size: 120, modificationDate: now),
            SFTPItem(name: "newer_local.txt", path: "/r/newer_local.txt", isDirectory: false, size: 180, modificationDate: now),
            SFTPItem(name: "newer_remote.txt", path: "/r/newer_remote.txt", isDirectory: false, size: 240, modificationDate: now),
            SFTPItem(name: "ambiguous_size.txt", path: "/r/ambiguous_size.txt", isDirectory: false, size: 999, modificationDate: now),
            SFTPItem(name: "mismatch_item", path: "/r/mismatch_item", isDirectory: false, size: 512, modificationDate: now),
            SFTPItem(name: "equal.txt", path: "/r/equal.txt", isDirectory: false, size: 50, modificationDate: now)
        ]

        let compared = SFTPDirectoryComparator.compare(localItems: localItems, remoteItems: remoteItems)

        // 1. mirrorLocalToRemote -> uploads onlyLocal + localNewer; never deletes onlyRemote; flags typeMismatch
        let localToRemote = SFTPDirectoryComparator.recommendedActions(for: compared.entries, preset: .mirrorLocalToRemote)
        XCTAssertEqual(localToRemote["add_local.txt"], .upload)
        XCTAssertEqual(localToRemote["newer_local.txt"], .upload)
        XCTAssertEqual(localToRemote["newer_remote.txt"], .skip)
        XCTAssertEqual(localToRemote["add_remote.txt"], .skip)
        XCTAssertEqual(localToRemote["ambiguous_size.txt"], .skip)
        XCTAssertEqual(localToRemote["mismatch_item"], .conflict)
        XCTAssertEqual(localToRemote["equal.txt"], .skip)

        // 2. mirrorRemoteToLocal -> downloads onlyRemote + remoteNewer; never deletes onlyLocal; flags typeMismatch
        let remoteToLocal = SFTPDirectoryComparator.recommendedActions(for: compared.entries, preset: .mirrorRemoteToLocal)
        XCTAssertEqual(remoteToLocal["add_remote.txt"], .download)
        XCTAssertEqual(remoteToLocal["newer_remote.txt"], .download)
        XCTAssertEqual(remoteToLocal["add_local.txt"], .skip)
        XCTAssertEqual(remoteToLocal["newer_local.txt"], .skip)
        XCTAssertEqual(remoteToLocal["ambiguous_size.txt"], .skip)
        XCTAssertEqual(remoteToLocal["mismatch_item"], .conflict)
        XCTAssertEqual(remoteToLocal["equal.txt"], .skip)

        // 3. bidirectionalNewer -> uploads onlyLocal/localNewer & downloads onlyRemote/remoteNewer; flags typeMismatch safely
        let bidirectional = SFTPDirectoryComparator.recommendedActions(for: compared.entries, preset: .bidirectionalNewer)
        XCTAssertEqual(bidirectional["add_local.txt"], .upload)
        XCTAssertEqual(bidirectional["newer_local.txt"], .upload)
        XCTAssertEqual(bidirectional["add_remote.txt"], .download)
        XCTAssertEqual(bidirectional["newer_remote.txt"], .download)
        XCTAssertEqual(bidirectional["ambiguous_size.txt"], .skip)
        XCTAssertEqual(bidirectional["mismatch_item"], .conflict)
        XCTAssertEqual(bidirectional["equal.txt"], .skip)
    }

    // MARK: - TC-V37-SFTP-03: FolderCompareViewModel Filtering, Row Toggle & End-to-End TransferManager Sync

    @MainActor
    func testTC_V37_SFTP_03_FolderCompareViewModelFilteringRowTogglingAndTransferManagerEnqueue() async throws {
        let localDir = tempDir.appendingPathComponent("local_sync_folder", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)

        let t0 = Date(timeIntervalSince1970: 1_735_200_000)
        let localOnlyURL = localDir.appendingPathComponent("local_only.txt")
        try Data("hello-from-local".utf8).write(to: localOnlyURL)
        try FileManager.default.setAttributes([.modificationDate: t0], ofItemAtPath: localOnlyURL.path)

        let localNewerURL = localDir.appendingPathComponent("shared_config.yaml")
        try Data("version: 2\n".utf8).write(to: localNewerURL)
        try FileManager.default.setAttributes([.modificationDate: t0.addingTimeInterval(60)], ofItemAtPath: localNewerURL.path)

        let remoteNewerLocalURL = localDir.appendingPathComponent("deploy.sh")
        try Data("echo old\n".utf8).write(to: remoteNewerLocalURL)
        try FileManager.default.setAttributes([.modificationDate: t0.addingTimeInterval(-60)], ofItemAtPath: remoteNewerLocalURL.path)

        let conflictLocalDirURL = localDir.appendingPathComponent("conflict_node", isDirectory: true)
        try FileManager.default.createDirectory(at: conflictLocalDirURL, withIntermediateDirectories: true)

        let remoteItems: [SFTPItem] = [
            SFTPItem(name: "remote_only.json", path: "/srv/app/remote_only.json", isDirectory: false, size: 17, modificationDate: t0),
            SFTPItem(name: "shared_config.yaml", path: "/srv/app/shared_config.yaml", isDirectory: false, size: 11, modificationDate: t0),
            SFTPItem(name: "deploy.sh", path: "/srv/app/deploy.sh", isDirectory: false, size: 16, modificationDate: t0),
            SFTPItem(name: "conflict_node", path: "/srv/app/conflict_node", isDirectory: false, size: 99, modificationDate: t0)
        ]

        let vm = SFTPFolderCompareViewModel(
            initialLocalPath: localDir.path,
            remotePath: "/srv/app",
            remoteItems: remoteItems,
            includeHiddenFiles: true
        )
        vm.reloadLocalAndCompare()

        XCTAssertEqual(vm.summary.onlyLocalCount, 1)
        XCTAssertEqual(vm.summary.onlyRemoteCount, 1)
        XCTAssertEqual(vm.summary.modifiedCount, 2)
        XCTAssertEqual(vm.summary.typeMismatchCount, 1)

        // Default preset is .bidirectionalNewer -> 2 uploads + 2 downloads selected, conflict_node NOT selected
        XCTAssertEqual(vm.selectedUploadCount, 2)
        XCTAssertEqual(vm.selectedDownloadCount, 2)
        XCTAssertFalse(vm.isRowSelected("conflict_node"))

        // Attempting to toggle a typeMismatch conflict row must remain safely blocked
        vm.toggleRowSelection("conflict_node")
        XCTAssertFalse(vm.isRowSelected("conflict_node"))

        // Filter pills check
        vm.filter = .onlyLocal
        XCTAssertEqual(vm.filteredEntries.map(\.name), ["local_only.txt"])
        vm.filter = .onlyRemote
        XCTAssertEqual(vm.filteredEntries.map(\.name), ["remote_only.json"])
        vm.filter = .modified
        XCTAssertEqual(Set(vm.filteredEntries.map(\.name)), Set(["deploy.sh", "shared_config.yaml", "conflict_node"]))
        vm.filter = .allDifferences
        XCTAssertEqual(vm.filteredEntries.count, 5)

        // Deselect one upload row ("local_only.txt"), then verify only 1 upload + 2 downloads enqueue
        vm.toggleRowSelection("local_only.txt")
        XCTAssertFalse(vm.isRowSelected("local_only.txt"))
        XCTAssertEqual(vm.selectedUploadCount, 1)
        XCTAssertEqual(vm.selectedDownloadCount, 2)

        let sessionModel = Session(name: "SyncHost", host: "198.51.100.10", username: "ops")
        let mockSession = MockSSHSession(session: sessionModel)
        try await mockSession.connect()

        let uploadedRemotePaths = OSAllocatedUnfairLock<[String: Data]>(initialState: [:])
        mockSession.customUploadHandler = { localURL, remotePath, progress in
            let data = try Data(contentsOf: localURL)
            uploadedRemotePaths.withLock { $0[remotePath] = data }
            progress(1.0)
        }
        mockSession.customDownloadHandler = { remotePath, localURL, progress in
            let payload: String = remotePath.hasSuffix("remote_only.json") ? "{\"status\":\"ok\"}\n" : "echo new-remote\n"
            try Data(payload.utf8).write(to: localURL, options: .atomic)
            progress(1.0)
        }

        let transferManager = TransferManager(distributionChannel: .direct, verifyChecksumAfterTransfer: false)
        let completionBox = OSAllocatedUnfairLock<SFTPBatchTracker.Snapshot?>(initialState: nil)

        let enqueuedCount = vm.enqueueSelectedTransfers(
            session: mockSession,
            transferManager: transferManager,
            tabID: nil
        ) { snapshot in
            completionBox.withLock { $0 = snapshot }
        }
        XCTAssertEqual(enqueuedCount, 3)

        let finished = try await waitUntil {
            completionBox.withLock { $0?.isDone == true }
        }
        XCTAssertTrue(finished)
        XCTAssertEqual(completionBox.withLock { $0?.succeeded }, 3)
        XCTAssertEqual(completionBox.withLock { $0?.failed }, 0)

        // Verify uploaded file
        let uploads = uploadedRemotePaths.withLock { $0 }
        XCTAssertEqual(uploads.count, 1)
        XCTAssertEqual(String(decoding: uploads["/srv/app/shared_config.yaml"] ?? Data(), as: UTF8.self), "version: 2\n")
        XCTAssertNil(uploads["/srv/app/local_only.txt"], "Unchecked row must not be uploaded")

        // Verify downloaded files (and overwrite of older deploy.sh)
        XCTAssertEqual(
            try String(contentsOf: localDir.appendingPathComponent("remote_only.json"), encoding: .utf8),
            "{\"status\":\"ok\"}\n"
        )
        XCTAssertEqual(
            try String(contentsOf: remoteNewerLocalURL, encoding: .utf8),
            "echo new-remote\n"
        )
        var isStillDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: conflictLocalDirURL.path, isDirectory: &isStillDir))
        XCTAssertTrue(isStillDir.boolValue, "Type-mismatched local directory must never be overwritten or deleted")
    }

    // MARK: - TC-V37-SFTP-04: Quick Look Validation (Directories, Parent Navigation & 15 MB Cap)

    @MainActor
    func testTC_V37_SFTP_04_QuickLookValidationRejectsDirectoriesParentAndOversizedFiles() {
        let controller = SFTPQuickLookController(
            cacheRootURL: tempDir.appendingPathComponent("ql-val", isDirectory: true),
            maxPreviewBytes: 15 * 1024 * 1024,
            panelPresenter: { _ in }
        )

        let parentItem = SFTPItem(name: "..", path: "/var/..", isDirectory: true)
        if case .rejectedParentEntry = controller.validate(item: parentItem) {
            // Expected
        } else {
            XCTFail("Parent navigation entry '..' must be rejected for Quick Look")
        }

        let folderItem = SFTPItem(name: "logs", path: "/var/logs", isDirectory: true, size: 4096)
        if case .rejectedDirectory(let msg) = controller.validate(item: folderItem) {
            XCTAssertFalse(msg.isEmpty)
        } else {
            XCTFail("Directory item must be rejected for Quick Look")
        }

        let exactLimitFile = SFTPItem(name: "exact15mb.pdf", path: "/var/exact15mb.pdf", isDirectory: false, size: 15 * 1024 * 1024)
        XCTAssertEqual(controller.validate(item: exactLimitFile), .allowed)

        let oversizedFile = SFTPItem(name: "huge_dump.sql", path: "/var/huge_dump.sql", isDirectory: false, size: 15 * 1024 * 1024 + 1)
        if case .rejectedOversized(let actual, let maxBytes, let message) = controller.validate(item: oversizedFile) {
            XCTAssertEqual(actual, 15 * 1024 * 1024 + 1)
            XCTAssertEqual(maxBytes, 15 * 1024 * 1024)
            XCTAssertTrue(message.contains("15"))
        } else {
            XCTFail("Oversized file (> 15 MB) must be rejected with friendly message")
        }
    }

    // MARK: - TC-V37-SFTP-05: Quick Look Per-Session 0o700 Cache, Traversal Sanitization & Cleanup

    @MainActor
    func testTC_V37_SFTP_05_QuickLookPerSession0700CachePathTraversalDefenseAndCleanup() async throws {
        let cacheRoot = tempDir.appendingPathComponent("AetherTermQuickLook", isDirectory: true)
        var presentedURLs: [URL] = []

        let controller = SFTPQuickLookController(
            cacheRootURL: cacheRoot,
            maxPreviewBytes: 15 * 1024 * 1024,
            panelPresenter: { url in
                presentedURLs.append(url)
            }
        )

        // Basename sanitization prevents any ../ or backslash traversal
        XCTAssertEqual(SFTPQuickLookController.sanitizeBasename("../../etc/passwd"), "passwd")
        XCTAssertEqual(SFTPQuickLookController.sanitizeBasename("..\\..\\secret.pem"), "secret.pem")
        XCTAssertEqual(SFTPQuickLookController.sanitizeBasename(".."), "preview_file")
        XCTAssertEqual(SFTPQuickLookController.sanitizeBasename("."), "preview_file")
        XCTAssertEqual(SFTPQuickLookController.sanitizeBasename("架构图 2026.png"), "架构图 2026.png")

        let sessionA = Session(name: "HostA", host: "198.51.100.1", username: "ops")
        let mockA = MockSSHSession(session: sessionA)
        try await mockA.connect()
        mockA.customDownloadHandler = { _, localURL, progress in
            try Data("PDF-PREVIEW-BYTES-A".utf8).write(to: localURL, options: .atomic)
            progress(1.0)
        }

        let sessionB = Session(name: "HostB", host: "198.51.100.2", username: "ops")
        let mockB = MockSSHSession(session: sessionB)
        try await mockB.connect()
        mockB.customDownloadHandler = { _, localURL, progress in
            try Data("PNG-PREVIEW-BYTES-B".utf8).write(to: localURL, options: .atomic)
            progress(1.0)
        }

        // Preview file with malicious-looking name on session A
        let traversalItem = SFTPItem(
            name: "../../etc/report.pdf",
            path: "/srv/docs/report.pdf",
            isDirectory: false,
            size: 19
        )
        let previewURLA = try await controller.previewRemoteItem(
            traversalItem,
            session: mockA,
            sessionId: sessionA.id
        )

        // Preview normal file on session B
        let imageItem = SFTPItem(
            name: "diagram 中文.png",
            path: "/srv/docs/diagram 中文.png",
            isDirectory: false,
            size: 19
        )
        let previewURLB = try await controller.previewRemoteItem(
            imageItem,
            session: mockB,
            sessionId: sessionB.id
        )

        XCTAssertEqual(presentedURLs, [previewURLA, previewURLB])
        XCTAssertEqual(previewURLA.lastPathComponent, "report.pdf")
        XCTAssertEqual(
            previewURLA.standardizedFileURL.deletingLastPathComponent().path,
            cacheRoot.appendingPathComponent(sessionA.id.uuidString, isDirectory: true).standardizedFileURL.path
        )

        // Verify 0o700 permissions on both root cache dir and per-session cache dir
        let rootPerms = try FileManager.default.attributesOfItem(atPath: cacheRoot.path)[.posixPermissions] as? Int
        let sessionAPerms = try FileManager.default.attributesOfItem(
            atPath: cacheRoot.appendingPathComponent(sessionA.id.uuidString).path
        )[.posixPermissions] as? Int
        XCTAssertEqual((rootPerms ?? 0) & 0o777, 0o700)
        XCTAssertEqual((sessionAPerms ?? 0) & 0o777, 0o700)

        // QLPreviewPanelDataSource returns current active preview item (previewURLB)
        XCTAssertEqual(controller.numberOfPreviewItems(in: nil), 1)
        let qlItem = controller.previewPanel(nil, previewItemAt: 0)
        XCTAssertEqual(qlItem?.previewItemURL?.standardizedFileURL, previewURLB.standardizedFileURL)

        // Cleanup session A removes ONLY session A's temp files
        controller.cleanupSessionCache(sessionId: sessionA.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: previewURLA.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheRoot.appendingPathComponent(sessionA.id.uuidString).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: previewURLB.path))

        // Cleanup all caches wipes everything cleanly
        controller.cleanupAllCaches()
        XCTAssertFalse(FileManager.default.fileExists(atPath: previewURLB.path))
        XCTAssertEqual(controller.numberOfPreviewItems(in: nil), 0)
    }

    // MARK: - TC-V37-SFTP-06: Space Shortcut Guard & SFTPView Wiring Regression

    @MainActor
    func testTC_V37_SFTP_06_SFTPViewSpaceShortcutGuardsAndUIMenuWiring() throws {
        // Space Quick Look must only fire when 1 item is selected and NOT renaming/searching/editing path
        XCTAssertTrue(SFTPView.shouldTriggerSpaceQuickLook(
            selectedCount: 1,
            isEditingPath: false,
            isFilterFocused: false,
            isRemoteSearchFocused: false,
            hasActiveModalPrompt: false
        ))
        XCTAssertFalse(SFTPView.shouldTriggerSpaceQuickLook(
            selectedCount: 0,
            isEditingPath: false,
            isFilterFocused: false,
            isRemoteSearchFocused: false,
            hasActiveModalPrompt: false
        ))
        XCTAssertFalse(SFTPView.shouldTriggerSpaceQuickLook(
            selectedCount: 1,
            isEditingPath: false,
            isFilterFocused: true,
            isRemoteSearchFocused: false,
            hasActiveModalPrompt: false
        ))
        XCTAssertFalse(SFTPView.shouldTriggerSpaceQuickLook(
            selectedCount: 1,
            isEditingPath: false,
            isFilterFocused: false,
            isRemoteSearchFocused: true,
            hasActiveModalPrompt: false
        ))
        XCTAssertFalse(SFTPView.shouldTriggerSpaceQuickLook(
            selectedCount: 1,
            isEditingPath: false,
            isFilterFocused: false,
            isRemoteSearchFocused: false,
            hasActiveModalPrompt: true
        ))

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sftpViewSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/ApexUI/SFTP/SFTPView.swift"),
            encoding: .utf8
        )
        let sftpOpsSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/ApexUI/SFTP/SFTPView+Operations.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(sftpViewSource.contains("快速预览 (Quick Look)"))
        XCTAssertTrue(sftpViewSource.contains("目录对比同步…"))
        XCTAssertTrue(sftpViewSource.contains("SFTPFolderCompareSheet"))
        XCTAssertTrue(sftpViewSource.contains("cleanupSessionCache"))
        XCTAssertTrue(sftpOpsSource.contains("SFTPQuickLookController"))
    }

    // MARK: - TC-V37-SFTP-07: Fast SFTPItem Directory Listing Parser Edge Cases

    func testTC_V37_SFTP_07_FastSFTPItemDirectoryListingParserAccuracyAndEdgeCases() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_735_200_000)
        let listing = [
            "total 128",
            "drwxr-xr-x 5 root wheel 160 1735000000 .",
            "drwxr-xr-x 8 root wheel 256 1735000000 ..",
            "-rw-r--r--@ 1 qa staff 42 946684800 中文  two spaces.txt\r",
            "-rw-r--r-- 1 qa staff 12 0  leading_epoch_zero.txt\r",
            "drwxrwxrwt+ 4 root wheel 4096 2026-11-25 14:30   two_leading_dir",
            "-rwsr-Sr-t 1 root wheel 8192 Nov 25 2024  setuid_sticky.bin",
            "-rwxr-xr-x 1 ops ops 512 25 Nov 2024 day_first.sh",
            "lrwxrwxrwx 1 qa staff 15 1700000000  spaced link -> /target/path -> v2\r"
        ].joined(separator: "\n")

        let items = SFTPItem.parseDirectoryListing(listing, path: "/srv/", now: fixedNow)
        XCTAssertEqual(items.count, 6)

        XCTAssertEqual(items[0].name, "中文  two spaces.txt")
        XCTAssertEqual(items[0].path, "/srv/中文  two spaces.txt")
        XCTAssertEqual(items[0].size, 42)
        XCTAssertEqual(items[0].permissions, 0o644)
        XCTAssertEqual(items[0].modificationDate.timeIntervalSince1970, 946_684_800)

        XCTAssertEqual(items[1].name, " leading_epoch_zero.txt")
        XCTAssertEqual(items[1].modificationDate.timeIntervalSince1970, 0)

        XCTAssertEqual(items[2].name, "  two_leading_dir")
        XCTAssertTrue(items[2].isDirectory)
        XCTAssertEqual(items[2].permissions, 0o1777)
        let isoComps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: items[2].modificationDate)
        XCTAssertEqual(isoComps.year, 2026)
        XCTAssertEqual(isoComps.month, 11)
        XCTAssertEqual(isoComps.day, 25)
        XCTAssertEqual(isoComps.hour, 14)
        XCTAssertEqual(isoComps.minute, 30)

        XCTAssertEqual(items[3].name, " setuid_sticky.bin")
        XCTAssertEqual(items[3].permissions, 0o7745)
        let bsdComps = Calendar.current.dateComponents([.year, .month, .day], from: items[3].modificationDate)
        XCTAssertEqual(bsdComps.year, 2024)
        XCTAssertEqual(bsdComps.month, 11)
        XCTAssertEqual(bsdComps.day, 25)

        XCTAssertEqual(items[4].name, "day_first.sh")
        XCTAssertEqual(items[4].permissions, 0o755)

        XCTAssertEqual(items[5].name, " spaced link")
        XCTAssertTrue(items[5].isSymlink)
        XCTAssertEqual(items[5].path, "/srv/ spaced link")
    }

    // MARK: - TC-V37-SFTP-08: 10,000 Entries Parsing Benchmark (< 15ms in Debug)

    func testTC_V37_SFTP_08_FastSFTPItemDirectoryListingParser10000EntriesUnder15msDebug() {
        var lines: [String] = []
        lines.reserveCapacity(10_002)
        lines.append("total 80000")
        lines.append("drwxr-xr-x 2 ops staff 4096 1735000000 .")
        for i in 0..<10_000 {
            switch i & 3 {
            case 0:
                lines.append("-rw-r--r-- 1 ops staff \(1024 + i) \(1_735_000_000 + i) service_log_\(i).log")
            case 1:
                lines.append("drwxr-xr-x 3 ops staff 4096 2026-11-25 14:30 module_dir_\(i)")
            case 2:
                lines.append("-rwxr-xr-x 1 ops staff \(512 + i) Dec 25 09:45 worker_\(i).sh")
            default:
                lines.append("lrwxrwxrwx 1 ops staff 24 \(1_735_000_000 + i) current_\(i) -> /opt/releases/v\(i)")
            }
        }
        let payload = lines.joined(separator: "\n")
        let fixedNow = Date(timeIntervalSince1970: 1_735_200_000)

        // Warmup
        let warmup = SFTPItem.parseDirectoryListing(payload, path: "/var/data", now: fixedNow)
        XCTAssertEqual(warmup.count, 10_000)

        // Best of 7 runs to eliminate transient VM/OS scheduling jitter while asserting < 15ms Debug budget
        var bestElapsed: Duration = .seconds(999)
        var parsedCount = 0
        for _ in 0..<7 {
            let start = ContinuousClock.now
            let parsed = SFTPItem.parseDirectoryListing(payload, path: "/var/data", now: fixedNow)
            let elapsed = start.duration(to: .now)
            parsedCount = parsed.count
            if elapsed < bestElapsed {
                bestElapsed = elapsed
            }
        }

        XCTAssertEqual(parsedCount, 10_000)
        XCTAssertLessThan(
            bestElapsed,
            .milliseconds(15),
            "10,000 ls -la entries must parse in < 15ms in Debug, actual: \(bestElapsed)"
        )
    }
}
