import Foundation

/// Validation errors produced when parsing incoming `ssh://` or `aetherterm://` URLs.
public enum IncomingURLError: LocalizedError, Equatable, Sendable {
    case unsupportedScheme(String)
    case unsafeCharactersDetected
    case dangerousOptionInjection(String)
    case embeddedCredentialsNotAllowed
    case invalidDestination
    case invalidPort
    case missingHost

    public var errorDescription: String? {
        switch self {
        case .unsupportedScheme(let scheme):
            return "不支持的 URL 协议：\(scheme)"
        case .unsafeCharactersDetected:
            return "URL 包含控制字符或非法 Shell 元字符，已安全拦截"
        case .dangerousOptionInjection(let option):
            return "检测到不安全的 SSH 选项注入 (\(option))，已安全拦截"
        case .embeddedCredentialsNotAllowed:
            return "出于安全合规要求，禁止在 URL 中明文携带密码"
        case .invalidDestination:
            return "连接目标格式无效"
        case .invalidPort:
            return "端口号必须在 1–65535 之间"
        case .missingHost:
            return "URL 缺少有效的主机名或会话标识"
        }
    }
}

/// Sanitized connection intent decoded from an incoming `ssh://` or `aetherterm://` URL.
public struct IncomingURLConnectRequest: Equatable, Sendable {
    public let sourceURL: URL
    public let scheme: String
    public let sessionId: UUID?
    public let username: String?
    public let host: String?
    public let port: Int
    public let displayName: String?

    public init(
        sourceURL: URL,
        scheme: String,
        sessionId: UUID? = nil,
        username: String? = nil,
        host: String? = nil,
        port: Int = 22,
        displayName: String? = nil
    ) {
        self.sourceURL = sourceURL
        self.scheme = scheme
        self.sessionId = sessionId
        self.username = username
        self.host = host
        self.port = port
        self.displayName = displayName
    }

    /// Resolves to an existing saved session when matching ID or host/port/username, or creates an ephemeral agent session.
    public func resolveSession(from sessions: [Session]) -> Session? {
        if let sessionId,
           let matchedById = sessions.first(where: { !$0.isLocal && $0.id == sessionId }) {
            return matchedById
        }
        guard let host, !host.isEmpty else {
            return nil
        }
        if let matchedSaved = sessions.first(where: { session in
            guard !session.isLocal else { return false }
            let sameHost = session.host.caseInsensitiveCompare(host) == .orderedSame
            let samePort = session.port == port
            let sameUser = username.map { session.username.caseInsensitiveCompare($0) == .orderedSame } ?? true
            return sameHost && samePort && sameUser
        }) {
            return matchedSaved
        }

        let fallbackUser = ProcessInfo.processInfo.userName
        let resolvedUser = (username?.isEmpty == false ? username! : nil)
            ?? (fallbackUser.isEmpty ? "root" : fallbackUser)
        let resolvedName: String
        if let displayName, !displayName.isEmpty {
            resolvedName = displayName
        } else if port == 22 {
            resolvedName = "\(resolvedUser)@\(host)"
        } else {
            resolvedName = "\(resolvedUser)@\(host):\(port)"
        }
        return Session(
            name: resolvedName,
            host: host,
            port: port,
            username: resolvedUser,
            authMethod: .agent
        )
    }
}

/// Validates and routes incoming `ssh://` and `aetherterm://` URL requests,
/// deferring dispatch while `AppLockManager` is locked.
@MainActor
public final class IncomingURLRouter: ObservableObject {
    public static let shared = IncomingURLRouter()

    public static let connectSessionNotification = Notification.Name("ApexTermIncomingURLConnectSession")
    public static let connectRequestNotification = Notification.Name("ApexTermIncomingURLConnectRequest")
    public static let rejectedURLNotification = Notification.Name("ApexTermIncomingURLRejected")

    @Published public private(set) var pendingRequests: [IncomingURLConnectRequest] = []
    @Published public private(set) var lastRejectedReason: String?

    private let isLockedProvider: @MainActor () -> Bool
    private let notificationCenter: NotificationCenter

    public init(
        isLockedProvider: (@MainActor () -> Bool)? = nil,
        notificationCenter: NotificationCenter = .default
    ) {
        self.isLockedProvider = isLockedProvider ?? { AppLockManager.shared.isLocked }
        self.notificationCenter = notificationCenter
    }

