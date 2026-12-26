import Foundation
import Combine

public extension Notification.Name {
    static let aetherTermJumpPreviousPrompt = Notification.Name("aetherTermJumpPreviousPrompt")
    static let aetherTermJumpNextPrompt = Notification.Name("aetherTermJumpNextPrompt")
}

/// Direction for `⌘↑` / `⌘↓` OSC 133 Prompt Mark navigation.
public enum PromptJumpDirection: String, Sendable, Equatable {
    case previous
    case next

    public var notificationName: Notification.Name {
        switch self {
        case .previous: return .aetherTermJumpPreviousPrompt
        case .next: return .aetherTermJumpNextPrompt
        }
    }
}

/// Key-window and app-lock guarded dispatcher for `⌘↑` / `⌘↓` prompt mark jumping.
public enum PromptJumpDispatcher {
    @discardableResult
    public static func postIfEligible(
        direction: PromptJumpDirection,
        isLocked: Bool,
        isWorkspaceWindow: Bool,
        hasEligibleKeyWindow: Bool,
        userInfo: [AnyHashable: Any]? = nil,
        notificationCenter: NotificationCenter = .default
    ) -> Bool {
        guard !isLocked, isWorkspaceWindow, hasEligibleKeyWindow else {
            return false
        }
        notificationCenter.post(
            name: direction.notificationName,
            object: nil,
            userInfo: userInfo
        )
        return true
    }
}

/// Filter presets for OSC 133 command execution blocks in Command Palette `!` history mode.
public enum CommandBlockStatusFilter: String, Codable, CaseIterable, Identifiable, Sendable {
    case all = "all"
    case failedOnly = "failedOnly"
    case bookmarked = "bookmarked"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .all: return "全部"
        case .failedOnly: return "仅失败"
        case .bookmarked: return "已收藏"
        }
    }

    public var iconName: String {
        switch self {
        case .all: return "tray.full"
        case .failedOnly: return "xmark.circle"
        case .bookmarked: return "star.fill"
        }
    }
}

/// Protocol abstracting an OSC 133 command execution record so `ApexCore` can filter,
/// bookmark, and format Markdown incident reports without cyclic module dependencies.
public protocol CommandBlockInspectable: Identifiable, Sendable where ID == UUID {
    var id: UUID { get }
    var commandText: String? { get }
    var workingDirectory: String? { get }
    var startedAt: Date { get }
    var finishedAt: Date? { get }
    var durationMs: Int? { get }
    var exitCode: Int? { get }
}

public extension CommandBlockInspectable {
    var isSuccess: Bool {
        exitCode == 0
    }

    var isFailed: Bool {
        guard let code = exitCode else { return false }
        return code != 0
    }

    var formattedDuration: String {
        guard let ms = durationMs else { return "运行中" }
        if ms < 1000 {
            return "\(ms)ms"
        } else if ms < 60_000 {
            return String(format: "%.2fs", Double(ms) / 1000.0)
        } else {
            let mins = ms / 60_000
            let secs = (ms % 60_000) / 1000
            return "\(mins)m \(secs)s"
        }
    }
}

/// Pure value-type OSC 133 command block snapshot conforming to `CommandBlockInspectable`.
public struct CommandBlockSnapshot: CommandBlockInspectable, Codable, Equatable, Sendable {
    public let id: UUID
    public var commandText: String?
    public var workingDirectory: String?
    public var startedAt: Date
    public var finishedAt: Date?
    public var durationMs: Int?
    public var exitCode: Int?

    public init(
        id: UUID = UUID(),
        commandText: String? = nil,
        workingDirectory: String? = nil,
        startedAt: Date = Date(),
        finishedAt: Date? = nil,
        durationMs: Int? = nil,
        exitCode: Int? = nil
    ) {
        self.id = id
        self.commandText = commandText
        self.workingDirectory = workingDirectory
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.durationMs = durationMs
        self.exitCode = exitCode
    }
}

