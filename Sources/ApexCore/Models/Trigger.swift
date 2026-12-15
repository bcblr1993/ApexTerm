import Foundation

/// Trigger action when a regex pattern matches terminal output
public enum TriggerAction: Codable, Sendable, Equatable, Hashable {
    case highlight(colorHex: String)
    case sendResponse(text: String)
    case notify(title: String)
}

/// A regex rule that monitors terminal stream and acts on matches
public struct Trigger: Identifiable, Codable, Sendable, Equatable, Hashable {
    public static let defaultCooldownSeconds: TimeInterval = 5.0

    public var id: UUID
    public var name: String
    public var regexPattern: String
    public var isCaseSensitive: Bool
    public var action: TriggerAction
    public var isEnabled: Bool
    public var cooldownSeconds: TimeInterval
    public var environmentFilter: EnvironmentTier?
    public var groupFilter: String?

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case regexPattern
        case isCaseSensitive
        case action
        case isEnabled
        case cooldownSeconds
        case environmentFilter
        case groupFilter
    }

    public init(
        id: UUID = UUID(),
        name: String,
        regexPattern: String,
        isCaseSensitive: Bool = false,
        action: TriggerAction,
        isEnabled: Bool = true,
        cooldownSeconds: TimeInterval = Trigger.defaultCooldownSeconds,
        environmentFilter: EnvironmentTier? = nil,
        groupFilter: String? = nil
    ) {
        self.id = id
        self.name = name
        self.regexPattern = regexPattern
        self.isCaseSensitive = isCaseSensitive
        self.action = action
        self.isEnabled = isEnabled
        self.cooldownSeconds = max(0, cooldownSeconds)
        self.environmentFilter = environmentFilter
        let trimmedGroup = groupFilter?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.groupFilter = (trimmedGroup?.isEmpty == true) ? nil : trimmedGroup
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.name = try container.decode(String.self, forKey: .name)
        self.regexPattern = try container.decode(String.self, forKey: .regexPattern)
        self.isCaseSensitive = try container.decodeIfPresent(Bool.self, forKey: .isCaseSensitive) ?? false
        self.action = try container.decode(TriggerAction.self, forKey: .action)
        self.isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        let rawCooldown = try container.decodeIfPresent(TimeInterval.self, forKey: .cooldownSeconds) ?? Self.defaultCooldownSeconds
        self.cooldownSeconds = max(0, rawCooldown)
        let rawTier = try? container.decodeIfPresent(String.self, forKey: .environmentFilter)
        self.environmentFilter = rawTier.flatMap { EnvironmentTier(rawValue: $0) }
        let rawGroup = try container.decodeIfPresent(String.self, forKey: .groupFilter)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.groupFilter = (rawGroup?.isEmpty == true) ? nil : rawGroup
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(regexPattern, forKey: .regexPattern)
        try container.encode(isCaseSensitive, forKey: .isCaseSensitive)
        try container.encode(action, forKey: .action)
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encode(cooldownSeconds, forKey: .cooldownSeconds)
        try container.encodeIfPresent(environmentFilter, forKey: .environmentFilter)
        try container.encodeIfPresent(groupFilter, forKey: .groupFilter)
    }

    /// Returns true if this trigger matches the optional environment tier and folder constraints of `session`.
    public func applies(to session: Session?) -> Bool {
        if let environmentFilter {
            guard session?.environmentTier == environmentFilter else { return false }
        }
        if let groupFilter {
            let normalizedFilter = SessionFolder.normalizedName(groupFilter)
            let rawFolder = SessionFolder.normalizedName(session?.folder ?? "")
            let sessionFolder = rawFolder.isEmpty ? L10n.generalFolder : rawFolder
            guard sessionFolder.caseInsensitiveCompare(normalizedFilter) == .orderedSame else { return false }
        }
        return true
    }

    /// Validates whether `pattern` compiles as a regular expression.
    public static func isValidRegex(_ pattern: String, caseSensitive: Bool = false) -> Bool {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let options: NSRegularExpression.Options = caseSensitive ? [] : [.caseInsensitive]
        return (try? NSRegularExpression(pattern: pattern, options: options)) != nil
    }

    /// Runs this trigger's regex against `sampleText` for live preview in the trigger manager sandbox.
    public func previewMatches(in sampleText: String) -> [(range: NSRange, matchedText: String)] {
        guard !regexPattern.isEmpty, !sampleText.isEmpty else { return [] }
        let options: NSRegularExpression.Options = isCaseSensitive ? [] : [.caseInsensitive]
        guard let regex = try? NSRegularExpression(pattern: regexPattern, options: options) else {
            return []
        }
        let nsText = sampleText as NSString
        let matches = regex.matches(in: sampleText, options: [], range: NSRange(location: 0, length: nsText.length))
        return matches.compactMap { match in
            guard match.range.location != NSNotFound, match.range.length > 0 else { return nil }
            return (match.range, nsText.substring(with: match.range))
        }
    }

    /// Built-in operations preset library importable from the Trigger Manager.
    public static let opsPresets: [Trigger] = [
        Trigger(
            id: UUID(uuidString: "B2000000-0000-4000-8000-000000000001")!,
            name: "OOM / 内存溢出告警",
            regexPattern: "(?i)(out of memory|oom[-_ ]?killer|killed process \\d+|cannot allocate memory)",
            isCaseSensitive: false,
            action: .notify(title: "检测到 OOM 内存溢出"),
            isEnabled: true,
            cooldownSeconds: 10
        ),
        Trigger(
            id: UUID(uuidString: "B2000000-0000-4000-8000-000000000002")!,
            name: "HTTP 5xx 服务端异常",
            regexPattern: "\\b5(?:0[0-9]|1[0-1])\\b|\\bHTTP\\/[0-9.]+\\s+5\\d{2}\\b",
            isCaseSensitive: false,
            action: .highlight(colorHex: "#FF9F0A"),
            isEnabled: true,
            cooldownSeconds: 5
        ),
        Trigger(
            id: UUID(uuidString: "B2000000-0000-4000-8000-000000000003")!,
            name: "Kernel / Go Panic",
            regexPattern: "(?i)(kernel panic|panic:|fatal error:|segmentation fault|SIGSEGV)",
            isCaseSensitive: false,
            action: .highlight(colorHex: "#FF453A"),
            isEnabled: true,
            cooldownSeconds: 5
        ),
        Trigger(
            id: UUID(uuidString: "B2000000-0000-4000-8000-000000000004")!,
            name: "磁盘空间耗尽 (Disk Full)",
            regexPattern: "(?i)(no space left on device|disk quota exceeded|ENOSPC)",
            isCaseSensitive: false,
            action: .notify(title: "磁盘空间不足告警"),
            isEnabled: true,
            cooldownSeconds: 15
        ),
        Trigger(
            id: UUID(uuidString: "B2000000-0000-4000-8000-000000000005")!,
            name: "SSH / 认证失败告警",
            regexPattern: "(?i)(permission denied|authentication failure|failed password|invalid user)",
            isCaseSensitive: false,
            action: .highlight(colorHex: "#FF9F0A"),
            isEnabled: true,
            cooldownSeconds: 5
        )
    ]
}