    public nonisolated static func isSupportedURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "ssh" || scheme == "aetherterm"
    }

    /// Parses and strictly validates an incoming `ssh://` or `aetherterm://` URL.
    public nonisolated static func parse(_ url: URL) -> Result<IncomingURLConnectRequest, IncomingURLError> {
        let rawString = url.absoluteString
        guard !containsUnsafeRawURLCharacters(rawString) else {
            return .failure(.unsafeCharactersDetected)
        }
        if let decodedString = rawString.removingPercentEncoding, containsUnsafeRawURLCharacters(decodedString) {
            return .failure(.unsafeCharactersDetected)
        }

        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased() else {
            return .failure(.unsupportedScheme(url.scheme ?? ""))
        }

        guard scheme == "ssh" || scheme == "aetherterm" else {
            return .failure(.unsupportedScheme(scheme))
        }

        if components.password != nil {
            return .failure(.embeddedCredentialsNotAllowed)
        }

        if let fragment = components.fragment, !fragment.isEmpty {
            if let injection = detectDangerousOption(in: fragment) {
                return .failure(.dangerousOptionInjection(injection))
            }
            if containsUnsafeCharacters(fragment) {
                return .failure(.unsafeCharactersDetected)
            }
        }

        switch scheme {
        case "ssh":
            return parseSSHURL(url: url, components: components)
        case "aetherterm":
            return parseAetherTermURL(url: url, components: components)
        default:
            return .failure(.unsupportedScheme(scheme))
        }
    }

    @discardableResult
    public func handle(url: URL, sessionStore: SessionStore = .shared) -> Bool {
        switch Self.parse(url) {
        case .success(let request):
            lastRejectedReason = nil
            if isLockedProvider() {
                pendingRequests.append(request)
            } else {
                dispatch(request, sessionStore: sessionStore)
            }
            return true
        case .failure(let error):
            let reason = error.localizedDescription
            lastRejectedReason = reason
            notificationCenter.post(
                name: Self.rejectedURLNotification,
                object: reason,
                userInfo: ["url": url.absoluteString, "reason": reason]
            )
            return false
        }
    }

    /// Dispatches any URL connections queued while the app was locked.
    public func flushPendingIfUnlocked(sessionStore: SessionStore = .shared) {
        guard !isLockedProvider(), !pendingRequests.isEmpty else { return }
        let queued = pendingRequests
        pendingRequests.removeAll()
        for request in queued {
            dispatch(request, sessionStore: sessionStore)
        }
    }

    public func clearPending() {
        pendingRequests.removeAll()
    }

    private func dispatch(_ request: IncomingURLConnectRequest, sessionStore: SessionStore) {
        let resolvedSession = request.resolveSession(from: sessionStore.sessions)
        var info: [AnyHashable: Any] = ["request": request]
        if let resolvedSession {
            info["session"] = resolvedSession
        }
        notificationCenter.post(name: Self.connectRequestNotification, object: request, userInfo: info)
        if let resolvedSession {
            notificationCenter.post(name: Self.connectSessionNotification, object: resolvedSession, userInfo: info)
        }
    }

    // MARK: - Scheme Parsers

    private nonisolated static func parseSSHURL(
        url: URL,
        components: URLComponents
    ) -> Result<IncomingURLConnectRequest, IncomingURLError> {
        if let queryItems = components.queryItems, !queryItems.isEmpty {
            for item in queryItems {
                let key = item.name
                let value = item.value ?? ""
                if let injection = detectDangerousOption(in: key) ?? detectDangerousOption(in: value) {
                    return .failure(.dangerousOptionInjection(injection))
                }
                if containsUnsafeCharacters(key) || containsUnsafeCharacters(value) {
                    return .failure(.unsafeCharactersDetected)
                }
                // Disallow arbitrary option query injection on ssh:// URLs
                return .failure(.dangerousOptionInjection(key))
            }
        }

        let path = components.path
        if !path.isEmpty && path != "/" {
            if let injection = detectDangerousOption(in: path) {
                return .failure(.dangerousOptionInjection(injection))
            }
            return .failure(.invalidDestination)
        }

        guard let rawHost = components.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawHost.isEmpty else {
            return .failure(.missingHost)
        }
        let normalizedHost = normalizeHostLiteral(rawHost)
        if let injection = detectDangerousOption(in: normalizedHost) {
            return .failure(.dangerousOptionInjection(injection))
        }
        guard isValidHost(normalizedHost) else {
            return .failure(.invalidDestination)
        }

        var username: String?
        if let rawUser = components.user, !rawUser.isEmpty {
            if let injection = detectDangerousOption(in: rawUser) {
                return .failure(.dangerousOptionInjection(injection))
            }
            guard isValidUsername(rawUser) else {
                return .failure(.invalidDestination)
            }
            username = rawUser
        }

        let port: Int
        if let rawPort = components.port {
            guard (1...65535).contains(rawPort) else {
                return .failure(.invalidPort)
            }
            port = rawPort
        } else {
            port = 22
        }

        return .success(IncomingURLConnectRequest(
            sourceURL: url,
            scheme: "ssh",
            username: username,
            host: normalizedHost,
            port: port
        ))
    }

    private nonisolated static func parseAetherTermURL(
        url: URL,
        components: URLComponents
    ) -> Result<IncomingURLConnectRequest, IncomingURLError> {
        let route = (components.host ?? "").lowercased()
        guard route == "connect" else {
            return .failure(.invalidDestination)
        }

        let items = components.queryItems ?? []
        var params: [String: String] = [:]
        let allowedKeys: Set<String> = ["host", "user", "username", "port", "name", "sessionid", "session", "target"]

        for item in items {
            let key = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let val = (item.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if let injection = detectDangerousOption(in: key) ?? detectDangerousOption(in: val) {
                return .failure(.dangerousOptionInjection(injection))
            }
            if containsUnsafeCharacters(key) || containsUnsafeCharacters(val) {
                return .failure(.unsafeCharactersDetected)
            }
            let lowerKey = key.lowercased()
            guard allowedKeys.contains(lowerKey) else {
                return .failure(.dangerousOptionInjection(key))
            }
            params[lowerKey] = val
        }

        if let targetRaw = params["target"], !targetRaw.isEmpty {
            guard let parsed = SessionStore.parseQuickConnect(targetRaw), parsed.identityPath == nil else {
                if let injection = detectDangerousOption(in: targetRaw) {
                    return .failure(.dangerousOptionInjection(injection))
                }
                return .failure(.invalidDestination)
            }
            return .success(IncomingURLConnectRequest(
                sourceURL: url,
                scheme: "aetherterm",
                username: parsed.username,
                host: parsed.host,
                port: parsed.port,
                displayName: params["name"]?.isEmpty == false ? params["name"] : nil
            ))
        }

        let rawSessionId = params["sessionid"] ?? params["session"]
        let sessionId = rawSessionId.flatMap { UUID(uuidString: $0) }
        if rawSessionId != nil && sessionId == nil {
            return .failure(.invalidDestination)
        }

        let host = params["host"].map(normalizeHostLiteral)
        if let host, !host.isEmpty {
            guard isValidHost(host) else {
                return .failure(.invalidDestination)
            }
        } else if sessionId == nil {
            return .failure(.missingHost)
        }

        let rawUsername = params["user"] ?? params["username"]
        let username: String? = (rawUsername?.isEmpty == false) ? rawUsername : nil
        if let username {
            guard isValidUsername(username) else {
                return .failure(.invalidDestination)
            }
        }

        let port: Int
        if let portStr = params["port"], !portStr.isEmpty {
            guard portStr.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let parsedPort = Int(portStr),
                  (1...65535).contains(parsedPort) else {
                return .failure(.invalidPort)
            }
            port = parsedPort
        } else {
            port = 22
        }

        let displayName = params["name"]?.isEmpty == false ? params["name"] : nil

        return .success(IncomingURLConnectRequest(
            sourceURL: url,
            scheme: "aetherterm",
            sessionId: sessionId,
            username: username,
            host: host,
            port: port,
            displayName: displayName
        ))
    }

    // MARK: - Security Validators

    private nonisolated static let dangerousOptionKeywords: [String] = [
        "proxycommand",
        "localcommand",
        "permitlocalcommand",
        "remotecommand",
        "userknownhostsfile",
        "identityagent",
        "pkcs11provider",
        "securitykeyprovider",
        "knownhostscommand"
    ]

    private nonisolated static func containsUnsafeRawURLCharacters(_ value: String) -> Bool {
        let forbidden = CharacterSet(charactersIn: ";|`$<>()!\\*'\"\n\r\0")
        if value.rangeOfCharacter(from: forbidden) != nil {
            return true
        }
        for scalar in value.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                return true
            }
        }
        return false
    }

    private nonisolated static func containsUnsafeCharacters(_ value: String) -> Bool {
        let forbidden = CharacterSet(charactersIn: ";|&`$<>()!\\*?'\"\n\r\0")
        if value.rangeOfCharacter(from: forbidden) != nil {
            return true
        }
        for scalar in value.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                return true
            }
        }
        return false
    }

    private nonisolated static func detectDangerousOption(in value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()

        for keyword in dangerousOptionKeywords where lower.contains(keyword) {
            return keyword
        }
        if lower == "-o" || lower.hasPrefix("-o") || lower.contains(" -o") || lower.contains("=-o") {
            return "-o"
        }
        if trimmed.hasPrefix("-") {
            return trimmed
        }
        return nil
    }

    private nonisolated static func isValidUsername(_ user: String) -> Bool {
        guard !user.isEmpty, user.count <= 128, !user.hasPrefix("-"),
              !user.contains("@"), !user.contains(":"), !user.contains("/"), !user.contains("\\") else {
            return false
        }
        return user.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x2E || v == 0x5F || v == 0x2D
        }
    }

    private nonisolated static func normalizeHostLiteral(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]"), trimmed.count > 2 {
            let inner = String(trimmed.dropFirst().dropLast())
            if inner.contains(":") {
                return inner
            }
        }
        return trimmed
    }

    private nonisolated static func isValidHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.count <= 253, !host.hasPrefix("-"),
              !host.contains("@"), !host.contains("/"), !host.contains("\\") else {
            return false
        }
        return host.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x2E || v == 0x2D || v == 0x5F || v == 0x3A
        }
    }
}