/// Pure, fast filter, bookmark state model, and 1-click Incident Markdown exporter
/// for OSC 133 command execution blocks.
public struct CommandBlockInspectorModel: Sendable, Equatable {
    public static let starredCommandsDefaultsKey = "commandBlocks.starredCommands"
    public static let maxPersistedStarredCommands = 200
    private static let globalScopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000038")!

    private static let ansiEscapeRegex = try? NSRegularExpression(
        pattern: "(?:\\x1B\\[|\\u009B)[0-?]*[ -/]*[@-~]|(?:\\x1B\\]|\\u009D).*?(?:\\x07|\\x1B\\\\|\\u009C)|\\x1B(?:[()\\*+][0-9A-Za-z]|[78DEHMNOPVWXYZ=<>c~}|])",
        options: []
    )

    public private(set) var bookmarkedRecordIDsByScope: [UUID: Set<UUID>]
    public private(set) var starredCommands: Set<String>

    public init(
        bookmarkedRecordIDsByScope: [UUID: Set<UUID>] = [:],
        starredCommands: Set<String> = []
    ) {
        self.bookmarkedRecordIDsByScope = bookmarkedRecordIDsByScope
        self.starredCommands = Set(starredCommands.compactMap(Self.normalizeCommand))
    }

    public init(defaults: UserDefaults) {
        let persisted = defaults.stringArray(forKey: Self.starredCommandsDefaultsKey) ?? []
        self.bookmarkedRecordIDsByScope = [:]
        self.starredCommands = Set(persisted.compactMap(Self.normalizeCommand))
    }

