import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Menu Bar Quick Connect Notifications

public extension Notification.Name {
    static let aetherTermMenuBarConnectSession = Notification.Name("AetherTermMenuBarConnectSession")
    static let aetherTermMenuBarNewLocalTerminal = Notification.Name("AetherTermMenuBarNewLocalTerminal")
}

// MARK: - Local Shell Presets & Startup Directory Policy

/// Selectable local interactive shell presets for macOS PTY terminals.
public enum LocalShellPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case loginShell = "loginShell"
    case zsh = "zsh"
    case bash = "bash"
    case fish = "fish"
    case custom = "custom"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .loginShell:
            return "系统默认登录 Shell"
        case .zsh:
            return "Zsh (/bin/zsh)"
        case .bash:
            return "Bash (/bin/bash)"
        case .fish:
            return "Fish (自动探测)"
        case .custom:
            return "自定义可执行路径"
        }
    }
}

/// Startup working directory policy for newly opened local terminals.
public enum LocalStartupDirectoryPolicy: String, Codable, CaseIterable, Identifiable, Sendable {
    case home = "home"
    case custom = "custom"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .home:
            return "用户主目录 (~)"
        case .custom:
            return "自定义目录"
        }
    }
}

/// Result of validating a user-supplied custom shell binary path.
public enum LocalShellPathValidation: Equatable, Sendable {
    case valid(String)
    case empty
    case containsControlCharacters
    case notAbsolutePath
    case containsParentTraversal
    case isDirectory
    case notExecutableOrMissing

    public var isValid: Bool {
        if case .valid = self { return true }
        return false
    }

    public var normalizedPath: String? {
        if case .valid(let path) = self { return path }
        return nil
    }

    public var failureReason: String? {
        switch self {
        case .valid:
            return nil
        case .empty:
            return "未填写自定义 Shell 可执行文件路径"
        case .containsControlCharacters:
            return "路径包含非法控制字符或换行符"
        case .notAbsolutePath:
            return "自定义 Shell 必须为以 / 开头的绝对路径"
        case .containsParentTraversal:
            return "路径不能包含 .. 上级目录跳转段"
        case .isDirectory:
            return "所选路径为目录而非可执行程序"
        case .notExecutableOrMissing:
            return "文件不存在或缺少可执行权限 (+x)"
        }
    }
}

/// Resolved local shell binary with fallback diagnostics.
public struct ResolvedLocalShell: Equatable, Sendable {
    public let executablePath: String
    public let didFallback: Bool
    public let fallbackReason: String?

    public init(executablePath: String, didFallback: Bool, fallbackReason: String? = nil) {
        self.executablePath = executablePath
        self.didFallback = didFallback
        self.fallbackReason = fallbackReason
    }
}

/// Resolved local working directory with `$HOME` fallback diagnostics.
public struct ResolvedLocalWorkingDirectory: Equatable, Sendable {
    public let path: String
    public let didFallback: Bool
    public let fallbackReason: String?

    public init(path: String, didFallback: Bool, fallbackReason: String? = nil) {
        self.path = path
        self.didFallback = didFallback
        self.fallbackReason = fallbackReason
    }
}

/// Complete local terminal shell and startup working directory configuration profile.
public struct LocalShellProfile: Codable, Equatable, Sendable {
    public static let fishCandidatePaths: [String] = [
        "/opt/homebrew/bin/fish",
        "/usr/local/bin/fish",
        "/usr/bin/fish"
    ]

    public var preset: LocalShellPreset
    public var customShellPath: String
    public var startupDirectoryPolicy: LocalStartupDirectoryPolicy
    public var customStartupDirectory: String

    public init(
        preset: LocalShellPreset = .loginShell,
        customShellPath: String = "",
        startupDirectoryPolicy: LocalStartupDirectoryPolicy = .home,
        customStartupDirectory: String = ""
    ) {
        self.preset = preset
        self.customShellPath = customShellPath
        self.startupDirectoryPolicy = startupDirectoryPolicy
        self.customStartupDirectory = customStartupDirectory
    }

