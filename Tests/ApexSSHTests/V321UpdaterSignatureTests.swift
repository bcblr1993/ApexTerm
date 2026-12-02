import AppKit
import SwiftUI
import XCTest
@testable import ApexCore
@testable import ApexUI

final class V321UpdaterSignatureTests: XCTestCase {
    private func packageRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func resolveV132ArchiveURL() -> URL? {
        let relativePath = "outputs/releases/v1.32.0/AetherTerm-v1.32.0-macos-arm64.tar.gz"
        let root = packageRoot()
        let direct = root.appendingPathComponent(relativePath)
        if FileManager.default.fileExists(atPath: direct.path) {
            return direct
        }

        // Worktrees share gitignored outputs/ in the main repository root next to .git.
        let dotGitURL = root.appendingPathComponent(".git")
        if let gitFileContent = try? String(contentsOf: dotGitURL, encoding: .utf8),
           let line = gitFileContent.components(separatedBy: .newlines).first(where: { $0.hasPrefix("gitdir:") }) {
            let rawGitDir = line.replacingOccurrences(of: "gitdir:", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            let gitDirURL = URL(fileURLWithPath: rawGitDir, relativeTo: root).standardizedFileURL
            if gitDirURL.deletingLastPathComponent().lastPathComponent == "worktrees" {
                let mainRepoRoot = gitDirURL
                    .deletingLastPathComponent() // worktrees
                    .deletingLastPathComponent() // .git
                    .deletingLastPathComponent() // repo root
                let mainArchive = mainRepoRoot.appendingPathComponent(relativePath)
                if FileManager.default.fileExists(atPath: mainArchive.path) {
                    return mainArchive
                }
            }
        }
        return nil
    }

    private func assertSignatureRejection(_ url: URL, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try UpdateManager.verifyCodeSignature(at: url), file: file, line: line) { error in
            let nsError = error as NSError
            XCTAssertEqual(nsError.domain, "UpdateManager", file: file, line: line)
            XCTAssertTrue([112, 113].contains(nsError.code), "Expected code 112 or 113, got \(nsError.code)", file: file, line: line)
            let message = nsError.localizedDescription
            XCTAssertFalse(message.contains("No such file or directory"), "Unexpected path-parsing error: \(message)", file: file, line: line)
            XCTAssertFalse(message.contains("invalid requirement specification"), "Unexpected requirement syntax error: \(message)", file: file, line: line)
        }
    }