    public static func normalizeCommand(_ rawCommand: String?) -> String? {
        guard let rawCommand else { return nil }
        let stripped = stripANSIAndControls(rawCommand, preserveNewlines: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? nil : stripped
    }

    public func bookmarkedRecordIDs(for scopeID: UUID? = nil) -> Set<UUID> {
        let key = scopeID ?? Self.globalScopeID
        return bookmarkedRecordIDsByScope[key] ?? []
    }

    public func isBookmarked<Record: CommandBlockInspectable>(
        _ record: Record,
        scopeID: UUID? = nil
    ) -> Bool {
        let key = scopeID ?? Self.globalScopeID
        if bookmarkedRecordIDsByScope[key]?.contains(record.id) == true {
            return true
        }
        if let normalized = Self.normalizeCommand(record.commandText),
           starredCommands.contains(normalized) {
            return true
        }
        return false
    }

    /// Toggles bookmark state for a command record, returning `true` when the record is now bookmarked.
    @discardableResult
    public mutating func toggleBookmark<Record: CommandBlockInspectable>(
        for record: Record,
        scopeID: UUID? = nil,
        persistCommand: Bool = false,
        defaults: UserDefaults? = nil
    ) -> Bool {
        let key = scopeID ?? Self.globalScopeID
        let currentlyBookmarked = isBookmarked(record, scopeID: scopeID)
        let normalizedCmd = Self.normalizeCommand(record.commandText)

        if currentlyBookmarked {
            bookmarkedRecordIDsByScope[key]?.remove(record.id)
            if bookmarkedRecordIDsByScope[key]?.isEmpty == true {
                bookmarkedRecordIDsByScope.removeValue(forKey: key)
            }
            if let normalizedCmd, starredCommands.contains(normalizedCmd) {
                starredCommands.remove(normalizedCmd)
                if let defaults {
                    persistStarredCommands(to: defaults)
                }
            }
            return false
        } else {
            var set = bookmarkedRecordIDsByScope[key] ?? []
            set.insert(record.id)
            bookmarkedRecordIDsByScope[key] = set

            if persistCommand, let normalizedCmd {
                if starredCommands.count >= Self.maxPersistedStarredCommands,
                   let first = starredCommands.sorted().first {
                    starredCommands.remove(first)
                }
                starredCommands.insert(normalizedCmd)
                if let defaults {
                    persistStarredCommands(to: defaults)
                }
            }
            return true
        }
    }

    public mutating func clearScope(_ scopeID: UUID) {
        bookmarkedRecordIDsByScope.removeValue(forKey: scopeID)
    }

    public func persistStarredCommands(to defaults: UserDefaults) {
        let sorted = Array(starredCommands.sorted().prefix(Self.maxPersistedStarredCommands))
        if sorted.isEmpty {
            defaults.removeObject(forKey: Self.starredCommandsDefaultsKey)
        } else {
            defaults.set(sorted, forKey: Self.starredCommandsDefaultsKey)
        }
    }

    /// Filters OSC 133 command execution records by status pill and multi-token keyword search.
    public func filter<Record: CommandBlockInspectable>(
        _ records: [Record],
        statusFilter: CommandBlockStatusFilter = .all,
        query: String = "",
        scopeID: UUID? = nil,
        outputPreviewProvider: ((Record) -> String?)? = nil,
        maxResults: Int = 50
    ) -> [Record] {
        Self.filter(
            records,
            statusFilter: statusFilter,
            query: query,
            bookmarkedIDs: bookmarkedRecordIDs(for: scopeID),
            starredCommands: starredCommands,
            outputPreviewProvider: outputPreviewProvider,
            maxResults: maxResults
        )
    }

    /// Counts records matching a status filter under the current keyword query (ignoring `maxResults` cap).
    public func count<Record: CommandBlockInspectable>(
        _ records: [Record],
        statusFilter: CommandBlockStatusFilter,
        query: String = "",
        scopeID: UUID? = nil,
        outputPreviewProvider: ((Record) -> String?)? = nil
    ) -> Int {
        Self.filter(
            records,
            statusFilter: statusFilter,
            query: query,
            bookmarkedIDs: bookmarkedRecordIDs(for: scopeID),
            starredCommands: starredCommands,
            outputPreviewProvider: outputPreviewProvider,
            maxResults: max(records.count, 1)
        ).count
    }

    public static func filter<Record: CommandBlockInspectable>(
        _ records: [Record],
        statusFilter: CommandBlockStatusFilter = .all,
        query: String = "",
        bookmarkedIDs: Set<UUID> = [],
        starredCommands: Set<String> = [],
        outputPreviewProvider: ((Record) -> String?)? = nil,
        maxResults: Int = 50
    ) -> [Record] {
        guard maxResults > 0, !records.isEmpty else { return [] }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.hasPrefix("!")
            ? String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            : trimmed
        let tokens = stripped
            .split(whereSeparator: \.isWhitespace)
            .map { String($0).lowercased() }
            .filter { !$0.isEmpty }

        var matched: [Record] = []
        matched.reserveCapacity(min(records.count, maxResults))

        for record in records {
            switch statusFilter {
            case .all:
                break
            case .failedOnly:
                guard let code = record.exitCode, code != 0 else { continue }
            case .bookmarked:
                let isIDBookmarked = bookmarkedIDs.contains(record.id)
                let isCommandStarred: Bool = {
                    guard !starredCommands.isEmpty,
                          let norm = normalizeCommand(record.commandText) else {
                        return false
                    }
                    return starredCommands.contains(norm)
                }()
                guard isIDBookmarked || isCommandStarred else { continue }
            }

            if !tokens.isEmpty {
                let cmd = (record.commandText ?? "").lowercased()
                let dir = (record.workingDirectory ?? "").lowercased()
                let statusStr: String
                if let code = record.exitCode {
                    statusStr = code == 0 ? "ok success 0 成功" : "exit \(code) fail failed error 失败"
                } else {
                    statusStr = "running 运行中"
                }
                let baseHaystack = "\(cmd) \(dir) \(statusStr)"
                if !tokens.allSatisfy({ baseHaystack.contains($0) }) {
                    let preview = (outputPreviewProvider?(record) ?? "").lowercased()
                    guard !preview.isEmpty else { continue }
                    let fullHaystack = "\(baseHaystack) \(preview)"
                    guard tokens.allSatisfy({ fullHaystack.contains($0) }) else { continue }
                }
            }

            matched.append(record)
            if matched.count >= maxResults {
                break
            }
        }

        return matched
    }

    // MARK: - 1-Click Incident Markdown Export

    /// Renders a sanitized, fence-safe Incident Markdown snippet (`console` code block + execution metadata)
    /// with optional `SessionLogRedactor` secret scrubbing.
    public static func formatMarkdownReport<Record: CommandBlockInspectable>(
        for record: Record,
        hostLabel: String,
        output: String?,
        redactSecrets: Bool = true,
        maxOutputCharacters: Int = 16_000,
        timeZone: TimeZone = .current
    ) -> String {
        let rawHost = stripANSIAndControls(hostLabel, preserveNewlines: false)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanHost = sanitizeAndOptionallyRedact(
            rawHost.isEmpty ? "本地终端" : rawHost,
            redactSecrets: redactSecrets,
            preserveNewlines: false
        )

        let rawDir = stripANSIAndControls(record.workingDirectory ?? "~", preserveNewlines: false)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDir = sanitizeAndOptionallyRedact(
            rawDir.isEmpty ? "~" : rawDir,
            redactSecrets: redactSecrets,
            preserveNewlines: false
        )

        let rawCmd = stripANSIAndControls(record.commandText ?? "", preserveNewlines: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCmd = sanitizeAndOptionallyRedact(
            rawCmd.isEmpty ? "# (未捕获命令文本)" : rawCmd,
            redactSecrets: redactSecrets,
            preserveNewlines: true
        )

        let cleanOutput: String = {
            guard let output, !output.isEmpty else { return "" }
            var stripped = stripANSIAndControls(output, preserveNewlines: true)
            while stripped.hasSuffix("\n") {
                stripped.removeLast()
            }
            let maybeRedacted = redactSecrets ? SessionLogRedactor.redact(stripped) : stripped
            let cap = max(256, maxOutputCharacters)
            if maybeRedacted.count > cap {
                let prefixText = String(maybeRedacted.prefix(cap))
                return "\(prefixText)\n... [已截断超出 \(cap) 字符的输出]"
            }
            return maybeRedacted
        }()

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        let timestampText = formatter.string(from: record.startedAt)

        let exitStatusText: String = {
            guard let code = record.exitCode else { return "运行中 / 未知" }
            return code == 0 ? "0 (成功)" : "\(code) (失败)"
        }()

        let consoleBody: String
        if cleanOutput.isEmpty {
            consoleBody = "$ \(cleanCmd)"
        } else {
            consoleBody = "$ \(cleanCmd)\n\(cleanOutput)"
        }

        let fence = safeBacktickFence(for: consoleBody)

        return """
        ### 终端命令排障记录
        - **主机**: `\(escapeInlineBackticks(cleanHost))`
        - **目录**: `\(escapeInlineBackticks(cleanDir))`
        - **时间**: `\(timestampText)`
        - **耗时**: `\(record.formattedDuration)`
        - **退出码**: `\(exitStatusText)`

        \(fence)console
        \(consoleBody)
        \(fence)
        """
    }

    private static func sanitizeAndOptionallyRedact(
        _ text: String,
        redactSecrets: Bool,
        preserveNewlines: Bool
    ) -> String {
        let stripped = stripANSIAndControls(text, preserveNewlines: preserveNewlines)
        return redactSecrets ? SessionLogRedactor.redact(stripped) : stripped
    }

    fileprivate static func stripANSIAndControls(_ text: String, preserveNewlines: Bool) -> String {
        guard !text.isEmpty else { return "" }
        let normalizedNewlines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let ansiFree: String
        if let regex = ansiEscapeRegex {
            let nsRange = NSRange(normalizedNewlines.startIndex..., in: normalizedNewlines)
            ansiFree = regex.stringByReplacingMatches(in: normalizedNewlines, options: [], range: nsRange, withTemplate: "")
        } else {
            ansiFree = normalizedNewlines
        }

        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(ansiFree.unicodeScalars.count)
        for scalar in ansiFree.unicodeScalars {
            let v = scalar.value
            if isBidiControlScalar(v) {
                continue
            }
            if v == 0x0A { // \n
                if preserveNewlines {
                    scalars.append(scalar)
                } else {
                    scalars.append(" ")
                }
                continue
            }
            if v == 0x09 { // \t
                scalars.append(preserveNewlines ? scalar : " ")
                continue
            }
            if v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F) {
                continue
            }
            scalars.append(scalar)
        }
        return String(scalars)
    }

    fileprivate static func isBidiControlScalar(_ value: UInt32) -> Bool {
        (value >= 0x202A && value <= 0x202E)
            || (value >= 0x2066 && value <= 0x2069)
            || value == 0x200E
            || value == 0x200F
            || value == 0x061C
    }

    private static func safeBacktickFence(for content: String) -> String {
        var maxRun = 0
        var currentRun = 0
        for ch in content {
            if ch == "`" {
                currentRun += 1
                if currentRun > maxRun { maxRun = currentRun }
            } else {
                currentRun = 0
            }
        }
        return String(repeating: "`", count: max(3, maxRun + 1))
    }

    private static func escapeInlineBackticks(_ text: String) -> String {
        text.replacingOccurrences(of: "`", with: "'")
    }
}

/// Sanitizer and duplicate-suppression resolver for remote `OSC 0 / OSC 2` dynamic window titles.
public enum TerminalDynamicTitleFormatter {
    public static let maxDisplayLength: Int = 160