    // MARK: - Strict Security Validation

    private static func containsControlOrNewline(_ raw: String) -> Bool {
        for scalar in raw.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                return true
            }
        }
        return false
    }

    private static func trimASCIISpaces(_ raw: String) -> String {
        var start = raw.startIndex
        var end = raw.endIndex
        while start < end && raw[start] == " " {
            start = raw.index(after: start)
        }
        while end > start && raw[raw.index(before: end)] == " " {
            end = raw.index(before: end)
        }
        return String(raw[start..<end])
    }

    public static func defaultIsDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    public static func defaultIsExecutableFile(_ path: String) -> Bool {
        FileManager.default.isExecutableFile(atPath: path)
    }

    /// Validates a custom shell executable path against control/newline injection, relative paths,
    /// parent traversal (`..`), directory targets, and missing executable bits.
    public static func validateCustomShellPath(
        _ rawPath: String,
        isExecutableFile: (String) -> Bool = LocalShellProfile.defaultIsExecutableFile,
        isDirectory: (String) -> Bool = LocalShellProfile.defaultIsDirectory
    ) -> LocalShellPathValidation {
        if containsControlOrNewline(rawPath) {
            return .containsControlCharacters
        }
        let trimmed = trimASCIISpaces(rawPath)
        guard !trimmed.isEmpty else {
            return .empty
        }
        guard trimmed.hasPrefix("/") else {
            return .notAbsolutePath
        }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: true)
        if components.contains("..") || components.contains(".") {
            return .containsParentTraversal
        }
        let normalized = "/" + components.joined(separator: "/")
        if isDirectory(normalized) {
            return .isDirectory
        }
        guard isExecutableFile(normalized) else {
            return .notExecutableOrMissing
        }
        return .valid(normalized)
    }

    private static func currentPasswdShell() -> String? {
        #if canImport(Darwin)
        if let pw = getpwuid(getuid()), let shellPtr = pw.pointee.pw_shell {
            return String(cString: shellPtr)
        }
        #endif
        return nil
    }

    /// Resolves the user's system default login shell with strict executable validation.
    public static func resolveSystemLoginShell(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        pwShell: String? = nil,
        isExecutableFile: (String) -> Bool = LocalShellProfile.defaultIsExecutableFile,
        isDirectory: (String) -> Bool = LocalShellProfile.defaultIsDirectory
    ) -> String {
        if let envShell = environment["SHELL"],
           case .valid(let validEnvShell) = validateCustomShellPath(
               envShell,
               isExecutableFile: isExecutableFile,
               isDirectory: isDirectory
           ) {
            return validEnvShell
        }

        let resolvedPwShell = pwShell ?? currentPasswdShell()
        if let candidatePw = resolvedPwShell,
           case .valid(let validPwShell) = validateCustomShellPath(
               candidatePw,
               isExecutableFile: isExecutableFile,
               isDirectory: isDirectory
           ) {
            return validPwShell
        }

        for fallback in ["/bin/zsh", "/bin/bash", "/bin/sh"] {
            if !isDirectory(fallback) && isExecutableFile(fallback) {
                return fallback
            }
        }
        return "/bin/sh"
    }

    /// Resolves the effective shell executable for this profile, guaranteeing a safe automatic
    /// fallback to the system login shell whenever a preset or custom binary is missing/invalid.
    public func resolveShell(
        loginShell: String? = nil,
        isExecutableFile: (String) -> Bool = LocalShellProfile.defaultIsExecutableFile,
        isDirectory: (String) -> Bool = LocalShellProfile.defaultIsDirectory
    ) -> ResolvedLocalShell {
        let fallbackShell = loginShell ?? Self.resolveSystemLoginShell(
            isExecutableFile: isExecutableFile,
            isDirectory: isDirectory
        )

        switch preset {
        case .loginShell:
            return ResolvedLocalShell(executablePath: fallbackShell, didFallback: false)

        case .zsh:
            let path = "/bin/zsh"
            if !isDirectory(path) && isExecutableFile(path) {
                return ResolvedLocalShell(executablePath: path, didFallback: false)
            }
            return ResolvedLocalShell(
                executablePath: fallbackShell,
                didFallback: true,
                fallbackReason: "未找到 /bin/zsh，已自动回退至系统登录 Shell"
            )

        case .bash:
            let path = "/bin/bash"
            if !isDirectory(path) && isExecutableFile(path) {
                return ResolvedLocalShell(executablePath: path, didFallback: false)
            }
            return ResolvedLocalShell(
                executablePath: fallbackShell,
                didFallback: true,
                fallbackReason: "未找到 /bin/bash，已自动回退至系统登录 Shell"
            )

        case .fish:
            for candidate in Self.fishCandidatePaths {
                if !isDirectory(candidate) && isExecutableFile(candidate) {
                    return ResolvedLocalShell(executablePath: candidate, didFallback: false)
                }
            }
            return ResolvedLocalShell(
                executablePath: fallbackShell,
                didFallback: true,
                fallbackReason: "未检测到 Fish 可执行文件，已自动回退至系统登录 Shell"
            )

        case .custom:
            let validation = Self.validateCustomShellPath(
                customShellPath,
                isExecutableFile: isExecutableFile,
                isDirectory: isDirectory
            )
            if case .valid(let validPath) = validation {
                return ResolvedLocalShell(executablePath: validPath, didFallback: false)
            }
            return ResolvedLocalShell(
                executablePath: fallbackShell,
                didFallback: true,
                fallbackReason: validation.failureReason ?? "自定义 Shell 不可用，已自动回退至系统登录 Shell"
            )
        }
    }

    // MARK: - Working Directory Validation & Resolution

    private static func expandDirectoryCandidate(_ raw: String, homeDirectory: String) -> String? {
        guard !containsControlOrNewline(raw) else { return nil }
        let trimmed = trimASCIISpaces(raw)
        guard !trimmed.isEmpty else { return nil }

        let cleanHome = homeDirectory.hasSuffix("/") && homeDirectory.count > 1
            ? String(homeDirectory.dropLast())
            : homeDirectory

        let expanded: String
        if trimmed == "~" {
            expanded = cleanHome
        } else if trimmed.hasPrefix("~/") {
            expanded = cleanHome + "/" + String(trimmed.dropFirst(2))
        } else if trimmed.hasPrefix("/") {
            expanded = trimmed
        } else {
            return nil
        }

        let components = expanded.split(separator: "/", omittingEmptySubsequences: true)
        if components.contains("..") {
            return nil
        }
        return "/" + components.joined(separator: "/")
    }

    /// Resolves the startup working directory for a local terminal session, honoring per-session
    /// overrides when valid and safely falling back to `$HOME` if a custom path is missing or invalid.
    public func resolveWorkingDirectory(
        sessionOverride: String? = nil,
        homeDirectory: String = NSHomeDirectory(),
        isDirectory: (String) -> Bool = LocalShellProfile.defaultIsDirectory
    ) -> ResolvedLocalWorkingDirectory {
        let safeHome: String = {
            if let normalizedHome = Self.expandDirectoryCandidate(homeDirectory, homeDirectory: homeDirectory),
               isDirectory(normalizedHome) {
                return normalizedHome
            }
            return isDirectory(homeDirectory) ? homeDirectory : "/"
        }()

        if let rawOverride = sessionOverride,
           !Self.trimASCIISpaces(rawOverride).isEmpty,
           let expandedOverride = Self.expandDirectoryCandidate(rawOverride, homeDirectory: safeHome),
           isDirectory(expandedOverride) {
            return ResolvedLocalWorkingDirectory(path: expandedOverride, didFallback: false)
        }

        switch startupDirectoryPolicy {
        case .home:
            return ResolvedLocalWorkingDirectory(path: safeHome, didFallback: false)

        case .custom:
            guard let candidate = Self.expandDirectoryCandidate(customStartupDirectory, homeDirectory: safeHome) else {
                return ResolvedLocalWorkingDirectory(
                    path: safeHome,
                    didFallback: true,
                    fallbackReason: "自定义启动目录格式无效，已自动回退至主目录"
                )
            }
            if isDirectory(candidate) {
                return ResolvedLocalWorkingDirectory(path: candidate, didFallback: false)
            }
            return ResolvedLocalWorkingDirectory(
                path: safeHome,
                didFallback: true,
                fallbackReason: "自定义启动目录不存在，已自动回退至主目录"
            )
        }
    }
}

