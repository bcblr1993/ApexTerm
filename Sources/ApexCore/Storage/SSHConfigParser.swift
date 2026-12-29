import Foundation

/// Represents a parsed SSH host entry from ~/.ssh/config
public struct SSHConfigHost: Identifiable, Sendable, Equatable, Hashable {
    public let id: UUID
    public let hostPattern: String
    public let hostName: String
    public let user: String
    public let port: Int
    public let identityFile: String?
    public let certificateFile: String?
    public let remoteCommand: String?
    public let environmentVariables: [String: String]
    public let forwardAgent: Bool
    public let compression: Bool
    public let explicitForwardAgent: Bool?
    public let explicitCompression: Bool?
    public let proxyCommand: String?
    public let proxyJump: [String]
    public let identityAgent: String?
    public let forwardX11: Bool
    public let explicitForwardX11: Bool?
    
    public init(
        id: UUID = UUID(),
        hostPattern: String,
        hostName: String,
        user: String,
        port: Int = 22,
        identityFile: String? = nil,
        certificateFile: String? = nil,
        remoteCommand: String? = nil,
        environmentVariables: [String: String] = [:],
        forwardAgent: Bool = false,
        compression: Bool = false,
        explicitForwardAgent: Bool? = nil,
        explicitCompression: Bool? = nil,
        proxyCommand: String? = nil,
        proxyJump: [String] = [],
        identityAgent: String? = nil,
        forwardX11: Bool = false,
        explicitForwardX11: Bool? = nil
    ) {
        self.id = id
        self.hostPattern = hostPattern
        self.hostName = hostName
        self.user = user
        self.port = port
        self.identityFile = identityFile
        self.certificateFile = certificateFile
        self.remoteCommand = remoteCommand
        self.environmentVariables = environmentVariables
        self.forwardAgent = forwardAgent
        self.compression = compression
        self.explicitForwardAgent = explicitForwardAgent
        self.explicitCompression = explicitCompression
        self.proxyCommand = proxyCommand
        self.proxyJump = proxyJump
        self.identityAgent = identityAgent
        self.forwardX11 = forwardX11
        self.explicitForwardX11 = explicitForwardX11
    }
    
    /// Converts this parsed config entry into a ready-to-use ApexTerm Session
    public func toSession(folder: String = "SSH Config") -> Session {
        let auth: SSHAuthMethod
        // OpenSSH pairs `<key>-cert.pub` with `<key>`; derive the key when only CertificateFile is given.
        let derivedKeyPath = certificateFile.flatMap { cert -> String? in
            cert.hasSuffix("-cert.pub") ? String(cert.dropLast("-cert.pub".count)) : nil
        }
        if let certPath = certificateFile, !certPath.isEmpty, let keyPath = identityFile ?? derivedKeyPath, !keyPath.isEmpty {
            auth = .certificate(keychainRef: keyPath, certificatePath: certPath, passphraseRef: nil)
        } else if let keyPath = identityFile, !keyPath.isEmpty {
            auth = .privateKey(keychainRef: keyPath, passphraseRef: nil)
        } else {
            auth = .agent
        }
        
        return Session(
            name: hostPattern,
            host: hostName.isEmpty ? hostPattern : hostName,
            port: port,
            username: user.isEmpty ? NSUserName() : user,
            authMethod: auth,
            folder: folder,
            tags: ["ssh-config", "imported"],
            forwardAgent: forwardAgent,
            compression: compression,
            proxyCommand: proxyCommand,
            identityAgentPath: identityAgent,
            forwardX11: explicitForwardX11 ?? (forwardX11 ? true : nil),
            agentlessMonitorEnabled: true,
            sftpAutoSyncEnabled: true,
            startupCommand: remoteCommand,
            environmentVariables: environmentVariables
        )
    }