    func testNativeSecStaticCodeRejectsUnsignedAdHocAndMissingBundles() throws {
        XCTAssertTrue(UpdateManager.codeSignatureRequirement.hasPrefix("="))
        XCTAssertTrue(UpdateManager.codeSignatureRequirement.contains(UpdateManager.expectedBundleIdentifier))
        XCTAssertTrue(UpdateManager.codeSignatureRequirement.contains(UpdateManager.expectedTeamIdentifier))

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("V321SigTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // 1. Missing bundle path
        let missingApp = tempDir.appendingPathComponent("Missing.app", isDirectory: true)
        assertSignatureRejection(missingApp)

        // 2. Minimal unsigned directory bundle
        let unsignedShellApp = tempDir.appendingPathComponent("UnsignedShell.app", isDirectory: true)
        try fm.createDirectory(at: unsignedShellApp.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try Data("bin".utf8).write(to: unsignedShellApp.appendingPathComponent("Contents/MacOS/ApexTerm"))
        assertSignatureRejection(unsignedShellApp)

        // 3. Unsigned Mach-O bundle with Info.plist
        let unsignedMachOApp = tempDir.appendingPathComponent("UnsignedMachO.app", isDirectory: true)
        let unsignedMacOS = unsignedMachOApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try fm.createDirectory(at: unsignedMacOS, withIntermediateDirectories: true)
        try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: unsignedMacOS.appendingPathComponent("ApexTerm"))
        let plist: [String: Any] = [
            "CFBundleIdentifier": UpdateManager.expectedBundleIdentifier,
            "CFBundleExecutable": "ApexTerm",
            "CFBundleShortVersionString": "1.32.1",
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: unsignedMachOApp.appendingPathComponent("Contents/Info.plist"))
        assertSignatureRejection(unsignedMachOApp)

        // 4. Ad-hoc signed bundle matching bundle identifier must still fail Apple anchor / Team ID requirement
        let adHocApp = tempDir.appendingPathComponent("AdHoc.app", isDirectory: true)
        try fm.copyItem(at: unsignedMachOApp, to: adHocApp)
        let signProc = Process()
        signProc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        signProc.arguments = ["--force", "--sign", "-", "--identifier", UpdateManager.expectedBundleIdentifier, adHocApp.path]
        signProc.standardOutput = FileHandle.nullDevice
        signProc.standardError = FileHandle.nullDevice
        try signProc.run()
        signProc.waitUntilExit()
        XCTAssertEqual(signProc.terminationStatus, 0)

        assertSignatureRejection(adHocApp)
    }

    func testVerifyCodeSignaturePassesOnRealV132ArchiveIfPresent() throws {
        guard let archiveURL = resolveV132ArchiveURL() else {
            throw XCTSkip("outputs/releases/v1.32.0/AetherTerm-v1.32.0-macos-arm64.tar.gz not present in environment")
        }

        let stagedApp = try UpdateManager.defaultExtractPackage(archiveURL: archiveURL, version: "1.32.0")
        defer { try? FileManager.default.removeItem(at: stagedApp.deletingLastPathComponent()) }

        XCTAssertNoThrow(try UpdateManager.verifyCodeSignature(at: stagedApp))
    }

    @MainActor
    func testUpdateSheetViewL10nAndRetryBehavior() async throws {
        let root = packageRoot()
        let sheetURL = root.appendingPathComponent("Sources/ApexUI/About/UpdateSheetView.swift")
        let sheetSource = try String(contentsOf: sheetURL, encoding: .utf8)
        let codeOnly = sheetSource
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        let hasHardcodedCJK = codeOnly.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        XCTAssertFalse(hasHardcodedCJK, "UpdateSheetView.swift must localize all UI strings via L10n")

        XCTAssertFalse(L10n.softwareUpdateTitle.isEmpty)
        XCTAssertTrue(L10n.updateCurrentVersionBuild(version: "1.32.1", build: "2026120201").contains("1.32.1"))
        XCTAssertTrue(L10n.updateNewVersion("1.32.1").contains("1.32.1"))
        XCTAssertTrue(L10n.updateCurrentVersionInline("1.32.0").contains("1.32.0"))
        XCTAssertFalse(L10n.releaseNotesSectionTitle.isEmpty)
        XCTAssertTrue(L10n.updateVersionLabel("1.32.1").contains("1.32.1"))
        XCTAssertTrue(L10n.autoShellIntegrationDesc.contains("本地"))
        XCTAssertTrue(L10n.autoShellIntegrationDesc.contains("OSC 133"))
        XCTAssertTrue(L10n.autoShellIntegrationDesc.contains("不再向远端交互终端自动键入脚本"))

        // Render UpdateSheetView in failed state
        let host = NSHostingView(rootView: UpdateSheetView().apexTheme())
        host.frame = NSRect(x: 0, y: 0, width: 460, height: 380)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.subviews.count, 0)

        // Retry with cached latestRelease should directly call startInAppUpdate without re-querying GitHub API
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("V321Retry-\(UUID().uuidString)", isDirectory: true)
        let stagedApp = tempDir.appendingPathComponent("AetherTerm.app", isDirectory: true)
        try FileManager.default.createDirectory(at: stagedApp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fetchTracker = FetchCounter()
        let managerWithRelease = UpdateManager(
            distributionChannel: .direct,
            fetch: { req in
                await fetchTracker.increment()
                return (Data(), HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!)
            },
            downloadHandler: { _, onProgress in
                onProgress(100, 100)
                let archive = tempDir.appendingPathComponent("update.tar.gz")
                try Data("archive".utf8).write(to: archive)
                return archive
            },
            extractHandler: { _, _ in stagedApp },
            signatureValidator: { _ in }
        )
        let release = ReleaseInfo(
            version: "1.32.1",
            releaseDate: "2026-12-02",
            title: "AetherTerm v1.32.1",
            notes: "Test",
            downloadUrl: "https://example.com/releases/v1.32.1",
            packageUrl: "https://example.com/AetherTerm-v1.32.1-macos-arm64.tar.gz",
            packageName: "AetherTerm-v1.32.1-macos-arm64.tar.gz",
            packageSize: 100
        )
        managerWithRelease.latestRelease = release
        managerWithRelease.status = .failed("校验失败")

        await UpdateSheetView.performRetry(using: managerWithRelease)
        let apiCallsWithRelease = await fetchTracker.count
        XCTAssertEqual(apiCallsWithRelease, 0, "Retry with existing latestRelease must directly re-run startInAppUpdate")
        guard case .readyToRestart(let ver, _) = managerWithRelease.status else {
            return XCTFail("Expected readyToRestart after direct retry, got \(managerWithRelease.status)")
        }
        XCTAssertEqual(ver, "1.32.1")

        // Retry when latestRelease == nil should fall back to checkForUpdates(manual: true)
        let fetchTrackerNoRelease = FetchCounter()
        let managerWithoutRelease = UpdateManager(
            distributionChannel: .direct,
            fetch: { req in
                await fetchTrackerNoRelease.increment()
                return (Data(#"{"tag_name":"v0.0.1","html_url":"https://example.com"}"#.utf8),
                        HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        managerWithoutRelease.status = .failed("网络错误")
        await UpdateSheetView.performRetry(using: managerWithoutRelease)
        let apiCallsWithoutRelease = await fetchTrackerNoRelease.count
        XCTAssertEqual(apiCallsWithoutRelease, 1, "Retry without latestRelease must call checkForUpdates")
    }

    func testAgentsMarkdownNonOverwriteRuleAndByteLimit() throws {
        let agentsURL = packageRoot().appendingPathComponent("AGENTS.md")
        let data = try Data(contentsOf: agentsURL)
        XCTAssertLessThan(data.count, 24_000, "AGENTS.md must stay strictly below 24,000 bytes (actual: \(data.count))")
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(text.contains("APEX_SKIP_LOCAL_INSTALL=1 ./scripts/build_app.sh"))
        XCTAssertTrue(text.contains("/Applications/AetherTerm.app"))
    }
}

private actor FetchCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}