// MARK: - Menu Bar Quick Connect Pure Domain Model & Single-Consumption Dispatcher

/// Action enqueued when the user triggers a connection or local shell from the macOS Menu Bar Extra.
public enum MenuBarQuickConnectRequest: Equatable, Sendable {
    case connectSession(Session)
    case newLocalTerminal
}

/// Coordinates menu-bar quick-connect actions across live and newly opened workspace windows
/// so every click opens strictly one tab even when all windows were previously closed.
@MainActor
public final class MenuBarQuickConnectDispatcher {
    public static let shared = MenuBarQuickConnectDispatcher()
    public static let requestIDUserInfoKey = "menuBarRequestID"

    private var pendingRequests: [(id: UUID, request: MenuBarQuickConnectRequest)] = []

    public init() {}

    @discardableResult
    public func enqueueConnectSession(_ session: Session) -> UUID {
        let id = UUID()
        pendingRequests.append((id: id, request: .connectSession(session)))
        return id
    }

    @discardableResult
    public func enqueueNewLocalTerminal() -> UUID {
        let id = UUID()
        pendingRequests.append((id: id, request: .newLocalTerminal))
        return id
    }

    public func consumeRequest(id: UUID) -> MenuBarQuickConnectRequest? {
        guard let idx = pendingRequests.firstIndex(where: { $0.id == id }) else {
            return nil
        }
        return pendingRequests.remove(at: idx).request
    }

