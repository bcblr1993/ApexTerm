import Foundation

/// Invocation channel governing which OpenSSH CLI flags are valid for the spawned tool.
/// In particular, macOS `/usr/bin/scp` does not accept `-A` (`ForwardAgent`).
public enum SSHInvocationChannel: Sendable, Equatable {
    case interactiveSSH
    case nonInteractiveSSH
    case scp
}

/// Pure, `Sendable` OpenSSH argument builder shared by PTY sessions and port-forwarding tunnels.
public enum SSHArgumentBuilder: Sendable {
    public static let maxJumpHops = 5

    public static func formatHost(_ host: String) -> String {
        host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    }

    public static func formatJumpSpecifier(_ hop: Session) -> String {
        "\(hop.username)@\(formatHost(hop.host)):\(hop.port)"
    }

    /// Resolves ordered jump hops up to `maxJumpHops`, detecting direct self-references and nested cycles.
    public static func resolveJumpChain(
        for session: Session,
        availableSessions: [Session],
        overrideSingleJump: Session? = nil
    ) -> (hops: [Session], hasCycle: Bool) {
        if let overrideSingleJump, session.jumpServerChain.count <= 1 {
            if overrideSingleJump.id == session.id {
                return ([], true)
            }
            return ([overrideSingleJump], false)
        }
        let chainIds = session.effectiveJumpServerChain
        guard !chainIds.isEmpty else { return ([], false) }

        let sessionById = Dictionary(availableSessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen: Set<UUID> = [session.id]
        var resolved: [Session] = []

        func containsTransitiveCycle(_ id: UUID, visiting: inout Set<UUID>, safe: inout Set<UUID>) -> Bool {
            if id == session.id || visiting.contains(id) {
                return true
            }
            if safe.contains(id) {
                return false
            }
            visiting.insert(id)
            defer { visiting.remove(id) }
            if let node = sessionById[id] {
                for nextId in node.effectiveJumpServerChain {
                    if containsTransitiveCycle(nextId, visiting: &visiting, safe: &safe) {
                        return true
                    }
                }
            }
            safe.insert(id)
            return false
        }

        var safeNodes: Set<UUID> = []
        for jumpId in chainIds {
            if seen.contains(jumpId) {
                return (resolved, true)
            }
            seen.insert(jumpId)
            guard let hop = sessionById[jumpId], !hop.host.isEmpty else { continue }
            var visiting: Set<UUID> = []
            if containsTransitiveCycle(hop.id, visiting: &visiting, safe: &safeNodes) {
                return (resolved, true)
            }
            resolved.append(hop)
            if resolved.count >= maxJumpHops {
                break
            }
        }
        return (resolved, false)
    }

    /// Checks whether configuring `jumpChain` on `sessionId` introduces a direct or indirect jump cycle.
    public static func hasJumpCycle(
        startingAt sessionId: UUID,
        jumpChain: [UUID],
        allSessions: [Session]
    ) -> Bool {
        guard !jumpChain.isEmpty else { return false }
        let sessionById = Dictionary(allSessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seenDirect: Set<UUID> = [sessionId]
        var safeNodes: Set<UUID> = []

        func dfs(_ id: UUID, visiting: inout Set<UUID>) -> Bool {
            if id == sessionId || visiting.contains(id) {
                return true
            }
            if safeNodes.contains(id) {
                return false
            }
            visiting.insert(id)
            defer { visiting.remove(id) }
            guard let node = sessionById[id] else {
                safeNodes.insert(id)
                return false
            }
            for nextId in node.effectiveJumpServerChain {
                if dfs(nextId, visiting: &visiting) {
                    return true
                }
            }
            safeNodes.insert(id)
            return false
        }

        for hopId in jumpChain {
            if !seenDirect.insert(hopId).inserted { return true }
            var visiting: Set<UUID> = []
            if dfs(hopId, visiting: &visiting) {
                return true
            }
        }
        return false
    }

    /// Builds `-J user1@h1:p1,...` arguments when `proxyCommand` is not overriding proxy routing.
    public static func jumpFlagArguments(hops: [Session], proxyCommand: String?) -> [String] {
        let trimmedProxy = proxyCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard trimmedProxy.isEmpty, !hops.isEmpty else { return [] }
        let spec = hops.prefix(maxJumpHops).map(formatJumpSpecifier).joined(separator: ",")
        guard !spec.isEmpty else { return [] }
        return ["-J", spec]
    }

    /// Dangerous OpenSSH directive keys that execute local commands, load shared libraries,
    /// bypass host-key verification, hijack forwarding/multiplexing, or include arbitrary files,
    /// disallowed in free-form `customSSHOptions`.
    private static let forbiddenCustomOptionKeys: Set<String> = [
        "proxycommand",
        "localcommand",
        "permitlocalcommand",
        "knownhostscommand",
        "remotecommand",
        "include",
        "match",
        "askpass",
        "pkcs11provider",
        "securitykeyprovider",
        "userknownhostsfile",
        "globalknownhostsfile",
        "checkhostip",
        "remoteforward",
        "localforward",
        "dynamicforward",
        "forwardagent",
        "forwardx11",
        "forwardx11trusted",
        "proxyjump",
        "hostname",
        "identityfile",
        "identityagent",
        "certificatefile",
        "controlpath",
        "controlmaster",
        "sendenv",
        "setenv"
    ]

    /// Shell metacharacters and control bytes rejected from `customSSHOptions` values.
    private static let forbiddenCustomOptionChars = CharacterSet(charactersIn: "`$;|&<>()\r\n\0")

    /// Validates and normalizes a custom OpenSSH option (`Key=Value`), rejecting newlines,
    /// control characters, shell metacharacters, and dangerous command-execution directives.
    public static func validateCustomSSHOption(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 512 else { return nil }
        guard trimmed.rangeOfCharacter(from: forbiddenCustomOptionChars) == nil else { return nil }
        for scalar in trimmed.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                return nil
            }
        }
        guard let eqIndex = trimmed.firstIndex(of: "=") else { return nil }
        let key = String(trimmed[..<eqIndex]).trimmingCharacters(in: .whitespaces)
        let value = String(trimmed[trimmed.index(after: eqIndex)...]).trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty, !value.isEmpty else { return nil }
        guard let first = key.unicodeScalars.first,
              (first >= "A" && first <= "Z") || (first >= "a" && first <= "z") else {
            return nil
        }
        guard key.unicodeScalars.allSatisfy({
            ($0 >= "A" && $0 <= "Z") || ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9")
        }) else {
            return nil
        }
        let lowerKey = key.lowercased()
        guard !forbiddenCustomOptionKeys.contains(lowerKey) else { return nil }
        if lowerKey == "stricthostkeychecking" {
            let lowerVal = value.lowercased()
            guard lowerVal != "no" && lowerVal != "off" else { return nil }
        }
        return "\(key)=\(value)"
    }

