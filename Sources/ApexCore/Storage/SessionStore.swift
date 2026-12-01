import Foundation

/// Parsed target from Quick Connect input (`user@host[:port]` or `ssh [-p port] [-i key] user@host`).
public struct QuickConnectTarget: Equatable, Sendable {
    public let username: String
    public let host: String
    public let port: Int
    public let identityPath: String?
    public let forwardAgent: Bool
    public let compression: Bool

    public init(
        username: String,
        host: String,
        port: Int = 22,
        identityPath: String? = nil,
        forwardAgent: Bool = false,
        compression: Bool = false
    ) {
        self.username = username
        self.host = host
        self.port = port
        self.identityPath = identityPath
        self.forwardAgent = forwardAgent
        self.compression = compression
    }

    public func toSession(name: String? = nil) -> Session {
        let resolvedName: String
        if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            resolvedName = port == 22 ? "\(username)@\(host)" : "\(username)@\(host):\(port)"
        }
        let authMethod: SSHAuthMethod
        if let identityPath, !identityPath.isEmpty {
            authMethod = .privateKey(keychainRef: identityPath, passphraseRef: nil)
        } else {
            authMethod = .agent
        }
        return Session(
            name: resolvedName,
            host: host,
            port: port,
            username: username,
            authMethod: authMethod,
            forwardAgent: forwardAgent,
            compression: compression
        )
    }
}

/// Persistent store for sessions, folders, and snippets
@MainActor
public final class SessionStore: ObservableObject {
    public static let shared = SessionStore()
    
    @Published public var sessions: [Session] = []
    @Published public var snippets: [Snippet] = []
    @Published public var triggers: [Trigger] = []
    @Published public var folders: [String] = []
    
    private let fileManager = FileManager.default
    private let baseDirectory: URL
    
    public init(baseDirectory: URL? = nil) {
        if let baseDirectory = baseDirectory {
            self.baseDirectory = baseDirectory
        } else {
            let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.baseDirectory = Self.defaultDirectory(appSupport: appSupport, bundleIdentifier: Bundle.main.bundleIdentifier)
        }
        
        try? fileManager.createDirectory(at: self.baseDirectory, withIntermediateDirectories: true)
        loadAll()
        
        if snippets.isEmpty {
            self.snippets = Snippet.defaultCuratedSnippets
            saveAll()
        }
        
        if triggers.isEmpty {
            seedDefaultTriggers()
        }
    }

    static func defaultDirectory(appSupport: URL, bundleIdentifier: String?) -> URL {
        if let bundleIdentifier, bundleIdentifier.hasPrefix("com.apexterm.qa.") {
            return appSupport.appendingPathComponent("ApexTerm QA", isDirectory: true)
                .appendingPathComponent(bundleIdentifier, isDirectory: true)
        }
        let name = bundleIdentifier == "com.apexterm.candidate" ? "ApexTerm Candidate" : "ApexTerm"
        return appSupport.appendingPathComponent(name, isDirectory: true)
    }
    
    private var sessionsFileURL: URL {
        baseDirectory.appendingPathComponent("sessions.json")
    }
    
    private var snippetsFileURL: URL {
        baseDirectory.appendingPathComponent("snippets.json")
    }
    
    private var triggersFileURL: URL {
        baseDirectory.appendingPathComponent("triggers.json")
    }
    
    public func loadAll() {
        if let data = try? Data(contentsOf: sessionsFileURL),
           let decoded = try? JSONDecoder().decode([Session].self, from: data) {
            self.sessions = decoded
        }
        
        if let data = try? Data(contentsOf: snippetsFileURL),
           let decoded = try? JSONDecoder().decode([Snippet].self, from: data) {
            self.snippets = decoded
        }
        
        if let data = try? Data(contentsOf: triggersFileURL),
           let decoded = try? JSONDecoder().decode([Trigger].self, from: data) {
            self.triggers = decoded
        }
    }
    