    public func consumeAllPendingRequests() -> [MenuBarQuickConnectRequest] {
        guard !pendingRequests.isEmpty else { return [] }
        let items = pendingRequests.map(\.request)
        pendingRequests.removeAll()
        return items
    }
}

/// Pure, deterministic ranking, search, tunnel ordering, sync summary, and UI-test policy helper
/// backing `MenuBarQuickConnectView`.
public enum MenuBarQuickConnectModel {
    public static let defaultMaxQuickHosts: Int = 8

    /// Determines whether the macOS `MenuBarExtra` status item should be inserted,
    /// automatically suppressing it during `-UITestMode` or automated UI test runs.
    public static func shouldInsertMenuBarExtra(
        menuBarQuickAccessEnabled: Bool,
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard menuBarQuickAccessEnabled else { return false }
        if arguments.contains("-UITestMode") {
            return false
        }
        if environment["APEX_UI_TEST_REOPEN"] == "1"
            || environment["APEX_QA_UI_RUN_ID"] != nil
            || environment["APEX_QA_SCENE"] != nil
            || environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil {
            return false
        }
        return true
    }

    /// Resolves a write-back coming from the system-driven `MenuBarExtra(isInserted:)` binding.
    ///
    /// SwiftUI's `MenuBarExtraController` re-applies `NSStatusItem.isVisible` on every app scene-graph
    /// update, and the resulting KVO notification calls the binding setter with the *current* value.
    /// An unconditional `@Published` write there re-invalidates the scene graph and re-triggers the
    /// update, producing the v1.39.0 launch hang (infinite main-thread loop). This resolver returns
    /// `nil` (do not write) for such echoes and while the status item is force-suppressed by UI-test
    /// policy, and returns the new preference value only for a genuine user change
    /// (e.g. ⌘-dragging the status item out of the menu bar).
    public static func resolvedMenuBarInsertionWrite(
        proposed: Bool,
        menuBarQuickAccessEnabled: Bool,
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool? {
        let effective = shouldInsertMenuBarExtra(
            menuBarQuickAccessEnabled: menuBarQuickAccessEnabled,
            arguments: arguments,
            environment: environment
        )
        // Suppressed by UI-test policy: never persist the forced state into the user's preference.
        guard effective == menuBarQuickAccessEnabled else { return nil }
        // KVO echo of the unchanged insertion state: no-op, no publish.
        guard proposed != menuBarQuickAccessEnabled else { return nil }
        return proposed
    }

    /// Applies `resolvedMenuBarInsertionWrite` and invokes `write` only for genuine changes.
    /// Returns `true` when a write was performed.
    @discardableResult
    public static func applyMenuBarInsertionWrite(
        proposed: Bool,
        menuBarQuickAccessEnabled: Bool,
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        write: (Bool) -> Void
    ) -> Bool {
        guard let value = resolvedMenuBarInsertionWrite(
            proposed: proposed,
            menuBarQuickAccessEnabled: menuBarQuickAccessEnabled,
            arguments: arguments,
            environment: environment
        ) else { return false }
        write(value)
        return true
    }

    /// Filters and ranks remote SSH hosts for the Menu Bar Quick Connect popover:
    /// Pinned (`isPinned`) hosts first, followed by most recently connected hosts and hosts in top folders,
    /// capped at `maxCount` (default 8) with instant case-insensitive search filtering.
    public static func rankedQuickSessions(
        from sessions: [Session],
        searchQuery: String = "",
        maxCount: Int = MenuBarQuickConnectModel.defaultMaxQuickHosts
    ) -> [Session] {
        guard maxCount > 0 else { return [] }
        var seenIDs: Set<UUID> = []
        let remoteSessions = sessions.filter { !$0.isLocal && seenIDs.insert($0.id).inserted }
        guard !remoteSessions.isEmpty else { return [] }

        var folderCounts: [String: Int] = [:]
        for session in remoteSessions {
            if let folder = session.folder?.trimmingCharacters(in: .whitespacesAndNewlines), !folder.isEmpty {
                folderCounts[folder, default: 0] += 1
            }
        }

        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered: [Session]
        if query.isEmpty {
            filtered = remoteSessions
        } else {
            filtered = remoteSessions.filter { matchesSearch($0, loweredQuery: query) }
        }

        let sorted = filtered.sorted { lhs, rhs in
            if !query.isEmpty {
                let lScore = searchMatchRank(lhs, loweredQuery: query)
                let rScore = searchMatchRank(rhs, loweredQuery: query)
                if lScore != rScore {
                    return lScore > rScore
                }
            }

            if lhs.isPinned != rhs.isPinned {
                return lhs.isPinned && !rhs.isPinned
            }

            switch (lhs.lastConnectedAt, rhs.lastConnectedAt) {
            case let (lDate?, rDate?) where lDate != rDate:
                return lDate > rDate
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                break
            }

            let lFolder = lhs.folder?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rFolder = rhs.folder?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let lFolderPop = lFolder.isEmpty ? 0 : (folderCounts[lFolder] ?? 0)
            let rFolderPop = rFolder.isEmpty ? 0 : (folderCounts[rFolder] ?? 0)
            if lFolderPop != rFolderPop {
                return lFolderPop > rFolderPop
            }

            let lTouched = lhs.updatedAt ?? lhs.createdAt
            let rTouched = rhs.updatedAt ?? rhs.createdAt
            if lTouched != rTouched {
                return lTouched > rTouched
            }

            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        return Array(sorted.prefix(maxCount))
    }

    /// Splits ranked quick hosts into Pinned and Recent sections while preserving total `maxCount`.
    public static func categorizedQuickSessions(
        from sessions: [Session],
        searchQuery: String = "",
        maxCount: Int = MenuBarQuickConnectModel.defaultMaxQuickHosts
    ) -> (pinned: [Session], recent: [Session]) {
        let ranked = rankedQuickSessions(from: sessions, searchQuery: searchQuery, maxCount: maxCount)
        let pinned = ranked.filter(\.isPinned)
        let recent = ranked.filter { !$0.isPinned }
        return (pinned: pinned, recent: recent)
    }

    private static func matchesSearch(_ session: Session, loweredQuery: String) -> Bool {
        if session.name.lowercased().contains(loweredQuery) { return true }
        if session.host.lowercased().contains(loweredQuery) { return true }
        if session.username.lowercased().contains(loweredQuery) { return true }
        if "\(session.username)@\(session.host)".lowercased().contains(loweredQuery) { return true }
        if "\(session.host):\(session.port)".lowercased().contains(loweredQuery) { return true }
        if String(session.port).contains(loweredQuery) { return true }
        if let folder = session.folder, folder.lowercased().contains(loweredQuery) { return true }
        if let tier = session.environmentTier,
           tier.badgeText.lowercased().contains(loweredQuery) || tier.displayName.lowercased().contains(loweredQuery) {
            return true
        }
        if session.tags.contains(where: { $0.lowercased().contains(loweredQuery) }) { return true }
        return false
    }

    private static func searchMatchRank(_ session: Session, loweredQuery: String) -> Int {
        let lowerName = session.name.lowercased()
        let lowerHost = session.host.lowercased()
        let userHost = "\(session.username)@\(session.host)".lowercased()
        if lowerName == loweredQuery || lowerHost == loweredQuery || userHost == loweredQuery {
            return 4
        }
        if lowerName.hasPrefix(loweredQuery) || lowerHost.hasPrefix(loweredQuery) || userHost.hasPrefix(loweredQuery) {
            return 3
        }
        if lowerName.contains(loweredQuery) || lowerHost.contains(loweredQuery) {
            return 2
        }
        return 1
    }

    // MARK: - SSH Tunnels & Sync Status Helpers

    public static func orderedTunnels(
        _ tunnels: [SSHTunnel],
        states: [UUID: SSHTunnelState]
    ) -> [SSHTunnel] {
        tunnels.sorted { lhs, rhs in
            let lRank = tunnelStateRank(states[lhs.id] ?? .stopped)
            let rRank = tunnelStateRank(states[rhs.id] ?? .stopped)
            if lRank != rRank {
                return lRank > rRank
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    public static func activeTunnelCount(
        _ tunnels: [SSHTunnel],
        states: [UUID: SSHTunnelState]
    ) -> Int {
        tunnels.filter { (states[$0.id] ?? .stopped).isRunning }.count
    }

    private static func tunnelStateRank(_ state: SSHTunnelState) -> Int {
        switch state {
        case .active: return 3
        case .starting: return 2
        case .failed: return 1
        case .stopped: return 0
        }
    }

    public static func syncStatusSummary(
        sourceName: String,
        status: iCloudSyncStatus,
        lastSyncSummary: String?,
        hasConflict: Bool
    ) -> (text: String, isSyncing: Bool, isErrorOrWarning: Bool) {
        if case .syncing = status {
            return ("\(sourceName) · 正在同步中…", true, false)
        }
        if hasConflict {
            return ("\(sourceName) · 检测到同步冲突", false, true)
        }
        switch status {
        case .syncing:
            return ("\(sourceName) · 正在同步中…", true, false)
        case .error(let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = trimmed.isEmpty ? "同步失败" : trimmed
            return ("\(sourceName) · \(detail)", false, true)
        case .unavailable(let reason):
            let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = trimmed.isEmpty ? "未就绪" : trimmed
            return ("\(sourceName) · \(detail)", false, true)
        case .idle:
            if let summary = lastSyncSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                return ("\(sourceName) · \(summary)", false, false)
            }
            return ("\(sourceName) · 就绪", false, false)
        case .success(_, let count):
            if let summary = lastSyncSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                return ("\(sourceName) · \(summary)", false, false)
            }
            return ("\(sourceName) · 已同步 \(count) 项", false, false)
        }
    }
}