    public static func isValidCustomSSHOption(_ raw: String) -> Bool {
        validateCustomSSHOption(raw) != nil
    }

    /// Formats a sanitized `IdentityAgent` directive value for OpenSSH `-o IdentityAgent=...`.
    public static func formatIdentityAgentOptionValue(_ rawPath: String) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\r"),
              !trimmed.contains("\n"),
              !trimmed.contains("\0") else {
            return nil
        }
        let lower = trimmed.lowercased()
        if lower == "none" {
            return "none"
        }
        if trimmed == "SSH_AUTH_SOCK" {
            return "SSH_AUTH_SOCK"
        }
        let expanded: String
        if trimmed.hasPrefix("~/") {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            expanded = home + "/" + String(trimmed.dropFirst(2))
        } else if trimmed == "~" {
            expanded = FileManager.default.homeDirectoryForCurrentUser.path
        } else {
            expanded = trimmed
        }
        if expanded.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "\\" }) {
            return SandboxSSHEnvironment.quotedPath(expanded)
        }
        return expanded
    }

    /// Builds `-A` / `-X` (interactive SSH only), `-C`, `-o IdentityAgent=...`, validated `-o Key=Value`
    /// custom options, and either `-o ProxyCommand=...` or multi-hop `-J`.
    public static func buildAdvancedOptions(
        for session: Session,
        channel: SSHInvocationChannel,
        resolvedJumpHops: [Session]
    ) -> [String] {
        var args: [String] = []
        // `/usr/bin/scp` rejects `-A` and `-X`; non-interactive probes do not need agent/X11 forwarding.
        if channel == .interactiveSSH && session.forwardAgent {
            args.append("-A")
        }
        if channel == .interactiveSSH && session.forwardX11 == true {
            args.append("-X")
        }
        if session.compression {
            args.append("-C")
        }
        if let rawAgent = session.identityAgentPath,
           let formattedAgent = formatIdentityAgentOptionValue(rawAgent) {
            args.append(contentsOf: ["-o", "IdentityAgent=\(formattedAgent)"])
        }
        if let customOptions = session.customSSHOptions {
            for option in customOptions {
                if let validated = validateCustomSSHOption(option) {
                    args.append(contentsOf: ["-o", validated])
                }
            }
        }
        if let rawProxy = session.proxyCommand?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawProxy.isEmpty {
            let singleLine = rawProxy
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            if !singleLine.isEmpty {
                args.append(contentsOf: ["-o", "ProxyCommand=\(singleLine)"])
            }
        } else {
            args.append(contentsOf: jumpFlagArguments(hops: resolvedJumpHops, proxyCommand: nil))
        }
        return args
    }
}

