import Foundation
import AppKit
import Quartz
import Darwin
import os
import ApexCore
import ApexSSH

/// Result of pre-flight Quick Look eligibility check for a remote SFTP entry.
public enum SFTPQuickLookValidation: Equatable, Sendable {
    case allowed
    case rejectedParentEntry(message: String)
    case rejectedDirectory(message: String)
    case rejectedOversized(actualBytes: UInt64, maxBytes: UInt64, message: String)
    case rejectedUnsafeName(message: String)
}

/// Errors thrown by `SFTPQuickLookController`.
public enum SFTPQuickLookError: LocalizedError, Equatable, Sendable {
    case validationFailed(String)
    case cacheContainmentViolation

    public var errorDescription: String? {
        switch self {
        case .validationFailed(let message):
            return message
        case .cacheContainmentViolation:
            return "预览缓存路径安全校验未通过，已阻止写入"
        }
    }
}

/// Native macOS `QLPreviewPanel` controller for remote SFTP files with isolated `0o700` per-session
/// temporary caches, `15 MB` size cap protection, and automatic teardown/disconnect cleanup.
@MainActor
public final class SFTPQuickLookController: NSObject, ObservableObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    public static let defaultMaxPreviewBytes: UInt64 = 15 * 1024 * 1024

    public static var defaultCacheRootURL: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("AetherTermQuickLook", isDirectory: true)
    }

    public static let shared = SFTPQuickLookController()

    public typealias PanelPresenter = @MainActor (URL) -> Void

    public let cacheRootURL: URL
    public var maxPreviewBytes: UInt64
    private let customPanelPresenter: PanelPresenter?

    @Published public private(set) var isDownloadingPreview: Bool = false
    @Published public private(set) var activeRemotePath: String? = nil
    @Published public private(set) var activeSessionID: UUID? = nil
    @Published public private(set) var currentPreviewFileURL: URL? = nil

    private let previewURLBox = OSAllocatedUnfairLock<URL?>(initialState: nil)
    nonisolated(unsafe) private var terminationObserver: NSObjectProtocol?
    nonisolated(unsafe) private var appLockObserver: NSObjectProtocol?

    public init(
        cacheRootURL: URL = SFTPQuickLookController.defaultCacheRootURL,
        maxPreviewBytes: UInt64 = SFTPQuickLookController.defaultMaxPreviewBytes,
        panelPresenter: PanelPresenter? = nil
    ) {
        self.cacheRootURL = cacheRootURL
        self.maxPreviewBytes = maxPreviewBytes
        self.customPanelPresenter = panelPresenter
        super.init()

        let root = cacheRootURL
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { _ in
            try? FileManager.default.removeItem(at: root)
        }
        appLockObserver = NotificationCenter.default.addObserver(
            forName: AppLockManager.appDidLockNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.dismissPreviewForAppLock()
            }
        }
    }

    deinit {
        if let terminationObserver {
            NotificationCenter.default.removeObserver(terminationObserver)
        }
        if let appLockObserver {
            NotificationCenter.default.removeObserver(appLockObserver)
        }
    }

    /// Immediately closes any floating Quick Look panel and clears preview metadata when App Lock engages.
    public func dismissPreviewForAppLock() {
        clearActivePreviewItem()
    }

    // MARK: - Validation & Basename Sanitization

    /// Sanitizes any remote filename into a flat basename incapable of escaping a cache directory (`..`, `/`, `\`, NUL).
    nonisolated public static func sanitizeBasename(_ rawName: String) -> String {
        let normalizedSeparators = rawName.replacingOccurrences(of: "\\", with: "/")
        let lastSegment = normalizedSeparators
            .split(separator: "/", omittingEmptySubsequences: true)
            .last
            .map(String.init) ?? ""

        var cleaned = String()
        cleaned.reserveCapacity(lastSegment.count)
        for scalar in lastSegment.unicodeScalars {
            if scalar == "/" || scalar == "\\" || scalar == "\0" || scalar == ":" || scalar.value < 0x20 || scalar.value == 0x7F {
                cleaned.append("_")
            } else {
                cleaned.unicodeScalars.append(scalar)
            }
        }

        let trimmedDots = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedDots.isEmpty || trimmedDots == "." || trimmedDots == ".." {
            return "preview_file"
        }
        return cleaned
    }

    /// Validates whether `item` is a regular file within `maxPreviewBytes`.
    public func validate(item: SFTPItem) -> SFTPQuickLookValidation {
        if item.isParentNavigationEntry || item.name == "." || item.name == ".." {
            return .rejectedParentEntry(message: "上级目录导航项不支持快速预览")
        }
        if item.isDirectory {
            return .rejectedDirectory(message: "文件夹「\(item.name)」不支持直接空格预览，请双击进入目录查看")
        }
        let trimmed = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .rejectedUnsafeName(message: "文件名为空，无法快速预览")
        }
        if item.size > maxPreviewBytes {
            let maxMB = Double(maxPreviewBytes) / (1024.0 * 1024.0)
            let formattedCap = String(format: "%.0f MB", maxMB)
            return .rejectedOversized(
                actualBytes: item.size,
                maxBytes: maxPreviewBytes,
                message: "「\(item.name)」大小为 \(item.formattedSize)，超过快速预览上限 (\(formattedCap))，请下载到本地后查看"
            )
        }
        return .allowed
    }

    // MARK: - Preview Execution & Secure `0o700` Cache Management

    /// Downloads `item` into `<cacheRootURL>/<sessionId>/<sanitizedBasename>` (strict `0o700` directory permissions)
    /// and presents or refreshes `QLPreviewPanel.shared()`.
    @discardableResult
    public func previewRemoteItem(
        _ item: SFTPItem,
        session: any SSHSessionProtocol,
        sessionId: UUID
    ) async throws -> URL {
        switch validate(item: item) {
        case .allowed:
            break
        case .rejectedParentEntry(let msg),
             .rejectedDirectory(let msg),
             .rejectedOversized(_, _, let msg),
             .rejectedUnsafeName(let msg):
            throw SFTPQuickLookError.validationFailed(msg)
        }

        let sessionDir = try ensureSecureSessionDirectory(sessionId: sessionId)
        let safeName = Self.sanitizeBasename(item.name)
        let destinationURL = sessionDir.appendingPathComponent(safeName, isDirectory: false)

        // Defense-in-depth containment check
        let expectedParentPath = sessionDir.standardizedFileURL.path
        let actualParentPath = destinationURL.standardizedFileURL.deletingLastPathComponent().path
        guard actualParentPath == expectedParentPath else {
            throw SFTPQuickLookError.cacheContainmentViolation
        }

        let stagingURL = sessionDir.appendingPathComponent(".ql-staging-\(UUID().uuidString).part", isDirectory: false)
        isDownloadingPreview = true
        defer {
            isDownloadingPreview = false
            try? FileManager.default.removeItem(at: stagingURL)
        }

        try await session.downloadFile(remotePath: item.path, localURL: stagingURL) { _ in }
        try Task.checkCancellation()

        let fm = FileManager.default
        _ = Darwin.chmod(stagingURL.path, 0o600)
        if fm.fileExists(atPath: destinationURL.path) {
            _ = try fm.replaceItemAt(destinationURL, withItemAt: stagingURL)
        } else {
            try fm.moveItem(at: stagingURL, to: destinationURL)
        }
        _ = Darwin.chmod(destinationURL.path, 0o600)

        setPreviewURL(destinationURL, remotePath: item.path, sessionId: sessionId)
        presentPreviewPanel(for: destinationURL)
        return destinationURL
    }

    /// Toggles the Quick Look panel closed if it is currently visible and showing `remotePath` for `sessionId`.
    public func toggleCloseIfShowing(remotePath: String, sessionId: UUID) -> Bool {
        guard customPanelPresenter == nil,
              activeRemotePath == remotePath,
              activeSessionID == sessionId,
              QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared(),
              panel.isVisible else {
            return false
        }
        panel.orderOut(nil)
        return true
    }

    /// Removes the per-session Quick Look cache directory (`<cacheRootURL>/<sessionId>/`) so zero preview files remain.
    public func cleanupSessionCache(sessionId: UUID) {
        let sessionDir = cacheRootURL.appendingPathComponent(sessionId.uuidString, isDirectory: true)
        if activeSessionID == sessionId ||
            (currentPreviewFileURL?.standardizedFileURL.path.hasPrefix(sessionDir.standardizedFileURL.path + "/") == true) {
            clearActivePreviewItem()
        }
        try? FileManager.default.removeItem(at: sessionDir)
    }

    /// Removes all Quick Look temporary preview caches across all sessions.
    public func cleanupAllCaches() {
        clearActivePreviewItem()
        try? FileManager.default.removeItem(at: cacheRootURL)
    }

    // MARK: - Private Helpers

    private func ensureSecureSessionDirectory(sessionId: UUID) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(
            at: cacheRootURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cacheRootURL.path)
        _ = Darwin.chmod(cacheRootURL.path, 0o700)

        let sessionDir = cacheRootURL.appendingPathComponent(sessionId.uuidString, isDirectory: true)
        try fm.createDirectory(
            at: sessionDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sessionDir.path)
        _ = Darwin.chmod(sessionDir.path, 0o700)
        return sessionDir
    }

    private func setPreviewURL(_ url: URL?, remotePath: String?, sessionId: UUID?) {
        currentPreviewFileURL = url
        activeRemotePath = remotePath
        activeSessionID = sessionId
        previewURLBox.withLock { $0 = url }
    }

    private func clearActivePreviewItem() {
        setPreviewURL(nil, remotePath: nil, sessionId: nil)
        guard customPanelPresenter == nil,
              QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared() else {
            return
        }
        if panel.dataSource === self {
            panel.reloadData()
            if panel.isVisible {
                panel.orderOut(nil)
            }
        }
    }

    private func presentPreviewPanel(for url: URL) {
        if let customPanelPresenter {
            customPanelPresenter(url)
            return
        }
        guard let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.currentPreviewItemIndex = 0
        panel.refreshCurrentPreviewItem()
        if !panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    // MARK: - QLPreviewPanelDataSource

    nonisolated public func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        previewURLBox.withLock { $0 == nil ? 0 : 1 }
    }

    nonisolated public func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard index == 0, let url = previewURLBox.withLock({ $0 }) else {
            return nil
        }
        return url as NSURL
    }
}