    public func saveAll() {
        if let data = try? JSONEncoder().encode(sessions) {
            try? data.write(to: sessionsFileURL, options: .atomic)
        }
        if let data = try? JSONEncoder().encode(snippets) {
            try? data.write(to: snippetsFileURL, options: .atomic)
        }
        if let data = try? JSONEncoder().encode(triggers) {
            try? data.write(to: triggersFileURL, options: .atomic)
        }
    }
    
    public func addSession(_ session: Session) {
        sessions.append(session)
        saveAll()
    }
    
    public func updateSession(_ session: Session) {
        if let index = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[index] = session
            saveAll()
        }
    }
    
    @discardableResult
    public func duplicateSession(
        _ session: Session,
        nameSuffix: String = " (副本)",
        secretCloner: ((String, String) -> String?)? = nil
    ) -> Session {
        let cloner: (String, String) -> String? = secretCloner ?? { oldRef, newRef in
            guard let secret = try? KeychainStore.shared.getSync(key: oldRef),
                  let savedRef = try? KeychainStore.shared.save(key: newRef, secret: secret) else {
                return newRef
            }
            return savedRef
        }

        var dup = session
        let newId = UUID()
        dup.id = newId
        dup.name += nameSuffix
        dup.createdAt = Date()
        dup.lastConnectedAt = nil

        switch session.authMethod {
        case .password(let ref):
            if KeychainStore.isSessionSecretReference(ref) {
                let candidateRef = "ssh_\(newId.uuidString)"
                let resolvedRef = cloner(ref, candidateRef) ?? candidateRef
                dup.authMethod = .password(keychainRef: resolvedRef)
            }
        case .privateKey(let keyPath, let passRef):
            if let ref = passRef, KeychainStore.isSessionSecretReference(ref) {
                let candidateRef = "passphrase_\(newId.uuidString)"
                let resolvedRef = cloner(ref, candidateRef) ?? candidateRef
                dup.authMethod = .privateKey(keychainRef: keyPath, passphraseRef: resolvedRef)
            }
        case .certificate(let keyPath, let certPath, let passRef):
            if let ref = passRef, KeychainStore.isSessionSecretReference(ref) {
                let candidateRef = "passphrase_\(newId.uuidString)"
                let resolvedRef = cloner(ref, candidateRef) ?? candidateRef
                dup.authMethod = .certificate(keychainRef: keyPath, certificatePath: certPath, passphraseRef: resolvedRef)
            }
        case .agent, .none:
            break
        }

        addSession(dup)
        return dup
    }

    public func deleteSession(
        id: UUID,
        tunnelManager: SSHTunnelManager? = nil,
        secretDeleter: ((String) -> Void)? = nil
    ) {
        let target = sessions.first(where: { $0.id == id })
        sessions.removeAll(where: { $0.id == id })

        // Clear dangling jumpServerId / jumpServerChain references on remaining sessions
        for idx in sessions.indices {
            if sessions[idx].jumpServerId == id || sessions[idx].jumpServerChain.contains(id) {
                sessions[idx].jumpServerChain.removeAll(where: { $0 == id })
                sessions[idx].jumpServerId = sessions[idx].jumpServerChain.first
            }
        }

        // Clean up session-owned Keychain secrets if no remaining session still shares the reference
        if let target {
            let candidateRef: String?
            switch target.authMethod {
            case .password(let ref):
                candidateRef = KeychainStore.isSessionSecretReference(ref) ? ref : nil
            case .privateKey(_, let passRef), .certificate(_, _, let passRef):
                if let ref = passRef, KeychainStore.isSessionSecretReference(ref) {
                    candidateRef = ref
                } else {
                    candidateRef = nil
                }
            case .agent, .none:
                candidateRef = nil
            }
            if let ref = candidateRef {
                let stillReferenced = sessions.contains { s in
                    switch s.authMethod {
                    case .password(let r): return r == ref
                    case .privateKey(_, let r), .certificate(_, _, let r): return r == ref
                    case .agent, .none: return false
                    }
                }
                if !stillReferenced {
                    let deleter = secretDeleter ?? { key in try? KeychainStore.shared.delete(key: key) }
                    deleter(ref)
                }
            }
        }

        // Stop and delete any SSH tunnels associated with the deleted session
        let manager = tunnelManager ?? SSHTunnelManager.shared
        for tunnel in manager.tunnels(for: id) {
            manager.deleteTunnel(id: tunnel.id)
        }

        saveAll()
    }
    
    // MARK: - Snippet Management
    
    public func addSnippet(_ snippet: Snippet) {
        snippets.append(snippet)
        saveAll()
    }
    
    public func updateSnippet(_ snippet: Snippet) {
        if let index = snippets.firstIndex(where: { $0.id == snippet.id }) {
            snippets[index] = snippet
            saveAll()
        }
    }
    
    public func deleteSnippet(id: UUID) {
        snippets.removeAll(where: { $0.id == id })
        saveAll()
    }
    
    // MARK: - Export & Import Backup Operations
    
    /// Exports all sessions into pretty-printed JSON data
    public func exportSessionsJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(sessions)
    }
    
    /// Sanitizes dangling or self-referential `jumpServerId` / `jumpServerChain` links across a session array.
    public static func sanitizeJumpServerReferences(in sessions: [Session]) -> [Session] {
        let validIds = Set(sessions.map(\.id))
        return sessions.map { session in
            var copy = session
            let trimmedFolder = copy.folder?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            copy.folder = trimmedFolder.isEmpty ? "常用会话" : trimmedFolder
            var seen: Set<UUID> = []
            let cleanChain = copy.effectiveJumpServerChain.filter { jid in
                jid != copy.id && validIds.contains(jid) && seen.insert(jid).inserted
            }
            copy.jumpServerChain = Array(cleanChain.prefix(SSHArgumentBuilder.maxJumpHops))
            copy.jumpServerId = copy.jumpServerChain.first
            return copy
        }
    }

    /// Imports sessions from JSON data. Returns number of sessions imported.
    @discardableResult
    public func importSessionsJSON(from data: Data, overwrite: Bool = false) throws -> Int {
        let imported = try JSONDecoder().decode([Session].self, from: data)
        if overwrite {
            self.sessions = Self.sanitizeJumpServerReferences(in: imported)
        } else {
            for item in imported {
                if let index = self.sessions.firstIndex(where: { $0.id == item.id }) {
                    self.sessions[index] = item
                } else {
                    self.sessions.append(item)
                }
            }
            self.sessions = Self.sanitizeJumpServerReferences(in: self.sessions)
        }
        saveAll()
        return imported.count
    }
    
    public func replaceAllSessions(_ newSessions: [Session]) {
        self.sessions = Self.sanitizeJumpServerReferences(in: newSessions)
        saveAll()
    }
    
    public func replaceAllSnippets(_ newSnippets: [Snippet]) {
        self.snippets = newSnippets
        saveAll()
    }
    
    public func replaceAllTriggers(_ newTriggers: [Trigger]) {
        self.triggers = newTriggers
        saveAll()
    }

    // MARK: - Trigger Management

    public func addTrigger(_ trigger: Trigger) {
        if let index = triggers.firstIndex(where: { $0.id == trigger.id }) {
            triggers[index] = trigger
        } else {
            triggers.append(trigger)
        }
        saveAll()
    }

    public func updateTrigger(_ trigger: Trigger) {
        if let index = triggers.firstIndex(where: { $0.id == trigger.id }) {
            triggers[index] = trigger
            saveAll()
        }
    }

    public func deleteTrigger(id: UUID) {
        triggers.removeAll(where: { $0.id == id })
        saveAll()
    }

    public func toggleTrigger(id: UUID) {
        guard let index = triggers.firstIndex(where: { $0.id == id }) else { return }
        triggers[index].isEnabled.toggle()
        saveAll()
    }

    @discardableResult
    public func importPresetTriggers(_ presets: [Trigger]) -> Int {
        var added = 0
        for preset in presets {
            let duplicate = triggers.contains {
                $0.id == preset.id || (
                    $0.name.caseInsensitiveCompare(preset.name) == .orderedSame &&
                    $0.regexPattern == preset.regexPattern
                )
            }
            if !duplicate {
                triggers.append(preset)
                added += 1
            }
        }
        if added > 0 {
            saveAll()
        }
        return added
    }

    // MARK: - Session Pin & Connection State

    public func togglePin(sessionID: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[index].isPinned.toggle()
        sessions[index].updatedAt = Date()
        saveAll()
    }

    public func markConnected(sessionID: UUID, at date: Date = Date()) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[index].lastConnectedAt = date
        saveAll()
    }

    // MARK: - Quick Connect Parser

    /// Safely parses `user@host[:port]` or `ssh [-p port] [-i key] [-l user] [-A] [-C] user@host`
    /// while strictly rejecting shell metacharacters, control characters, and `-o`/`ProxyCommand`/unknown option injection.
    public nonisolated static func parseQuickConnect(_ rawInput: String) -> QuickConnectTarget? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 1024 else { return nil }
        guard !containsUnsafeShellOrControlCharacters(trimmed) else { return nil }

        guard var tokens = tokenizeQuickConnect(trimmed), !tokens.isEmpty else { return nil }
        let hasSSHPrefix = tokens[0].lowercased() == "ssh"
        if hasSSHPrefix {
            tokens.removeFirst()
        }
        guard !tokens.isEmpty else { return nil }

        var port: Int?
        var identityPath: String?
        var explicitUser: String?
        var forwardAgent = false
        var compression = false
        var positional: [String] = []

        var idx = 0
        while idx < tokens.count {
            let token = tokens[idx]
            if token.hasPrefix("-") {
                guard hasSSHPrefix else { return nil }
                if token == "-p" {
                    idx += 1
                    guard idx < tokens.count, let parsedPort = parseValidPort(tokens[idx]) else { return nil }
                    port = parsedPort
                } else if token.hasPrefix("-p"), token.count > 2 {
                    guard let parsedPort = parseValidPort(String(token.dropFirst(2))) else { return nil }
                    port = parsedPort
                } else if token == "-i" {
                    idx += 1
                    guard idx < tokens.count, let validKey = sanitizeIdentityPath(tokens[idx]) else { return nil }
                    identityPath = validKey
                } else if token.hasPrefix("-i"), token.count > 2 {
                    guard let validKey = sanitizeIdentityPath(String(token.dropFirst(2))) else { return nil }
                    identityPath = validKey
                } else if token == "-l" {
                    idx += 1
                    guard idx < tokens.count, isValidUsername(tokens[idx]) else { return nil }
                    explicitUser = tokens[idx]
                } else if token == "-A" {
                    forwardAgent = true
                } else if token == "-C" {
                    compression = true
                } else if token == "-4" || token == "-6" {
                    // Safe IPv4/IPv6 family hint
                } else {
                    // Reject -o, -F, ProxyCommand, LocalCommand, RemoteCommand, forwarding flags, or any unknown option
                    return nil
                }
            } else {
                positional.append(token)
            }
            idx += 1
        }

        // Only a single destination argument is allowed; trailing remote commands are rejected.
        guard positional.count == 1 else { return nil }
        let destination = positional[0]
        guard let parsedDest = parseDestination(destination, explicitUser: explicitUser, explicitPort: port) else {
            return nil
        }

        return QuickConnectTarget(
            username: parsedDest.username,
            host: parsedDest.host,
            port: parsedDest.port,
            identityPath: identityPath,
            forwardAgent: forwardAgent,
            compression: compression
        )
    }

    private nonisolated static func containsUnsafeShellOrControlCharacters(_ value: String) -> Bool {
        let forbiddenChars = CharacterSet(charactersIn: ";|&`$<>()!\\*?\n\r\0")
        if value.rangeOfCharacter(from: forbiddenChars) != nil {
            return true
        }
        for scalar in value.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                return true
            }
        }
        return false
    }

    private nonisolated static func tokenizeQuickConnect(_ input: String) -> [String]? {
        var tokens: [String] = []
        var current = ""
        var activeQuote: Character?
        var hasStartedToken = false

        for ch in input {
            if let q = activeQuote {
                if ch == q {
                    activeQuote = nil
                } else {
                    current.append(ch)
                }
            } else if ch == "\"" || ch == "'" {
                activeQuote = ch
                hasStartedToken = true
            } else if ch.isWhitespace {
                if hasStartedToken {
                    tokens.append(current)
                    current = ""
                    hasStartedToken = false
                }
            } else {
                current.append(ch)
                hasStartedToken = true
            }
        }
        guard activeQuote == nil else { return nil }
        if hasStartedToken {
            tokens.append(current)
        }
        return tokens
    }

    private nonisolated static func parseValidPort(_ raw: String) -> Int? {
        guard !raw.isEmpty, raw.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(raw), (1...65535).contains(value) else {
            return nil
        }
        return value
    }

    private nonisolated static func sanitizeIdentityPath(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-"),
              !containsUnsafeShellOrControlCharacters(trimmed) else {
            return nil
        }
        return trimmed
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

    private nonisolated static func parseDestination(
        _ destination: String,
        explicitUser: String?,
        explicitPort: Int?
    ) -> (username: String, host: String, port: Int)? {
        let user: String
        let hostAndPort: String

        if let atIdx = destination.firstIndex(of: "@") {
            let parsedUser = String(destination[..<atIdx])
            let remainder = String(destination[destination.index(after: atIdx)...])
            guard remainder.firstIndex(of: "@") == nil, isValidUsername(parsedUser) else { return nil }
            user = explicitUser ?? parsedUser
            hostAndPort = remainder
        } else if let explicitUser {
            user = explicitUser
            hostAndPort = destination
        } else {
            return nil
        }

        guard !hostAndPort.isEmpty else { return nil }

        let parsedHost: String
        let parsedPort: Int

        if hostAndPort.hasPrefix("[") {
            guard let closeBracket = hostAndPort.firstIndex(of: "]") else { return nil }
            parsedHost = String(hostAndPort[hostAndPort.index(after: hostAndPort.startIndex)..<closeBracket])
            let suffix = String(hostAndPort[hostAndPort.index(after: closeBracket)...])
            if suffix.isEmpty {
                parsedPort = explicitPort ?? 22
            } else if suffix.hasPrefix(":") {
                guard let portVal = parseValidPort(String(suffix.dropFirst())) else { return nil }
                parsedPort = explicitPort ?? portVal
            } else {
                return nil
            }
        } else if let colonIdx = hostAndPort.lastIndex(of: ":"),
                  hostAndPort.firstIndex(of: ":") == colonIdx {
            parsedHost = String(hostAndPort[..<colonIdx])
            let portStr = String(hostAndPort[hostAndPort.index(after: colonIdx)...])
            guard let portVal = parseValidPort(portStr) else { return nil }
            parsedPort = explicitPort ?? portVal
        } else if hostAndPort.contains(":") {
            // Unbracketed IPv6 without port ambiguity check: require valid host characters
            parsedHost = hostAndPort
            parsedPort = explicitPort ?? 22
        } else {
            parsedHost = hostAndPort
            parsedPort = explicitPort ?? 22
        }

        guard isValidHost(parsedHost) else { return nil }
        return (user, parsedHost, parsedPort)
    }
    
    private func seedDefaultTriggers() {
        self.triggers = [
            Trigger(name: "Error Highlighter", regexPattern: "(?i)(error|failed|fatal|exception)", action: .highlight(colorHex: "#FF453A")),
            Trigger(name: "IP Address Highlighter", regexPattern: "\\b(?:\\d{1,3}\\.){3}\\d{1,3}\\b", action: .highlight(colorHex: "#0A84FF")),
            Trigger(name: "Success Highlighter", regexPattern: "(?i)(success|200 OK|active \\(running\\))", action: .highlight(colorHex: "#30D158"))
        ]
        saveAll()
    }
}
