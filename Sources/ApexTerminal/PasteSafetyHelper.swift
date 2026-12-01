import Foundation

/// User choice when a paste operation triggers multiline or production safety guardrails.
public enum PasteSafetyAction: Sendable, Equatable {
    case stripTrailingNewlines
    case flattenToSingleLine
    case pasteAsIs
    case cancel
}

/// A matched high-risk command pattern inside clipboard text.
public struct PasteSafetyRiskPattern: Sendable, Equatable {
    public let id: String
    public let label: String

    public init(id: String, label: String) {
        self.id = id
        self.label = label
    }
}

/// Result of analyzing clipboard text for multiline, auto-execute newline, and dangerous command risks.
public struct PasteSafetyAnalysis: Sendable, Equatable {
    public let originalText: String
    public let hasNewlines: Bool
    public let isMultiline: Bool
    public let hasTrailingNewline: Bool
    public let lineCount: Int
    public let matchedDangerPatterns: [PasteSafetyRiskPattern]

    public var hasDangerousCommand: Bool {
        !matchedDangerPatterns.isEmpty
    }

    public init(
        originalText: String,
        hasNewlines: Bool,
        isMultiline: Bool,
        hasTrailingNewline: Bool,
        lineCount: Int,
        matchedDangerPatterns: [PasteSafetyRiskPattern]
    ) {
        self.originalText = originalText
        self.hasNewlines = hasNewlines
        self.isMultiline = isMultiline
        self.hasTrailingNewline = hasTrailingNewline
        self.lineCount = lineCount
        self.matchedDangerPatterns = matchedDangerPatterns
    }

    /// Evaluates whether an interactive paste should present a confirmation prompt under current guard settings.
    public func shouldConfirm(
        multilineGuardEnabled: Bool,
        prodGuardEnabled: Bool,
        isProductionEnvironment: Bool
    ) -> Bool {
        guard !originalText.isEmpty else { return false }
        if isProductionEnvironment && prodGuardEnabled {
            if hasDangerousCommand || hasTrailingNewline || isMultiline {
                return true
            }
        }
        if multilineGuardEnabled && isMultiline {
            return true
        }
        return false
    }
}

/// Pure, testable helper for analyzing and sanitizing terminal clipboard pastes.
public enum PasteSafetyHelper: Sendable {
    private struct CompiledRule: @unchecked Sendable {
        let id: String
        let label: String
        let regex: NSRegularExpression
    }

    private static let dangerRules: [CompiledRule] = {
        let specs: [(id: String, label: String, pattern: String)] = [
            ("rm_rf", "rm -rf", #"(?i)(?:^|[;&|\s(])(?:sudo\s+)?rm\s+(?:-[a-zA-Z]*r[a-zA-Z]*f|-[a-zA-Z]*f[a-zA-Z]*r|--recursive\b[^\n]*--force|--force\b[^\n]*--recursive|-r\s+-f|-f\s+-r)\b"#),
            ("mkfs", "mkfs", #"(?i)(?:^|[;&|\s(])(?:sudo\s+)?mkfs(?:\.[a-z0-9_]+)?\b"#),
            ("dd_if", "dd if=", #"(?i)(?:^|[;&|\s(])(?:sudo\s+)?dd\b[^\n]*\bif="#),
            ("shutdown", "shutdown", #"(?i)(?:^|[;&|\s(])(?:sudo\s+)?shutdown\b"#),
            ("reboot", "reboot", #"(?i)(?:^|[;&|\s(])(?:sudo\s+)?reboot\b"#),
            ("poweroff", "poweroff", #"(?i)(?:^|[;&|\s(])(?:sudo\s+)?poweroff\b"#),
            ("halt_init", "halt/init 0/6", #"(?i)(?:^|[;&|\s(])(?:sudo\s+)?(?:halt|init\s+[06])\b"#),
            ("chmod_777", "chmod -R 777", #"(?i)(?:^|[;&|\s(])(?:sudo\s+)?chmod\s+(?:-R\s+(?:0?777|a\+rwx)|(?:0?777|a\+rwx)\s+-R)\b"#),
            ("iptables_flush", "iptables -F", #"(?i)(?:^|[;&|\s(])(?:sudo\s+)?iptables\b[^\n]*(?:-F|--flush)\b"#),
            ("drop_database", "DROP DATABASE", #"(?i)\bDROP\s+DATABASE\b"#),
            ("drop_table", "DROP TABLE", #"(?i)\bDROP\s+TABLE\b"#),
            ("truncate_table", "TRUNCATE TABLE", #"(?i)\bTRUNCATE\s+TABLE\b"#),
            ("fork_bomb", "fork bomb (:(){ :|:& };:)", #":\s*\(\s*\)\s*\{\s*:\s*\|\s*:\s*&\s*\}\s*;\s*:"#),
            ("pipe_to_shell", "curl/wget | sh", #"(?i)\b(?:curl|wget)\b[^\n|]*\|\s*(?:sudo\s+)?(?:ba)?sh\b"#)
        ]
        return specs.compactMap { spec in
            guard let regex = try? NSRegularExpression(pattern: spec.pattern, options: []) else { return nil }
            return CompiledRule(id: spec.id, label: spec.label, regex: regex)
        }
    }()

    /// Analyzes clipboard text for newlines, trailing auto-execute risk, and dangerous command patterns.
    public static func analyze(_ text: String) -> PasteSafetyAnalysis {
        let hasNewlines = text.contains("\n") || text.contains("\r")
        let hasTrailingNewline = text.hasSuffix("\n") || text.hasSuffix("\r")

        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let bodyWithoutTrailing = strippingTrailingNewlines(normalized)
        let isMultiline = bodyWithoutTrailing.contains("\n")

        let rawLines = bodyWithoutTrailing.split(separator: "\n", omittingEmptySubsequences: false)
        let lineCount = text.isEmpty ? 0 : max(1, rawLines.count)

        let nsRange = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        var matched: [PasteSafetyRiskPattern] = []
        for rule in dangerRules {
            if rule.regex.firstMatch(in: normalized, options: [], range: nsRange) != nil {
                matched.append(PasteSafetyRiskPattern(id: rule.id, label: rule.label))
            }
        }

        return PasteSafetyAnalysis(
            originalText: text,
            hasNewlines: hasNewlines,
            isMultiline: isMultiline,
            hasTrailingNewline: hasTrailingNewline,
            lineCount: lineCount,
            matchedDangerPatterns: matched
        )
    }

    /// Removes trailing `\r` and `\n` characters to prevent unintended immediate command execution.
    public static func strippingTrailingNewlines(_ text: String) -> String {
        var scalars = text.unicodeScalars
        while let last = scalars.last, last == "\n" || last == "\r" {
            scalars.removeLast()
        }
        return String(scalars)
    }

    /// Flattens multiline text into a single space-separated line with trailing newlines removed.
    public static func flatteningToSingleLine(_ text: String) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let trimmedTrailing = strippingTrailingNewlines(normalized)
        let lines = trimmedTrailing
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { segment -> String in
                var s = String(segment).trimmingCharacters(in: .whitespaces)
                if s.hasSuffix("\\") && !s.hasSuffix("\\\\") {
                    s.removeLast()
                    s = s.trimmingCharacters(in: .whitespaces)
                }
                return s
            }
            .filter { !$0.isEmpty }
        return lines.joined(separator: " ")
    }
}