    /// Merges updated `~/.ssh/config` connection parameters into an existing `Session` while
    /// preserving the user's existing ID, folder, color, keep-alive interval, terminal type,
    /// jump server, custom tags, timestamps, and stored Keychain passphrase/password reference.
    public func mergedSession(updating existing: Session, folder: String = "SSH Config") -> Session {
        let base = toSession(folder: folder)
        let mergedAuth: SSHAuthMethod
        switch base.authMethod {
        case .certificate(let keyRef, let certPath, _):
            let preservedPassRef = (existing.privateKeyPath == keyRef) ? existing.passphraseRef : nil
            mergedAuth = .certificate(keychainRef: keyRef, certificatePath: certPath, passphraseRef: preservedPassRef)
        case .privateKey(let keyRef, _):
            let preservedPassRef = (existing.privateKeyPath == keyRef) ? existing.passphraseRef : nil
            mergedAuth = .privateKey(keychainRef: keyRef, passphraseRef: preservedPassRef)
        case .agent:
            // Keep existing password/key auth if ~/.ssh/config did not specify an IdentityFile/CertificateFile
            switch existing.authMethod {
            case .password, .privateKey, .certificate:
                mergedAuth = existing.authMethod
            default:
                mergedAuth = .agent
            }
        default:
            mergedAuth = base.authMethod
        }

        var mergedTags = existing.tags
        for tag in base.tags where !mergedTags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
            mergedTags.append(tag)
        }

        let existingFolder = existing.folder?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let preservedFolder = existingFolder.isEmpty ? folder : existingFolder
        return Session(
            id: existing.id,
            name: base.name,
            host: base.host,
            port: base.port,
            username: base.username,
            authMethod: mergedAuth,
            folder: preservedFolder,
            tags: mergedTags,
            colorHex: existing.colorHex,
            environmentTier: existing.environmentTier,
            isPinned: existing.isPinned,
            jumpServerId: existing.jumpServerId,
            jumpServerChain: existing.effectiveJumpServerChain,
            forwardAgent: explicitForwardAgent ?? (forwardAgent ? true : existing.forwardAgent),
            compression: explicitCompression ?? (compression ? true : existing.compression),
            proxyCommand: proxyCommand ?? existing.proxyCommand,
            identityAgentPath: identityAgent ?? existing.identityAgentPath,
            customSSHOptions: existing.customSSHOptions,
            forwardX11: explicitForwardX11 ?? (forwardX11 ? true : existing.forwardX11),
            agentlessMonitorEnabled: existing.agentlessMonitorEnabled,
            sftpAutoSyncEnabled: existing.sftpAutoSyncEnabled,
            keepAliveIntervalSeconds: existing.keepAliveIntervalSeconds,
            terminalType: existing.terminalType,
            initialWorkingDirectory: existing.initialWorkingDirectory,
            startupCommand: existing.startupCommand,
            environmentVariables: existing.environmentVariables,
            shellIntegrationEnabled: existing.shellIntegrationEnabled,
            tmuxSessionName: existing.tmuxSessionName,
            notes: existing.notes,
            createdAt: existing.createdAt,
            lastConnectedAt: existing.lastConnectedAt,
            updatedAt: Date()
        )
    }
}

/// Parser for standard OpenSSH configuration files (`~/.ssh/config`)
public final class SSHConfigParser: Sendable {
    