    /// Strips ANSI escape sequences, C0/C1 control codes, and Unicode Bidi overrides,
    /// collapses internal whitespace, and clamps length safely on Character boundaries.
    public static func sanitize(_ rawTitle: String?) -> String? {
        guard let rawTitle, !rawTitle.isEmpty else { return nil }
        let stripped = CommandBlockInspectorModel.stripANSIAndControls(rawTitle, preserveNewlines: false)
        let collapsed = stripped
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count > maxDisplayLength {
            return String(collapsed.prefix(maxDisplayLength)) + "…"
        }
        return collapsed
    }

    /// Resolves the user-facing dynamic terminal title, hiding it when disabled, empty,
    /// or identical to the session/tab/pane title.
    public static func resolvedDisplayTitle(
        rawDynamicTitle: String?,
        sessionTitle: String,
        customTabTitle: String? = nil,
        paneTitle: String? = nil,
        isEnabled: Bool
    ) -> String? {
        guard isEnabled, let sanitized = sanitize(rawDynamicTitle) else {
            return nil
        }
        let cleanSession = sessionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanSession.isEmpty && sanitized == cleanSession {
            return nil
        }
        if let custom = customTabTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty,
           sanitized == custom {
            return nil
        }
        if let pane = paneTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !pane.isEmpty,
           sanitized == pane {
            return nil
        }
        return sanitized
    }
}

/// Observable MainActor store coordinating per-pane command block bookmarks and persisted starred commands.
@MainActor
public final class CommandBlockBookmarkStore: ObservableObject {
    public static let shared = CommandBlockBookmarkStore(defaults: .standard)

    private let defaults: UserDefaults
    @Published public private(set) var model: CommandBlockInspectorModel

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.model = CommandBlockInspectorModel(defaults: defaults)
    }

    public func isBookmarked<Record: CommandBlockInspectable>(
        _ record: Record,
        scopeID: UUID? = nil
    ) -> Bool {
        model.isBookmarked(record, scopeID: scopeID)
    }

    @discardableResult
    public func toggleBookmark<Record: CommandBlockInspectable>(
        for record: Record,
        scopeID: UUID? = nil,
        persistCommand: Bool = true
    ) -> Bool {
        model.toggleBookmark(
            for: record,
            scopeID: scopeID,
            persistCommand: persistCommand,
            defaults: defaults
        )
    }

    public func clearScope(_ scopeID: UUID) {
        model.clearScope(scopeID)
    }
}