/// Common macOS SSH agent socket presets (System SSH Agent, 1Password, Secretive).
public enum SSHIdentityAgentPreset: String, CaseIterable, Identifiable, Sendable {
    case system = "system"
    case onePassword = "1password"
    case secretive = "secretive"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system: return "系统默认 SSH Agent"
        case .onePassword: return "1Password SSH Agent"
        case .secretive: return "Secretive (Secure Enclave)"
        }
    }

    /// Expanded absolute socket path for this preset (`nil` for `.system`, meaning inherit `SSH_AUTH_SOCK`).
    public func socketPath(homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String? {
        switch self {
        case .system:
            return nil
        case .onePassword:
            return "\(homeDirectory)/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"
        case .secretive:
            return "\(homeDirectory)/Library/Containers/com.maxgoedjen.Secretive.SecretAgent/Data/socket.ssh"
        }
    }

    /// Portable `~/...` path suitable for persistence and cross-Mac sync.
    public var portableSocketPath: String? {
        switch self {
        case .system:
            return nil
        case .onePassword:
            return "~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"
        case .secretive:
            return "~/Library/Containers/com.maxgoedjen.Secretive.SecretAgent/Data/socket.ssh"
        }
    }

    /// Detects which SSH agent sockets exist on the current macOS system.
    public static func detectedPresets(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> [SSHIdentityAgentPreset] {
        var found: [SSHIdentityAgentPreset] = []
        if let sysSock = environment["SSH_AUTH_SOCK"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sysSock.isEmpty,
           fileExists(sysSock) {
            found.append(.system)
        }
        for preset in [SSHIdentityAgentPreset.onePassword, .secretive] {
            if let path = preset.socketPath(homeDirectory: homeDirectory), fileExists(path) {
                found.append(preset)
            }
        }
        return found
    }
}

/// Validates `ProxyCommand` binaries and advanced SSH options against App Store App Sandbox constraints.
public enum ProxyCommandValidator: Sendable {
    private static let sandboxAllowedCommands: Set<String> = [
        "nc", "/usr/bin/nc",
        "ssh", "/usr/bin/ssh",
        "openssl", "/usr/bin/openssl",
        "sh", "/bin/sh",
        "zsh", "/bin/zsh",
        "bash", "/bin/bash",
        "none"
    ]

    public static func sandboxWarning(for command: String?, isAppStore: Bool) -> String? {
        guard isAppStore,
              let trimmed = command?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let firstToken = String(trimmed.split(whereSeparator: { $0.isWhitespace }).first ?? "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        guard !firstToken.isEmpty else { return nil }
        if sandboxAllowedCommands.contains(firstToken) {
            return nil
        }
        return "App Store 沙盒版仅支持系统内置工具（如 /usr/bin/nc、ssh）；外部工具（\(firstToken)）请使用直装 DMG 版。"
    }

    /// Returns a sandbox advisory when `IdentityAgent` targets an external Unix socket or `ForwardX11` is enabled under App Store sandbox.
    public static func sandboxAdvisory(for session: Session, isAppStore: Bool) -> String? {
        guard isAppStore else { return nil }
        if let proxyWarning = sandboxWarning(for: session.proxyCommand, isAppStore: true) {
            return proxyWarning
        }
        if let rawAgent = session.identityAgentPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawAgent.isEmpty {
            let lower = rawAgent.lowercased()
            if lower != "none" && rawAgent != "SSH_AUTH_SOCK" {
                return "App Store 沙盒版无法直接访问外部 SSH Agent 套接字（如 1Password / Secretive）；如需使用自定义 IdentityAgent，请使用直装 DMG 版。"
            }
        }
        if session.forwardX11 == true {
            return "App Store 沙盒版可能无法访问本地 XQuartz / X11 套接字，如需 X11 转发建议使用直装 DMG 版。"
        }
        return nil
    }
}