    public static let standardConfigURL: URL = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".ssh").appendingPathComponent("config")
    }()
    
    public init() {}
    
    /// Parses standard ~/.ssh/config from default disk path
    public static func parseDefaultConfig() -> [SSHConfigHost] {
        guard FileManager.default.fileExists(atPath: standardConfigURL.path) else {
            return []
        }
        do {
            let content = try String(contentsOf: standardConfigURL, encoding: .utf8)
            return parse(content: content)
        } catch {
            return []
        }
    }
    
    /// Parses raw string contents of an SSH configuration file
    public static func parse(content: String) -> [SSHConfigHost] {
        var results: [SSHConfigHost] = []
        let lines = content.components(separatedBy: .newlines)
        
        struct RawHostBlock {
            let patterns: [String]
            let hostName: String
            let user: String
            let port: Int?
            let identityFile: String?
            let certificateFile: String?
            let remoteCommand: String?
            let envVars: [String: String]
            let forwardAgent: Bool?
            let compression: Bool?
            let proxyCommand: String?
            let proxyJump: [String]
            let identityAgent: String?
            let forwardX11: Bool?
        }

        var rawBlocks: [RawHostBlock] = []
        var currentHostPatterns: [String] = []
        var currentHostName = ""
        var currentUser = ""
        var currentPort = 22
        var currentIdentityFile: String? = nil
        var currentCertificateFile: String? = nil
        var currentRemoteCommand: String? = nil
        var currentEnvVars: [String: String] = [:]
        var currentForwardAgent: Bool? = nil
        var currentCompression: Bool? = nil
        var currentProxyCommand: String? = nil
        var currentProxyJump: [String] = []
        var currentIdentityAgent: String? = nil
        var currentForwardX11: Bool? = nil
        var portWasSet = false
        // `Match` blocks are conditional; their directives must not leak into the preceding Host.
        var insideMatchBlock = false
        
        func flushCurrent() {
            guard !currentHostPatterns.isEmpty else { return }
            rawBlocks.append(RawHostBlock(
                patterns: currentHostPatterns,
                hostName: currentHostName,
                user: currentUser,
                port: portWasSet ? currentPort : nil,
                identityFile: currentIdentityFile,
                certificateFile: currentCertificateFile,
                remoteCommand: currentRemoteCommand,
                envVars: currentEnvVars,
                forwardAgent: currentForwardAgent,
                compression: currentCompression,
                proxyCommand: currentProxyCommand,
                proxyJump: currentProxyJump,
                identityAgent: currentIdentityAgent,
                forwardX11: currentForwardX11
            ))
            currentHostPatterns = []
            currentHostName = ""
            currentUser = ""
            currentPort = 22
            currentIdentityFile = nil
            currentCertificateFile = nil
            currentRemoteCommand = nil
            currentEnvVars = [:]
            currentForwardAgent = nil
            currentCompression = nil
            currentProxyCommand = nil
            currentProxyJump = []
            currentIdentityAgent = nil
            currentForwardX11 = nil
            portWasSet = false
        }
        
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            // Skip comments and empty lines
            if line.isEmpty || line.hasPrefix("#") {
                continue
            }
            
            // Tokens can be separated by whitespace (spaces, tabs) or '=' (when key before '=' has no internal spaces)
            let directive: String
            let rawValue: String
            
            if let eqIndex = line.firstIndex(of: "="),
               line[..<eqIndex].trimmingCharacters(in: .whitespaces).allSatisfy({ !$0.isWhitespace }) {
                let key = line[..<eqIndex].trimmingCharacters(in: .whitespaces)
                let val = line[line.index(after: eqIndex)...].trimmingCharacters(in: .whitespaces)
                directive = key.lowercased()
                rawValue = val
            } else if let spaceIndex = line.firstIndex(where: { $0.isWhitespace }) {
                let key = line[..<spaceIndex].trimmingCharacters(in: .whitespaces)
                let val = line[line.index(after: spaceIndex)...].trimmingCharacters(in: .whitespaces)
                directive = key.lowercased()
                rawValue = val
            } else {
                directive = line.lowercased()
                rawValue = ""
            }
            
            guard !directive.isEmpty else { continue }
            
            var cleanValue = rawValue
            if cleanValue.count >= 2,
               ((cleanValue.hasPrefix("\"") && cleanValue.hasSuffix("\"") && !cleanValue.dropFirst().dropLast().contains("\""))
                || (cleanValue.hasPrefix("'") && cleanValue.hasSuffix("'") && !cleanValue.dropFirst().dropLast().contains("'"))) {
                cleanValue = String(cleanValue.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            }
            
            if directive == "match" {
                flushCurrent()
                insideMatchBlock = true
                continue
            }
            if insideMatchBlock && directive != "host" { continue }
            
            // OpenSSH semantics: the first obtained value for each parameter wins.
            switch directive {
            case "host":
                flushCurrent()
                insideMatchBlock = false
                currentHostPatterns = Self.tokenizeQuoteAware(rawValue)
                
            case "hostname":
                if currentHostName.isEmpty { currentHostName = cleanValue }
                
            case "user":
                if currentUser.isEmpty { currentUser = cleanValue }
                
            case "port":
                if !portWasSet, let p = Int(cleanValue), p > 0 && p <= 65535 {
                    currentPort = p
                    portWasSet = true
                }
                
            case "identityfile":
                if currentIdentityFile == nil {
                    currentIdentityFile = (cleanValue as NSString).expandingTildeInPath
                }
                
            case "certificatefile":
                if currentCertificateFile == nil {
                    currentCertificateFile = (cleanValue as NSString).expandingTildeInPath
                }
                
            case "remotecommand":
                if currentRemoteCommand == nil && cleanValue.lowercased() != "none" && !cleanValue.isEmpty {
                    currentRemoteCommand = cleanValue
                }
                
            case "setenv":
                for token in Self.tokenizeQuoteAware(rawValue) {
                    let parsed = SessionStartupHelper.parseEnvLines(token)
                    for (k, v) in parsed.variables where currentEnvVars[k] == nil {
                        currentEnvVars[k] = v
                    }
                }

            case "forwardagent":
                if currentForwardAgent == nil {
                    let lower = cleanValue.lowercased()
                    if ["yes", "true", "1"].contains(lower) {
                        currentForwardAgent = true
                    } else if ["no", "false", "0"].contains(lower) {
                        currentForwardAgent = false
                    }
                }

            case "compression":
                if currentCompression == nil {
                    let lower = cleanValue.lowercased()
                    if ["yes", "true", "1"].contains(lower) {
                        currentCompression = true
                    } else if ["no", "false", "0"].contains(lower) {
                        currentCompression = false
                    }
                }

            case "proxycommand":
                if currentProxyCommand == nil && cleanValue.lowercased() != "none" && !cleanValue.isEmpty {
                    currentProxyCommand = cleanValue
                }

            case "proxyjump":
                if currentProxyJump.isEmpty && cleanValue.lowercased() != "none" && !cleanValue.isEmpty {
                    currentProxyJump = cleanValue
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                }

            case "identityagent":
                if currentIdentityAgent == nil && !cleanValue.isEmpty {
                    let lower = cleanValue.lowercased()
                    if lower == "none" || cleanValue == "SSH_AUTH_SOCK" {
                        currentIdentityAgent = cleanValue
                    } else {
                        currentIdentityAgent = (cleanValue as NSString).expandingTildeInPath
                    }
                }

            case "forwardx11":
                if currentForwardX11 == nil {
                    let lower = cleanValue.lowercased()
                    if ["yes", "true", "1"].contains(lower) {
                        currentForwardX11 = true
                    } else if ["no", "false", "0"].contains(lower) {
                        currentForwardX11 = false
                    }
                }
                
            default:
                break
            }
        }
        
        flushCurrent()

        // Partition blocks in O(N) into exact-alias buckets and wildcard pattern blocks so 500+ host configs
        // resolve in O(N) instead of O(N^2), while supporting both duplicate concrete Host merging and
        // wildcard (`Host *`, `Host *.prod`) inheritance with concrete blocks taking priority over wildcards.
        var concreteOrder: [String] = []
        var concreteBlocksByAlias: [String: [RawHostBlock]] = [:]
        concreteBlocksByAlias.reserveCapacity(rawBlocks.count)
        var wildcardBlocks: [RawHostBlock] = []

        for block in rawBlocks {
            var hasWildcardPattern = false
            for rawPattern in block.patterns {
                let trimmed = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if trimmed == "*" || trimmed.contains("*") || trimmed.contains("?") || trimmed.hasPrefix("!") {
                    hasWildcardPattern = true
                    continue
                }
                let lower = trimmed.lowercased()
                if concreteBlocksByAlias[lower] == nil {
                    concreteOrder.append(trimmed)
                    concreteBlocksByAlias[lower] = [block]
                } else {
                    concreteBlocksByAlias[lower]?.append(block)
                }
            }
            if hasWildcardPattern {
                wildcardBlocks.append(block)
            }
        }

        for alias in concreteOrder {
            let lower = alias.lowercased()
            var hostName = ""
            var user = ""
            var port: Int? = nil
            var identityFile: String? = nil
            var certificateFile: String? = nil
            var remoteCommand: String? = nil
            var envVars: [String: String] = [:]
            var forwardAgent: Bool? = nil
            var compression: Bool? = nil
            var proxyCommand: String? = nil
            var proxyJump: [String] = []
            var identityAgent: String? = nil
            var forwardX11: Bool? = nil

            @inline(__always)
            func apply(_ block: RawHostBlock) {
                if hostName.isEmpty && !block.hostName.isEmpty { hostName = block.hostName }
                if user.isEmpty && !block.user.isEmpty { user = block.user }
                if port == nil, let p = block.port { port = p }
                if identityFile == nil, let idf = block.identityFile { identityFile = idf }
                if certificateFile == nil, let cert = block.certificateFile { certificateFile = cert }
                if remoteCommand == nil, let rcmd = block.remoteCommand { remoteCommand = rcmd }
                for (k, v) in block.envVars where envVars[k] == nil {
                    envVars[k] = v
                }
                if forwardAgent == nil, let fa = block.forwardAgent { forwardAgent = fa }
                if compression == nil, let comp = block.compression { compression = comp }
                if proxyCommand == nil, let pc = block.proxyCommand { proxyCommand = pc }
                if proxyJump.isEmpty && !block.proxyJump.isEmpty { proxyJump = block.proxyJump }
                if identityAgent == nil, let ia = block.identityAgent { identityAgent = ia }
                if forwardX11 == nil, let x11 = block.forwardX11 { forwardX11 = x11 }
            }

            if let exactBlocks = concreteBlocksByAlias[lower] {
                for block in exactBlocks {
                    apply(block)
                }
            }
            for block in wildcardBlocks where Self.blockMatches(alias: alias, patterns: block.patterns) {
                apply(block)
            }

            let targetHost = hostName.isEmpty ? alias : hostName
            results.append(SSHConfigHost(
                hostPattern: alias,
                hostName: targetHost,
                user: user,
                port: port ?? 22,
                identityFile: identityFile,
                certificateFile: certificateFile,
                remoteCommand: remoteCommand,
                environmentVariables: envVars,
                forwardAgent: forwardAgent ?? false,
                compression: compression ?? false,
                explicitForwardAgent: forwardAgent,
                explicitCompression: compression,
                proxyCommand: proxyCommand,
                proxyJump: proxyJump,
                identityAgent: identityAgent,
                forwardX11: forwardX11 ?? false,
                explicitForwardX11: forwardX11
            ))
        }
        return results
    }

    /// Evaluates whether a concrete `Host` alias matches an OpenSSH `Host` pattern list (`*`, `?`, `!negation`).
    private static func blockMatches(alias: String, patterns: [String]) -> Bool {
        let lowerAlias = alias.lowercased()
        var positiveMatch = false
        for raw in patterns {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("!") {
                let negated = String(trimmed.dropFirst()).lowercased()
                if wildcardMatch(text: lowerAlias, pattern: negated) {
                    return false
                }
            } else if wildcardMatch(text: lowerAlias, pattern: trimmed.lowercased()) {
                positiveMatch = true
            }
        }
        return positiveMatch
    }

    private static func wildcardMatch(text: String, pattern: String) -> Bool {
        let t = Array(text)
        let p = Array(pattern)
        var ti = 0
        var pi = 0
        var starIdx: Int? = nil
        var matchIdx = 0
        while ti < t.count {
            if pi < p.count && (p[pi] == "?" || p[pi] == t[ti]) {
                ti += 1
                pi += 1
            } else if pi < p.count && p[pi] == "*" {
                starIdx = pi
                matchIdx = ti
                pi += 1
            } else if let s = starIdx {
                pi = s + 1
                matchIdx += 1
                ti = matchIdx
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == "*" {
            pi += 1
        }
        return pi == p.count
    }

    /// Splits a directive value into tokens while preserving whitespace inside `'...'` or `"..."` quotes.
    private static func tokenizeQuoteAware(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character? = nil
        var hadTokenChars = false

        for ch in text {
            if let q = quote {
                if ch == q {
                    quote = nil
                } else {
                    current.append(ch)
                }
                hadTokenChars = true
            } else if ch == "\"" || ch == "'" {
                quote = ch
                hadTokenChars = true
            } else if ch.isWhitespace {
                if hadTokenChars {
                    tokens.append(current)
                    current = ""
                    hadTokenChars = false
                }
            } else {
                current.append(ch)
                hadTokenChars = true
            }
        }
        if hadTokenChars {
            tokens.append(current)
        }
        return tokens.filter { !$0.isEmpty }
    }

    /// Resolves parsed `ProxyJump` aliases (e.g., `bastion,mid`) against existing sessions by name or `user@host[:port]`.
    public static func resolveProxyJumpChains(hosts: [SSHConfigHost], sessions: [Session]) -> [Session] {
        var updated = sessions
        let hostByPattern = Dictionary(hosts.map { ($0.hostPattern.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        for idx in updated.indices {
            let patternKey = updated[idx].name.lowercased()
            guard let configHost = hostByPattern[patternKey], !configHost.proxyJump.isEmpty else { continue }
            var chain: [UUID] = []
            for hopSpec in configHost.proxyJump {
                if let match = matchSession(forProxyJumpSpec: hopSpec, in: updated, excluding: updated[idx].id) {
                    if !chain.contains(match.id) {
                        chain.append(match.id)
                    }
                }
            }
            if !chain.isEmpty {
                updated[idx].jumpServerChain = Array(chain.prefix(SSHArgumentBuilder.maxJumpHops))
                updated[idx].jumpServerId = updated[idx].jumpServerChain.first
            }
        }
        return updated
    }

    private static func matchSession(forProxyJumpSpec spec: String, in sessions: [Session], excluding selfId: UUID) -> Session? {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let byName = sessions.first(where: { $0.id != selfId && !$0.isLocal && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return byName
        }
        // Parse optional user@host:port specifier
        var userPart: String? = nil
        var remainder = trimmed
        if let atIdx = remainder.firstIndex(of: "@") {
            userPart = String(remainder[..<atIdx])
            remainder = String(remainder[remainder.index(after: atIdx)...])
        }
        var hostPart = remainder
        var portPart: Int? = nil
        if hostPart.hasPrefix("["), let close = hostPart.firstIndex(of: "]") {
            let inner = String(hostPart[hostPart.index(after: hostPart.startIndex)..<close])
            let after = hostPart[hostPart.index(after: close)...]
            hostPart = inner
            if after.hasPrefix(":"), let p = Int(after.dropFirst()) {
                portPart = p
            }
        } else if let colon = hostPart.lastIndex(of: ":"), hostPart.firstIndex(of: ":") == colon,
                  let p = Int(hostPart[hostPart.index(after: colon)...]) {
            hostPart = String(hostPart[..<colon])
            portPart = p
        }
        return sessions.first { s in
            s.id != selfId && !s.isLocal
                && s.host.caseInsensitiveCompare(hostPart) == .orderedSame
                && (userPart == nil || s.username.caseInsensitiveCompare(userPart!) == .orderedSame)
                && (portPart == nil || s.port == portPart!)
        }
    }
}
