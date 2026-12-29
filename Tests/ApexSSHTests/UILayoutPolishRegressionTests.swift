import XCTest
import SwiftUI
import AppKit
@testable import ApexCore
@testable import ApexUI

@MainActor
final class UILayoutPolishRegressionTests: XCTestCase {
    private func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    func testWorkspaceDividersTrackPointerInStableCoordinates() throws {
        let drag = ApexSplitDividerHandle.resizeGesture
        XCTAssertEqual(drag.coordinateSpace, .global)
        XCTAssertLessThanOrEqual(drag.minimumDistance, 1)

        for file in ["WorkspaceSupportingViews.swift", "WorkspaceView.swift"] {
            let source = try String(
                contentsOf: repoRoot().appendingPathComponent("Sources/ApexUI/Workspace/\(file)"),
                encoding: .utf8
            )
            let handles = source.components(separatedBy: "ApexSplitDividerHandle(").dropFirst()
            XCTAssertFalse(handles.isEmpty)
            for handle in handles {
                let gesture = handle.components(separatedBy: ".onChanged").first ?? ""
                XCTAssertTrue(gesture.contains("ApexSplitDividerHandle.resizeGesture"),
                              "\(file) divider must track small movements independently of its own position")
            }
        }
    }

    // MARK: - 1. CloudSyncSettingsView uses aligned rows & avoids URL links in TextField labels

    func testCloudSyncSettingsAvoidsWrappedURLLabelsAndUsesAlignedFormRows() throws {
        let source = try String(
            contentsOf: repoRoot().appendingPathComponent("Sources/ApexUI/Settings/CloudSyncSettingsView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(source.contains("ApexFormFieldRow("), "CloudSyncSettingsView must use ApexFormFieldRow for consistent two-column alignment")
        XCTAssertFalse(source.contains("TextField(\n                \"仓库地址 (owner/repo 或 https://github.com/owner/repo)\""),
                       "GitHub repo TextField must put URL example in prompt, never in the label")
        XCTAssertFalse(source.contains("TextField(\n                \"WebDAV 服务地址 (如 https://dav.jianguoyun.com/dav/)\""),
                       "WebDAV URL TextField must put URL example in prompt, never in the label")
        XCTAssertTrue(source.contains("settings.sync.masterToggle"),
                      "CloudSyncSettingsView must expose a master sync switch")
        XCTAssertTrue(source.contains("settings.sync.sourceToggle."),
                      "CloudSyncSettingsView must expose individual per-source sync switches")
        XCTAssertTrue(source.contains(".pickerStyle(.segmented)\n                    .labelsHidden()"),
                      "Source segmented picker should hide redundant inner label inside ApexFormFieldRow")
        XCTAssertTrue(source.contains("prompt: Text(verbatim: \"owner/repo 或 https://github.com/owner/repo\")"),
                      "GitHub prompt must use Text(verbatim:) so SwiftUI does not turn URL into a blue link")
        XCTAssertTrue(source.contains("prompt: Text(verbatim: \"https://dav.jianguoyun.com/dav/\")"),
                      "WebDAV prompt must use Text(verbatim:) so SwiftUI does not turn URL into a blue link")
    }

    // MARK: - 2. SFTP & Behavior Settings use ApexStepperRow (no floating mid-row numbers)

    func testSettingsStepperRowsKeepValueAdjacentToStepper() throws {
        let source = try String(
            contentsOf: repoRoot().appendingPathComponent("Sources/ApexUI/Settings/SettingsView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(source.contains("ApexStepperRow(\n                    \"最大并发文件传输数\""),
                      "SFTP maxConcurrentTransfers must use ApexStepperRow")
        XCTAssertTrue(source.contains("ApexStepperRow(\n                    L10n.scrollbackBuffer"),
                      "Behavior scrollbackBuffer must use ApexStepperRow")
        XCTAssertFalse(source.contains("Stepper(\"\\(settings.maxConcurrentTransfers)\""),
                       "Must not place a labelled Stepper inside an HStack in grouped Form")
    }

    // MARK: - 3. SSH Key Vault Import Sheet uses clean stacked layout with zero duplicate labels

    func testSSHKeyImportSheetUsesDedicatedStackedModalWithoutDuplicateLabels() throws {
        let source = try String(
            contentsOf: repoRoot().appendingPathComponent("Sources/ApexUI/Settings/SSHKeyVaultSettingsView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(source.contains("public struct SSHKeyImportSheetView"))
        XCTAssertFalse(source.contains("TextField(\"公钥内容\", text: $importPublicKey)"),
                       "Must not render duplicate public-key labels inside a columns Form")

        let view = SSHKeyImportSheetView(
            name: .constant(""),
            privateKey: .constant(""),
            publicKey: .constant(""),
            passphrase: .constant(""),
            onCancel: {},
            onSubmit: {}
        ).apexTheme()
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 520, height: 500)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.subviews.count, 0)
    }

    // MARK: - 4. SessionEditModal uses ApexFormFieldRow for leading-aligned rounded inputs

    func testSessionEditModalUsesAlignedFormRows() throws {
        let source = try String(
            contentsOf: repoRoot().appendingPathComponent("Sources/ApexUI/Sidebar/SessionEditModal.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(source.contains("ApexFormFieldRow(L10n.sessionNameLabel"),
                      "SessionEditModal must use ApexFormFieldRow for consistent leading-aligned inputs")
        XCTAssertTrue(source.contains("ApexFormFieldRow(L10n.passwordLabel"),
                      "Password row must use ApexFormFieldRow with rounded bordered input")
        XCTAssertTrue(source.contains(".multilineTextAlignment(.leading)"),
                      "SessionEditModal inputs must be explicitly leading-aligned")
    }

    // MARK: - 5. AboutView badges stay strictly single-line and fit within 520pt width

    func testAboutViewBadgesNeverWrapAndLayoutCleanly() throws {
        let source = try String(
            contentsOf: repoRoot().appendingPathComponent("Sources/ApexUI/About/AboutView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(source.contains(".fixedSize(horizontal: true, vertical: false)"),
                      "AboutView tech badges must never wrap to 2 lines")
        XCTAssertTrue(source.contains(".lineLimit(1)"),
                      "AboutView tech badges must stay single-line")

        let host = NSHostingView(rootView: AboutView().apexTheme())
        let fit = host.fittingSize
        XCTAssertLessThanOrEqual(fit.width, 520.5, "AboutView must fit cleanly inside 520pt width")
        XCTAssertGreaterThan(fit.height, 260)
    }

    // MARK: - 5b. Sidebar sections disable macOS hover-only collapse chevrons so header buttons never shift

    func testSidebarSectionsAreNonCollapsibleSoHeaderIconsNeverShiftOnHover() throws {
        let source = try String(
            contentsOf: repoRoot().appendingPathComponent("Sources/ApexUI/Sidebar/SidebarView.swift"),
            encoding: .utf8
        )
        let nonCollapsibleCount = source.components(separatedBy: ".collapsible(false)").count - 1
        XCTAssertGreaterThanOrEqual(
            nonCollapsibleCount,
            2,
            "Both Local and Sessions sidebar sections must use .collapsible(false) so macOS hover chevrons do not shift header buttons"
        )

        let appSource = try String(
            contentsOf: repoRoot().appendingPathComponent("Sources/ApexTerm/ApexTermApp.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(
            appSource.contains(".navigationSplitViewColumnWidth("),
            "Sidebar must constrain its NavigationSplitView column width directly so it cannot stretch wildly with empty side margins"
        )
        XCTAssertLessThanOrEqual(ApexStyle.maxSidebarWidth, 300, "Sidebar max width should stay restrained (<= 300pt)")
    }

    func testUpdateNotesScrollForAvailableAndMatchingInstalledVersion() throws {
        let manager = UpdateManager.shared
        let saved = (manager.status, manager.latestRelease)
        defer { (manager.status, manager.latestRelease) = saved }
        let release = ReleaseInfo(version: "2.0.1", releaseDate: "2026-12-28", title: "AetherTerm",
                                  notes: String(repeating: "### Improvements\n- **Terminal** layout\n", count: 30),
                                  downloadUrl: "https://example.invalid")
        manager.latestRelease = release
        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for child in view.subviews {
                if let scroll = scrollView(in: child) { return scroll }
            }
            return nil
        }
        for status in [UpdateCheckStatus.updateAvailable(release), .upToDate(currentVersion: release.version),
                       .downloading(progress: 0.3, totalBytes: 100, receivedBytes: 30),
                       .preparing(message: "Checking"),
                       .readyToRestart(version: release.version, stagingAppURL: FileManager.default.temporaryDirectory),
                       .upToDate(currentVersion: "2.0.2")] {
            manager.status = status
            let host = NSHostingView(rootView: UpdateSheetView().apexTheme())
            host.frame.size = CGSize(width: UpdateSheetView.sheetWidth, height: UpdateSheetView.sheetHeight)
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            let scroll = scrollView(in: host)
            if status == .upToDate(currentVersion: "2.0.2") {
                XCTAssertNil(scroll, "Never present another version’s notes as installed")
            } else {
                let viewport = try XCTUnwrap(scroll, "Missing release notes for \(status)")
                XCTAssertGreaterThan(viewport.contentSize.height, 150)
                XCTAssertGreaterThan(viewport.documentView?.frame.height ?? 0, viewport.contentSize.height)
            }
        }
        XCTAssertEqual(ReleaseInfo.sanitizedReleaseNotes("<!-- aethernative hidden -->"), "此版本暂无更新日志。")
    }

    // MARK: - 5c. UpdateSheetView strips hidden HTML metadata comments & uses fixed non-clipping sheet height

    func testUpdateSheetStripsHiddenMetadataAndUsesFixedHeight() async throws {
        let rawBody = """
        ## AetherTerm v2.0.1 (Build 2026122801)

        ### ⚡️ 体验优化
        - **侧边栏精简**：锁定分栏宽度范围。

        <!-- aethernative
        build: "2026122801"
        summary:
          zh: "摘要"
          en: "Summary"
        notes:
          - title: {"zh":"优化","en":"Polish"}
            items:
              - {"zh":"项目","en":"Item"}
        -->
        """
        XCTAssertEqual(ReleaseInfo.sanitizedReleaseNotes("Visible\n<!-- aethernative\nsummary: internal"), "Visible")
        let cleaned = ReleaseInfo.sanitizedReleaseNotes(rawBody)
        XCTAssertFalse(cleaned.contains("aethernative"), "Hidden website sync metadata must be stripped from in-app notes")
        XCTAssertFalse(cleaned.contains("<!--"), "HTML comments must be stripped from in-app notes")
        XCTAssertTrue(cleaned.contains("侧边栏精简"), "Visible release notes must be preserved")

        let json = """
        {
          "tag_name": "v2.0.1",
          "name": "AetherTerm v2.0.1",
          "body": \(String(data: try JSONEncoder().encode(rawBody), encoding: .utf8)!),
          "published_at": "2026-12-28T02:26:00Z",
          "html_url": "https://github.com/bcblr1993/ApexTerm/releases/tag/v2.0.1",
          "assets": []
        }
        """.data(using: .utf8)!
        let manager = UpdateManager(distributionChannel: .direct) { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (json, response)
        }
        manager.customCurrentVersion = "2.0.0"
        await manager.checkForUpdates(manual: false, promptSheet: false)
        let parsed = try XCTUnwrap(manager.latestRelease)
        XCTAssertFalse(parsed.notes.contains("aethernative"))
        XCTAssertTrue(parsed.notes.contains("侧边栏精简"))

        XCTAssertGreaterThanOrEqual(UpdateSheetView.sheetWidth, 440)
        XCTAssertGreaterThanOrEqual(UpdateSheetView.sheetHeight, 360)

        // Verify ALL 8 UpdateSheetView states maintain exact uniform sheet dimensions (no top/bottom clipping on transition)
        let originalStatus = UpdateManager.shared.status
        let originalVersion = UpdateManager.shared.customCurrentVersion
        defer {
            UpdateManager.shared.status = originalStatus
            UpdateManager.shared.customCurrentVersion = originalVersion
        }
        UpdateManager.shared.customCurrentVersion = "2.0.1"
        let sampleRelease = ReleaseInfo(
            version: "2.0.2",
            releaseDate: "2026-12-28",
            title: "AetherTerm v2.0.2",
            notes: rawBody,
            downloadUrl: "https://github.com/bcblr1993/ApexTerm/releases/tag/v2.0.2",
            packageSize: 9_800_000
        )
        let allStates: [UpdateCheckStatus] = [
            .idle,
            .checking,
            .updateAvailable(sampleRelease),
            .downloading(progress: 0.42, totalBytes: 9_800_000, receivedBytes: 4_116_000),
            .preparing(message: "正在校验签名与解压更新包..."),
            .readyToRestart(version: "2.0.2", stagingAppURL: FileManager.default.temporaryDirectory),
            .upToDate(currentVersion: "2.0.2"),
            .failed("网络连接超时，请稍后重试。")
        ]
        for state in allStates {
            UpdateManager.shared.status = state
            let host = NSHostingView(rootView: UpdateSheetView().apexTheme())
            host.frame = NSRect(x: 0, y: 0, width: UpdateSheetView.sheetWidth, height: UpdateSheetView.sheetHeight)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, UpdateSheetView.sheetWidth, accuracy: 1.0, "Width must stay uniform in state \(state)")
            XCTAssertEqual(host.fittingSize.height, UpdateSheetView.sheetHeight, accuracy: 1.0, "Height must stay uniform in state \(state)")
            XCTAssertGreaterThan(host.subviews.count, 0)
        }
    }

    // MARK: - 5d. Core screens render cleanly across all modes/sources/widths without overflow

    func testCoreScreensMultiStateLayoutSmokeMatrix() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("apex_rg23_matrix_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SessionStore(baseDirectory: tempDir)
        let sampleSession = Session(
            name: "prod-web-01",
            host: "198.51.100.10",
            port: 22,
            username: "ops",
            authMethod: .password(keychainRef: ""),
            folder: "常用会话",
            environmentTier: .prod
        )
        store.sessions = [sampleSession]

        // 1. Sidebar across min (200pt), ideal (252pt), and max (300pt) widths
        let sidebar = SidebarView(store: store, selectedSession: .constant(nil), onConnect: { _ in }).apexTheme()
        for width in [ApexStyle.minSidebarWidth, ApexStyle.idealSidebarWidth, ApexStyle.maxSidebarWidth] {
            let host = NSHostingView(rootView: sidebar)
            host.frame = NSRect(x: 0, y: 0, width: width, height: 560)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.subviews.count, 0, "Sidebar must lay out cleanly at \(width)pt")
            XCTAssertLessThanOrEqual(host.fittingSize.width, 260, "Sidebar must not overflow horizontally at \(width)pt")
        }

        // 2. Cloud Sync across all 4 sync sources
        for sourceType in SyncSourceType.allCases {
            let defaults = InMemoryTestUserDefaults()
            let manager = iCloudSyncManager(
                storageBackend: nil,
                sessionStore: store,
                stateStorageURL: tempDir.appendingPathComponent("state_\(sourceType.rawValue).json"),
                userDefaults: defaults
            )
            var cfg = manager.sourceConfiguration
            cfg.sourceType = sourceType
            manager.updateSourceConfiguration(cfg)
            let host = NSHostingView(rootView: CloudSyncSettingsView(syncManager: manager, sessionStore: store).apexTheme())
            host.frame = NSRect(x: 0, y: 0, width: SettingsView.contentWidth, height: 540)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.subviews.count, 0, "CloudSyncSettingsView must lay out cleanly for \(sourceType)")
        }

        // 3. SessionEditModal across create, edit (password/key/cert/agent), and clone modes
        let modalVariants: [Session?] = [
            nil,
            sampleSession,
            Session(name: "key-host", host: "198.51.100.20", username: "ops", authMethod: .privateKey(keychainRef: "~/.ssh/id_ed25519", passphraseRef: nil)),
            Session(name: "cert-host", host: "198.51.100.30", username: "ops", authMethod: .certificate(keychainRef: "~/.ssh/id_ed25519", certificatePath: "~/.ssh/id_ed25519-cert.pub", passphraseRef: nil)),
            Session(name: "agent-host", host: "198.51.100.40", username: "ops", authMethod: .agent)
        ]
        for (idx, session) in modalVariants.enumerated() {
            let host = NSHostingView(rootView: SessionEditModal(session: session, isCloning: idx == 1) { _ in }.apexTheme())
            host.frame = NSRect(x: 0, y: 0, width: 580, height: 590)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.subviews.count, 0, "SessionEditModal variant \(idx) must lay out cleanly")
        }
    }

    // MARK: - 5e. FolderManagerSheet & FolderStylePicker zero-clipping, aligned row actions & neutral menu tint

    func testFolderManagerAndStylePickerLayoutAlignmentAndMenuTint() throws {
        // 1. Style picker geometry must never overflow its popover frame (6-col icon grid == 8-swatch color row == innerWidth)
        XCTAssertEqual(
            FolderStylePickerContent.iconGridWidth,
            FolderStylePickerContent.colorRowWidth,
            accuracy: 0.5,
            "Icon grid and color swatch row must have identical width for crisp edge alignment"
        )
        XCTAssertLessThanOrEqual(
            FolderStylePickerContent.colorRowWidth + FolderStylePickerContent.horizontalPadding * 2,
            FolderStylePickerContent.popoverWidth,
            "Style picker content + padding must fit completely inside popoverWidth with zero horizontal clipping"
        )

        let pickerHost = NSHostingView(
            rootView: FolderStylePickerContent(
                defaultIcon: SessionFolder.defaultIcon(for: "生产环境"),
                selectedIcon: nil,
                selectedColorHex: nil,
                onSelect: { _, _ in },
                onReset: {}
            )
            .apexTheme()
        )
        pickerHost.frame = NSRect(x: 0, y: 0, width: FolderStylePickerContent.popoverWidth, height: 220)
        pickerHost.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(
            pickerHost.fittingSize.width,
            FolderStylePickerContent.popoverWidth + 0.5,
            "Rendered FolderStylePickerContent must never exceed popoverWidth"
        )

        // 2. FolderManagerSheet source guards: aligned columns, popover theme & bottom arrow, neutral merge menu tint
        let folderManagerSource = try String(
            contentsOf: repoRoot().appendingPathComponent("Sources/ApexUI/Sidebar/FolderManagerSheet.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(
            folderManagerSource.contains("FolderStylePickerContent("),
            "FolderManagerSheet must use the shared non-clipping FolderStylePickerContent"
        )
        XCTAssertTrue(
            folderManagerSource.contains("arrowEdge: .bottom"),
            "Folder style popovers should anchor with arrowEdge: .bottom so they do not obscure the header and creation bar"
        )
        XCTAssertTrue(
            folderManagerSource.contains(".apexTheme()"),
            "Folder style popovers must propagate .apexTheme() explicitly"
        )
        XCTAssertTrue(
            folderManagerSource.contains("isSelected: stylePopoverFolder == folder"),
            "Paintbrush icon button must visually highlight when its popover is active"
        )
        XCTAssertTrue(
            folderManagerSource.contains(".menuStyle(.borderlessButton)\n                            .menuIndicator(.hidden)\n                            .tint(ApexStyle.secondary)"),
            "Merge menu trigger must explicitly set .tint(ApexStyle.secondary) so macOS borderlessButton does not paint it accent blue"
        )
        XCTAssertTrue(
            folderManagerSource.contains("managementColumnWidth"),
            "Protected default folder rows must reserve the same trailing column width so reorder and style buttons align vertically across rows"
        )
        XCTAssertFalse(
            folderManagerSource.contains("private struct FolderStyleTarget"),
            "Dead unused FolderStyleTarget type should be removed"
        )

        // 3. SidebarFolderStyleSheet must also reuse FolderStylePickerContent so its 8 color swatches never overflow
        let sidebarSource = try String(
            contentsOf: repoRoot().appendingPathComponent("Sources/ApexUI/Sidebar/SidebarView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(
            sidebarSource.contains("FolderStylePickerContent("),
            "SidebarFolderStyleSheet must reuse FolderStylePickerContent to avoid horizontal swatch clipping"
        )

        // 4. All borderless ApexMenuTrigger menus across the app must avoid accidental blue accent tinting
        let filesToCheck = [
            "Sources/ApexUI/Sidebar/FolderManagerSheet.swift",
            "Sources/ApexUI/Sidebar/SessionEditModal.swift",
            "Sources/ApexUI/Settings/SSHKeyVaultSettingsView.swift",
            "Sources/ApexUI/Settings/TriggerManagerSheet.swift",
            "Sources/ApexUI/Workspace/WorkspaceSupportingViews.swift"
        ]
        for relPath in filesToCheck {
            let content = try String(
                contentsOf: repoRoot().appendingPathComponent(relPath),
                encoding: .utf8
            )
            XCTAssertTrue(
                content.contains(".tint(ApexStyle.secondary)"),
                "\(relPath) must set .tint(ApexStyle.secondary) on borderless ApexMenuTrigger menus"
            )
        }

        // 5. Render FolderManagerSheet with default + custom folders and ensure clean layout
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("apex_folder_mgr_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SessionStore(baseDirectory: tempDir)
        store.createFolder(name: "生产环境")
        store.sessions = [
            Session(name: "web-01", host: "198.51.100.10", username: "ops", folder: "常用会话"),
            Session(name: "qa-01", host: "203.0.113.10", username: "ops", folder: "公司测试机器")
        ]
        let sheetHost = NSHostingView(rootView: FolderManagerSheet(store: store).apexTheme())
        sheetHost.frame = NSRect(x: 0, y: 0, width: 600, height: 500)
        sheetHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(sheetHost.subviews.count, 0)
    }

    // MARK: - 6. Optional Visual Preview Renderer (only runs when APEX_CAPTURE_PREVIEW_DIR is set)

    func testCaptureVisualPreviewsIfRequested() throws {
        guard let outputDirPath = ProcessInfo.processInfo.environment["APEX_CAPTURE_PREVIEW_DIR"],
              !outputDirPath.isEmpty else {
            return
        }

        _ = NSApplication.shared
        let outDir = URL(fileURLWithPath: outputDirPath, isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let settings = AppSettings.shared
        let originalFollowsSystem = settings.followsSystemAppearance
        let originalTheme = settings.themePreset
        defer {
            settings.followsSystemAppearance = originalFollowsSystem
            settings.themePreset = originalTheme
        }

        settings.followsSystemAppearance = false
        settings.themePreset = .nativeLight

        // 1-5: Cloud Sync Settings across all 5 sources (including Bitwarden / Vaultwarden)
        for (filename, sourceType) in [
            ("01_sync_sftp.png", SyncSourceType.customSFTP),
            ("03_sync_github.png", SyncSourceType.githubRepo),
            ("04_sync_webdav.png", SyncSourceType.webdav),
            ("06_sync_icloud.png", SyncSourceType.iCloud),
            ("17_sync_bitwarden.png", SyncSourceType.bitwarden)
        ] {
            let defaults = InMemoryTestUserDefaults()
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("apex_preview_\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let store = SessionStore(baseDirectory: tempDir)
            let manager = iCloudSyncManager(
                storageBackend: nil,
                sessionStore: store,
                stateStorageURL: tempDir.appendingPathComponent("sync_state.json"),
                userDefaults: defaults
            )
            var cfg = manager.sourceConfiguration
            cfg.setSource(.iCloud, enabled: true)
            cfg.setSource(sourceType, enabled: true)
            cfg.sourceType = sourceType
            manager.updateSourceConfiguration(cfg)

            let view = CloudSyncSettingsView(syncManager: manager, sessionStore: store)
                .frame(width: 720, height: 640)
                .apexTheme()
            try renderSnapshot(view, size: CGSize(width: 720, height: 640), dark: false, to: outDir.appendingPathComponent(filename))
            try? FileManager.default.removeItem(at: tempDir)
        }

        // 15 & 16: Cloud Sync Master Switch OFF vs Multi-Source ON
        do {
            let defaults = InMemoryTestUserDefaults()
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("apex_preview_sw_\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let store = SessionStore(baseDirectory: tempDir)
            let manager = iCloudSyncManager(
                storageBackend: nil,
                sessionStore: store,
                stateStorageURL: tempDir.appendingPathComponent("sync_state.json"),
                userDefaults: defaults
            )
            var cfg = manager.sourceConfiguration
            cfg.isSyncEnabled = true
            cfg.setSource(.iCloud, enabled: true)
            cfg.setSource(.githubRepo, enabled: true)
            cfg.github.repositoryInput = "ops-team/aetherterm-vault"
            cfg.sourceType = .githubRepo
            manager.updateSourceConfiguration(cfg)
            let onView = CloudSyncSettingsView(syncManager: manager, sessionStore: store)
                .frame(width: 720, height: 640)
                .apexTheme()
            try renderSnapshot(onView, size: CGSize(width: 720, height: 640), dark: false, to: outDir.appendingPathComponent("15_sync_switches_on.png"))

            cfg.isSyncEnabled = false
            manager.updateSourceConfiguration(cfg)
            let offView = CloudSyncSettingsView(syncManager: manager, sessionStore: store)
                .frame(width: 720, height: 640)
                .apexTheme()
            try renderSnapshot(offView, size: CGSize(width: 720, height: 640), dark: false, to: outDir.appendingPathComponent("16_sync_switches_off.png"))
        }

        // 2: SSH Key Import Sheet
        let importSheet = SSHKeyImportSheetView(
            name: .constant(""),
            privateKey: .constant(""),
            publicKey: .constant(""),
            passphrase: .constant(""),
            onCancel: {},
            onSubmit: {}
        ).apexTheme()
        try renderSnapshot(importSheet, size: CGSize(width: 520, height: 504), dark: false, to: outDir.appendingPathComponent("02_import_ssh_key.png"))

        // 5: SFTP Settings Tab
        let sftpSettings = SettingsView(initialTab: 3).apexTheme()
        try renderSnapshot(sftpSettings, size: CGSize(width: 720, height: 512), dark: false, to: outDir.appendingPathComponent("05_sftp_settings.png"))

        // 7: New SSH Session Modal
        let newSession = SessionEditModal(session: nil) { _ in }.apexTheme()
        try renderSnapshot(newSession, size: CGSize(width: 580, height: 590), dark: false, to: outDir.appendingPathComponent("07_new_ssh_session.png"))

        // 8: About Dialog
        let aboutView = AboutView().apexTheme()
        try renderSnapshot(aboutView, size: CGSize(width: 520, height: 390), dark: false, to: outDir.appendingPathComponent("08_about_dialog.png"))

        // 11: Redesigned Sidebar (Light & Dark at ideal 252pt width)
        let sidebarTempDir = FileManager.default.temporaryDirectory.appendingPathComponent("apex_sidebar_preview_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: sidebarTempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sidebarTempDir) }
        let sidebarStore = SessionStore(baseDirectory: sidebarTempDir)
        sidebarStore.sessions = [
            Session(name: "k8s-prod-01", host: "198.51.100.10", username: "ops", folder: "常用会话", environmentTier: .prod),
            Session(name: "db-primary", host: "198.51.100.20", username: "postgres", folder: "常用会话", environmentTier: .prod),
            Session(name: "gateway-edge", host: "198.51.100.30", username: "root", folder: "常用会话"),
            Session(name: "qa-runner-01", host: "203.0.113.71", username: "deploy", folder: "公司测试机器", environmentTier: .staging)
        ]
        let sidebarPreview = SidebarView(
            store: sidebarStore,
            selectedSession: .constant(nil),
            onConnect: { _ in }
        ).apexTheme()
        try renderSnapshot(sidebarPreview, size: CGSize(width: 252, height: 560), dark: false, to: outDir.appendingPathComponent("11_sidebar_light.png"))

        // Dark mode spot checks
        settings.themePreset = .modern
        try renderSnapshot(importSheet, size: CGSize(width: 520, height: 504), dark: true, to: outDir.appendingPathComponent("09_dark_import_ssh_key.png"))
        try renderSnapshot(aboutView, size: CGSize(width: 520, height: 390), dark: true, to: outDir.appendingPathComponent("10_dark_about_dialog.png"))
        try renderSnapshot(sidebarPreview, size: CGSize(width: 252, height: 560), dark: true, to: outDir.appendingPathComponent("12_sidebar_dark.png"))

        // 13: UpdateSheetView (.updateAvailable with hidden aethernative metadata stripped)
        let originalStatus = UpdateManager.shared.status
        let originalRelease = UpdateManager.shared.latestRelease
        defer { UpdateManager.shared.latestRelease = originalRelease }
        let originalVersion = UpdateManager.shared.customCurrentVersion
        defer {
            UpdateManager.shared.status = originalStatus
            UpdateManager.shared.customCurrentVersion = originalVersion
        }
        UpdateManager.shared.customCurrentVersion = "2.0.0"
        UpdateManager.shared.status = .updateAvailable(ReleaseInfo(
            version: "2.0.1",
            releaseDate: "2026-12-28",
            title: "AetherTerm v2.0.1",
            notes: """
            ## AetherTerm v2.0.1 (Build 2026122801)

            ### ⚡️ 体验优化
            - **侧边栏视觉精简与分栏宽度约束**：将侧边栏宽度锁定在 200–300pt，快速直连改为按需展开。
            - **多源云端同步设置页重构**：统一四源表单两栏左对齐布局，消除占位链接变蓝。

            ### 🐞 问题修复
            - **修复侧边栏悬停图标漂移**与 SFTP 步进器错位。

            <!-- aethernative
            build: "2026122801"
            summary:
              zh: "不应出现在弹窗内"
              en: "Must not appear"
            -->
            """,
            downloadUrl: "https://github.com/bcblr1993/ApexTerm/releases/tag/v2.0.1",
            packageSize: 9_756_977
        ))
        settings.themePreset = .nativeLight
        try renderSnapshot(
            UpdateSheetView().apexTheme(),
            size: CGSize(width: UpdateSheetView.sheetWidth, height: UpdateSheetView.sheetHeight),
            dark: false,
            to: outDir.appendingPathComponent("13_update_sheet_light.png")
        )
        settings.themePreset = .modern
        try renderSnapshot(
            UpdateSheetView().apexTheme(),
            size: CGSize(width: UpdateSheetView.sheetWidth, height: UpdateSheetView.sheetHeight),
            dark: true,
            to: outDir.appendingPathComponent("14_update_sheet_dark.png")
        )

        if case .updateAvailable(let release) = UpdateManager.shared.status {
            UpdateManager.shared.latestRelease = release
            UpdateManager.shared.customCurrentVersion = release.version
            UpdateManager.shared.status = .upToDate(currentVersion: release.version)
            settings.themePreset = .nativeLight
            try renderSnapshot(
                UpdateSheetView().apexTheme(),
                size: CGSize(width: UpdateSheetView.sheetWidth, height: UpdateSheetView.sheetHeight),
                dark: false,
                to: outDir.appendingPathComponent("14_update_current_light.png")
            )
        }

        // 18-21: FolderManagerSheet & FolderStylePickerContent (Light & Dark)
        let folderPreviewDir = FileManager.default.temporaryDirectory.appendingPathComponent("apex_folder_preview_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folderPreviewDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folderPreviewDir) }
        let folderStore = SessionStore(baseDirectory: folderPreviewDir)
        folderStore.createFolder(name: "生产环境")
        folderStore.sessions = [
            Session(name: "k8s-prod-01", host: "198.51.100.10", username: "ops", folder: "常用会话", environmentTier: .prod),
            Session(name: "db-primary", host: "198.51.100.20", username: "postgres", folder: "常用会话", environmentTier: .prod),
            Session(name: "gateway-edge", host: "198.51.100.30", username: "root", folder: "常用会话"),
            Session(name: "qa-runner-01", host: "203.0.113.71", username: "deploy", folder: "公司测试机器", environmentTier: .staging)
        ]
        folderStore.reorderFolders(["生产环境", "常用会话", "公司测试机器"])

        let makeStylePickerDefault = {
            FolderStylePickerContent(
                defaultIcon: SessionFolder.defaultIcon(for: "生产环境"),
                selectedIcon: nil,
                selectedColorHex: nil,
                onSelect: { _, _ in },
                onReset: {}
            )
            .background(ApexStyle.surface)
            .apexTheme()
        }
        let makeStylePickerSelected = {
            FolderStylePickerContent(
                defaultIcon: SessionFolder.defaultIcon(for: "生产环境"),
                selectedIcon: "flame.fill",
                selectedColorHex: "#FF453A",
                onSelect: { _, _ in },
                onReset: {}
            )
            .background(ApexStyle.surface)
            .apexTheme()
        }

        settings.themePreset = .nativeLight
        try renderSnapshot(FolderManagerSheet(store: folderStore).apexTheme(), size: CGSize(width: 600, height: 480), dark: false, to: outDir.appendingPathComponent("18_folder_manager_light.png"))
        try renderSnapshot(makeStylePickerDefault(), size: CGSize(width: FolderStylePickerContent.popoverWidth, height: 215), dark: false, to: outDir.appendingPathComponent("20_folder_style_picker_default_light.png"))
        try renderSnapshot(makeStylePickerSelected(), size: CGSize(width: FolderStylePickerContent.popoverWidth, height: 215), dark: false, to: outDir.appendingPathComponent("21_folder_style_picker_selected_light.png"))

        settings.themePreset = .modern
        try renderSnapshot(FolderManagerSheet(store: folderStore).apexTheme(), size: CGSize(width: 600, height: 480), dark: true, to: outDir.appendingPathComponent("19_folder_manager_dark.png"))
        try renderSnapshot(makeStylePickerSelected(), size: CGSize(width: FolderStylePickerContent.popoverWidth, height: 215), dark: true, to: outDir.appendingPathComponent("22_folder_style_picker_selected_dark.png"))
    }

    func renderSnapshot<V: View>(_ view: V, size: CGSize, dark: Bool, to url: URL) throws {
        let appearanceName: NSAppearance.Name = dark ? .darkAqua : .aqua
        let appearance = NSAppearance(named: appearanceName)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.appearance = appearance
        window.isReleasedWhenClosed = false
        window.backgroundColor = dark ? NSColor(calibratedWhite: 0.11, alpha: 1) : .windowBackgroundColor

        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        hosting.appearance = appearance
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        hosting.layoutSubtreeIfNeeded()

        let scale: CGFloat = 2.0
        let pixelWidth = Int(size.width * scale)
        let pixelHeight = Int(size.height * scale)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelWidth,
            pixelsHigh: pixelHeight,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            XCTFail("Failed to allocate bitmap rep")
            return
        }
        rep.size = size
        hosting.cacheDisplay(in: hosting.bounds, to: rep)

        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            XCTFail("Failed to encode PNG")
            return
        }
        try pngData.write(to: url)
        window.close()
    }
}
