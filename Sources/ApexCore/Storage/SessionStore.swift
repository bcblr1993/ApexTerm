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

/// Deletion strategy when removing a non-empty folder.
public enum FolderDeleteMode: Sendable, Equatable {
    case moveSessionsToDefault
    case deleteSessions
}

/// Outcome of a `SessionStore` folder mutation.
public enum FolderMutationResult: Sendable, Equatable {
    case created(SessionFolder)
    case alreadyExists(String)
    case invalidName
    case renamed(from: String, to: String, updatedSessionCount: Int, merged: Bool)
    case merged(from: String, into: String, movedSessionCount: Int)
    case deleted(name: String, affectedSessionCount: Int, mode: FolderDeleteMode)
    case protectedFolder
    case notFound
}

/// Persistent store for sessions, folders, and snippets
@MainActor
public final class SessionStore: ObservableObject {
    public static let shared = SessionStore()
    
    @Published public var sessions: [Session] = []
    @Published public var snippets: [Snippet] = []
    @Published public var triggers: [Trigger] = []
    @Published public var folders: [String] = []
    @Published public var folderRecords: [SessionFolder] = []
    
    private let fileManager = FileManager.default
    private let baseDirectory: URL
    private var sessionsQuarantinedOnLoad = false
    private var snippetsQuarantinedOnLoad = false
    private var triggersQuarantinedOnLoad = false
    private var foldersQuarantinedOnLoad = false
    
    public init(baseDirectory: URL? = nil) {
        if let baseDirectory = baseDirectory {
            self.baseDirectory = baseDirectory
        } else {
            let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.baseDirectory = Self.defaultDirectory(appSupport: appSupport, bundleIdentifier: Bundle.main.bundleIdentifier)
        }
        
        try? SecurityHardeningHelpers.ensurePrivateDirectory(at: self.baseDirectory)
        loadAll()
        
        if snippets.isEmpty && !snippetsQuarantinedOnLoad {
            self.snippets = Snippet.defaultCuratedSnippets
            saveSnippets()
        }
        
        if triggers.isEmpty && !triggersQuarantinedOnLoad {
            seedDefaultTriggers()
        }

        if baseDirectory == nil && !Self.isRunningUnderXCTest && !sessionsQuarantinedOnLoad {
            _ = pruneStaleRemotePathDefaults()
        }
    }

    nonisolated static var isRunningUnderXCTest: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    nonisolated static func defaultDirectory(
        appSupport: URL,
        bundleIdentifier: String?,
        isTestEnvironment: Bool = SessionStore.isRunningUnderXCTest
    ) -> URL {
        if let bundleIdentifier, bundleIdentifier.hasPrefix("com.apexterm.qa.") {
            return appSupport.appendingPathComponent("ApexTerm QA", isDirectory: true)
                .appendingPathComponent(bundleIdentifier, isDirectory: true)
        }
        if bundleIdentifier == "com.apexterm.candidate" {
            return appSupport.appendingPathComponent("ApexTerm Candidate", isDirectory: true)
        }
        if isTestEnvironment && bundleIdentifier != "com.apexterm.app" {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("ApexTerm-XCTest-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        }
        return appSupport.appendingPathComponent("ApexTerm", isDirectory: true)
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

    private var foldersFileURL: URL {
        baseDirectory.appendingPathComponent("folders.json")
    }
    
    public func loadAll() {
        sessionsQuarantinedOnLoad = false
        snippetsQuarantinedOnLoad = false
        triggersQuarantinedOnLoad = false
        foldersQuarantinedOnLoad = false

        switch CorruptFileQuarantine.loadJSON([Session].self, from: sessionsFileURL) {
        case .loaded(let decoded):
            self.sessions = decoded
        case .quarantined:
            sessionsQuarantinedOnLoad = true
            self.sessions = []
        case .missingOrEmpty:
            break
        }
        
        switch CorruptFileQuarantine.loadJSON([Snippet].self, from: snippetsFileURL) {
        case .loaded(let decoded):
            self.snippets = decoded
        case .quarantined:
            snippetsQuarantinedOnLoad = true
            self.snippets = []
        case .missingOrEmpty:
            break
        }
        
        switch CorruptFileQuarantine.loadJSON([Trigger].self, from: triggersFileURL) {
        case .loaded(let decoded):
            self.triggers = decoded
        case .quarantined:
            triggersQuarantinedOnLoad = true
            self.triggers = []
        case .missingOrEmpty:
            break
        }

        switch CorruptFileQuarantine.loadJSON([SessionFolder].self, from: foldersFileURL) {
        case .loaded(let decoded):
            self.folderRecords = Self.deduplicatedFolders(decoded)
            syncFoldersArray()
        case .quarantined:
            foldersQuarantinedOnLoad = true
            self.folderRecords = []
            self.folders = []
        case .missingOrEmpty:
            break
        }
    }

    public func saveSessions() {
        do {
            let data = try JSONEncoder().encode(sessions)
            try SecurityHardeningHelpers.writePrivateFileAtomically(data, to: sessionsFileURL)
            sessionsQuarantinedOnLoad = false
        } catch {
            ApexLog.sync.error("Failed to save sessions.json: \(ApexLog.sanitize(error.localizedDescription), privacy: .public)")
        }
    }

    public func saveSnippets() {
        do {
            let data = try JSONEncoder().encode(snippets)
            try SecurityHardeningHelpers.writePrivateFileAtomically(data, to: snippetsFileURL)
            snippetsQuarantinedOnLoad = false
        } catch {
            ApexLog.sync.error("Failed to save snippets.json: \(ApexLog.sanitize(error.localizedDescription), privacy: .public)")
        }
    }

    public func saveTriggers() {
        do {
            let data = try JSONEncoder().encode(triggers)
            try SecurityHardeningHelpers.writePrivateFileAtomically(data, to: triggersFileURL)
            triggersQuarantinedOnLoad = false
        } catch {
            ApexLog.sync.error("Failed to save triggers.json: \(ApexLog.sanitize(error.localizedDescription), privacy: .public)")
        }
    }

    public func saveFolders() {
        do {
            let data = try JSONEncoder().encode(folderRecords)
            try SecurityHardeningHelpers.writePrivateFileAtomically(data, to: foldersFileURL)
            foldersQuarantinedOnLoad = false
        } catch {
            ApexLog.sync.error("Failed to save folders.json: \(ApexLog.sanitize(error.localizedDescription), privacy: .public)")
        }
    }
    
    public func saveAll() {
        saveSessions()
        saveSnippets()
        saveTriggers()
        saveFolders()
    }
    
    public func addSession(_ session: Session) {
        sessions.append(session)
        saveSessions()
    }
    
    public func updateSession(_ session: Session) {
        if let index = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[index] = session
            saveSessions()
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

    public static let remotePathDefaultsPrefix = "workspace.remotePath."

    public func deleteSession(
        id: UUID,
        tunnelManager: SSHTunnelManager? = nil,
        secretDeleter: ((String) -> Void)? = nil,
        defaults: UserDefaults = .standard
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
                    if let customDeleter = secretDeleter {
                        customDeleter(ref)
                    } else {
                        Task.detached(priority: .utility) {
                            try? await KeychainStore.shared.deleteAsync(key: ref)
                        }
                    }
                }
            }
        }

        // Stop and delete any SSH tunnels associated with the deleted session
        let manager = tunnelManager ?? SSHTunnelManager.shared
        for tunnel in manager.tunnels(for: id) {
            manager.deleteTunnel(id: tunnel.id)
        }

        // Clean up persisted SFTP remote path preference for the deleted session
        defaults.removeObject(forKey: "\(Self.remotePathDefaultsPrefix)\(id.uuidString)")

        saveSessions()
    }

    /// Removes orphaned `workspace.remotePath.<UUID>` keys from `UserDefaults` whose session no longer exists.
    @discardableResult
    public func pruneStaleRemotePathDefaults(in defaults: UserDefaults = .standard) -> Int {
        guard !sessionsQuarantinedOnLoad else { return 0 }
        let activeIDs = Set(sessions.map(\.id))
        var removed = 0
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(Self.remotePathDefaultsPrefix) {
            let suffix = String(key.dropFirst(Self.remotePathDefaultsPrefix.count))
            if let uuid = UUID(uuidString: suffix), !activeIDs.contains(uuid) {
                defaults.removeObject(forKey: key)
                removed += 1
            }
        }
        return removed
    }
    
    // MARK: - Snippet Management
    
    public func addSnippet(_ snippet: Snippet) {
        snippets.append(snippet)
        saveSnippets()
    }
    
    public func updateSnippet(_ snippet: Snippet) {
        if let index = snippets.firstIndex(where: { $0.id == snippet.id }) {
            snippets[index] = snippet
            saveSnippets()
        }
    }
    
    public func deleteSnippet(id: UUID) {
        snippets.removeAll(where: { $0.id == id })
        saveSnippets()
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
        saveSessions()
        return imported.count
    }
    
    public func replaceAllSessions(_ newSessions: [Session]) {
        self.sessions = Self.sanitizeJumpServerReferences(in: newSessions)
        saveSessions()
    }
    
    public func replaceAllSnippets(_ newSnippets: [Snippet]) {
        self.snippets = newSnippets
        saveSnippets()
    }
    
    public func replaceAllTriggers(_ newTriggers: [Trigger]) {
        self.triggers = newTriggers
        saveTriggers()
    }

    // MARK: - Folder Management

    private static func normalizedSessionFolder(_ session: Session) -> String {
        let trimmed = SessionFolder.normalizedName(session.folder ?? "")
        return trimmed.isEmpty ? L10n.generalFolder : trimmed
    }

    private static func deduplicatedFolders(_ records: [SessionFolder]) -> [SessionFolder] {
        var result: [SessionFolder] = []
        var seen: [String] = []
        for record in records {
            let cleanName = SessionFolder.normalizedName(record.name)
            guard !cleanName.isEmpty else { continue }
            if let idx = seen.firstIndex(where: { $0.caseInsensitiveCompare(cleanName) == .orderedSame }) {
                if record.updatedAt > result[idx].updatedAt {
                    var updated = record
                    updated.name = cleanName
                    result[idx] = updated
                }
            } else {
                var cleanRecord = record
                cleanRecord.name = cleanName
                result.append(cleanRecord)
                seen.append(cleanName)
            }
        }
        return result.sorted {
            if $0.sortOrder != $1.sortOrder { return $0.sortOrder < $1.sortOrder }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private func syncFoldersArray() {
        let sorted = folderRecords.sorted {
            if $0.sortOrder != $1.sortOrder { return $0.sortOrder < $1.sortOrder }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        folderRecords = sorted
        folders = sorted.map(\.name)
    }

    /// Returns persisted folder style/order metadata matching `name` (case-insensitive).
    public func folderMetadata(for name: String) -> SessionFolder? {
        let clean = SessionFolder.normalizedName(name)
        guard !clean.isEmpty else { return nil }
        return folderRecords.first { $0.name.caseInsensitiveCompare(clean) == .orderedSame }
    }

    /// Returns every known folder name across persisted `folderRecords`, `folders`, and `sessions`.
    public func allKnownFolderNames() -> [String] {
        var names: [String] = []
        func appendUnique(_ raw: String) {
            let clean = SessionFolder.normalizedName(raw)
            guard !clean.isEmpty else { return }
            if !names.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) {
                names.append(clean)
            }
        }
        for record in folderRecords {
            appendUnique(record.name)
        }
        for extra in folders {
            appendUnique(extra)
        }
        for s in sessions {
            appendUnique(Self.normalizedSessionFolder(s))
        }
        return names
    }

    @discardableResult
    public func createFolder(name rawName: String, icon: String? = nil, colorHex: String? = nil) -> FolderMutationResult {
        let clean = SessionFolder.normalizedName(rawName)
        guard !clean.isEmpty else { return .invalidName }
        if SessionFolder.isProtectedDefaultFolder(clean) {
            return .protectedFolder
        }
        if let existing = allKnownFolderNames().first(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) {
            return .alreadyExists(existing)
        }
        let nextOrder = (folderRecords.map(\.sortOrder).max() ?? -1) + 1
        let record = SessionFolder(
            name: clean,
            icon: icon,
            colorHex: colorHex,
            sortOrder: nextOrder,
            updatedAt: Date()
        )
        folderRecords.append(record)
        syncFoldersArray()
        saveFolders()
        return .created(record)
    }

    @discardableResult
    public func updateFolderStyle(name rawName: String, icon: String?, colorHex: String?) -> Bool {
        let clean = SessionFolder.normalizedName(rawName)
        guard !clean.isEmpty else { return false }
        let now = Date()
        if let idx = folderRecords.firstIndex(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
            folderRecords[idx].icon = icon
            folderRecords[idx].colorHex = colorHex
            folderRecords[idx].updatedAt = now
        } else {
            guard allKnownFolderNames().contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) else {
                return false
            }
            let nextOrder = (folderRecords.map(\.sortOrder).max() ?? -1) + 1
            folderRecords.append(SessionFolder(name: clean, icon: icon, colorHex: colorHex, sortOrder: nextOrder, updatedAt: now))
        }
        syncFoldersArray()
        saveFolders()
        return true
    }

    /// Returns the colliding canonical folder name if renaming `oldName` to `newName` would merge two distinct groups.
    public func renameFolderWouldMerge(from oldName: String, to newName: String) -> String? {
        let cleanOld = SessionFolder.normalizedName(oldName)
        let cleanNew = SessionFolder.normalizedName(newName)
        guard !cleanOld.isEmpty, !cleanNew.isEmpty else { return nil }
        guard cleanOld.caseInsensitiveCompare(cleanNew) != .orderedSame else { return nil }
        if SessionFolder.isProtectedDefaultFolder(cleanNew) {
            return L10n.generalFolder
        }
        return allKnownFolderNames().first { $0.caseInsensitiveCompare(cleanNew) == .orderedSame }
    }

    @discardableResult
    public func renameFolder(from rawOldName: String, to rawNewName: String, allowMerge: Bool = false) -> FolderMutationResult {
        let cleanOld = SessionFolder.normalizedName(rawOldName)
        let cleanNew = SessionFolder.normalizedName(rawNewName)
        guard !cleanOld.isEmpty, !cleanNew.isEmpty else { return .invalidName }
        if SessionFolder.isProtectedDefaultFolder(cleanOld) {
            return .protectedFolder
        }

        let known = allKnownFolderNames()
        guard let matchedOld = known.first(where: { $0.caseInsensitiveCompare(cleanOld) == .orderedSame }) else {
            return .notFound
        }

        let collidingTarget: String?
        if SessionFolder.isProtectedDefaultFolder(cleanNew) {
            collidingTarget = L10n.generalFolder
        } else {
            collidingTarget = known.first {
                $0.caseInsensitiveCompare(cleanNew) == .orderedSame &&
                $0.caseInsensitiveCompare(matchedOld) != .orderedSame
            }
        }
        if let target = collidingTarget, !allowMerge {
            return .alreadyExists(target)
        }

        let finalTarget = collidingTarget ?? cleanNew
        let now = Date()
        var updatedCount = 0
        for idx in sessions.indices where Self.normalizedSessionFolder(sessions[idx]).caseInsensitiveCompare(matchedOld) == .orderedSame {
            sessions[idx].folder = finalTarget
            sessions[idx].updatedAt = now
            updatedCount += 1
        }
        for idx in triggers.indices {
            if let gf = triggers[idx].groupFilter,
               SessionFolder.normalizedName(gf).caseInsensitiveCompare(matchedOld) == .orderedSame {
                triggers[idx].groupFilter = finalTarget
            }
        }

        if let collidingTarget {
            folderRecords.removeAll { $0.name.caseInsensitiveCompare(matchedOld) == .orderedSame }
            if folderMetadata(for: collidingTarget) == nil && !SessionFolder.isProtectedDefaultFolder(collidingTarget) {
                let nextOrder = (folderRecords.map(\.sortOrder).max() ?? -1) + 1
                folderRecords.append(SessionFolder(name: collidingTarget, sortOrder: nextOrder, updatedAt: now))
            }
            syncFoldersArray()
            saveSessions()
            saveTriggers()
            saveFolders()
            return .renamed(from: matchedOld, to: collidingTarget, updatedSessionCount: updatedCount, merged: true)
        }

        if let idx = folderRecords.firstIndex(where: { $0.name.caseInsensitiveCompare(matchedOld) == .orderedSame }) {
            folderRecords[idx].name = finalTarget
            folderRecords[idx].updatedAt = now
        } else {
            let nextOrder = (folderRecords.map(\.sortOrder).max() ?? -1) + 1
            folderRecords.append(SessionFolder(name: finalTarget, sortOrder: nextOrder, updatedAt: now))
        }
        syncFoldersArray()
        saveSessions()
        saveTriggers()
        saveFolders()
        return .renamed(from: matchedOld, to: finalTarget, updatedSessionCount: updatedCount, merged: false)
    }

    @discardableResult
    public func mergeFolder(from rawSourceName: String, into rawTargetName: String) -> FolderMutationResult {
        let cleanSource = SessionFolder.normalizedName(rawSourceName)
        let cleanTarget = SessionFolder.normalizedName(rawTargetName)
        guard !cleanSource.isEmpty, !cleanTarget.isEmpty else { return .invalidName }
        if SessionFolder.isProtectedDefaultFolder(cleanSource) {
            return .protectedFolder
        }
        guard cleanSource.caseInsensitiveCompare(cleanTarget) != .orderedSame else {
            return .invalidName
        }

        let known = allKnownFolderNames()
        guard let source = known.first(where: { $0.caseInsensitiveCompare(cleanSource) == .orderedSame }) else {
            return .notFound
        }
        let target = SessionFolder.isProtectedDefaultFolder(cleanTarget)
            ? L10n.generalFolder
            : (known.first(where: { $0.caseInsensitiveCompare(cleanTarget) == .orderedSame }) ?? cleanTarget)

        let now = Date()
        var movedCount = 0
        for idx in sessions.indices where Self.normalizedSessionFolder(sessions[idx]).caseInsensitiveCompare(source) == .orderedSame {
            sessions[idx].folder = target
            sessions[idx].updatedAt = now
            movedCount += 1
        }
        for idx in triggers.indices {
            if let gf = triggers[idx].groupFilter,
               SessionFolder.normalizedName(gf).caseInsensitiveCompare(source) == .orderedSame {
                triggers[idx].groupFilter = target
            }
        }
        folderRecords.removeAll { $0.name.caseInsensitiveCompare(source) == .orderedSame }
        if !SessionFolder.isProtectedDefaultFolder(target), folderMetadata(for: target) == nil {
            let nextOrder = (folderRecords.map(\.sortOrder).max() ?? -1) + 1
            folderRecords.append(SessionFolder(name: target, sortOrder: nextOrder, updatedAt: now))
        }
        syncFoldersArray()
        saveSessions()
        saveTriggers()
        saveFolders()
        return .merged(from: source, into: target, movedSessionCount: movedCount)
    }

    @discardableResult
    public func deleteFolder(
        named rawName: String,
        mode: FolderDeleteMode = .moveSessionsToDefault,
        tunnelManager: SSHTunnelManager? = nil,
        secretDeleter: ((String) -> Void)? = nil
    ) -> FolderMutationResult {
        let clean = SessionFolder.normalizedName(rawName)
        guard !clean.isEmpty else { return .invalidName }
        if SessionFolder.isProtectedDefaultFolder(clean) {
            return .protectedFolder
        }

        let known = allKnownFolderNames()
        guard let matched = known.first(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) else {
            return .notFound
        }

        let memberIDs = sessions
            .filter { Self.normalizedSessionFolder($0).caseInsensitiveCompare(matched) == .orderedSame }
            .map(\.id)

        switch mode {
        case .moveSessionsToDefault:
            let now = Date()
            for idx in sessions.indices where memberIDs.contains(sessions[idx].id) {
                sessions[idx].folder = L10n.generalFolder
                sessions[idx].updatedAt = now
            }
        case .deleteSessions:
            for id in memberIDs {
                deleteSession(id: id, tunnelManager: tunnelManager, secretDeleter: secretDeleter)
            }
        }

        folderRecords.removeAll { $0.name.caseInsensitiveCompare(matched) == .orderedSame }
        syncFoldersArray()
        saveSessions()
        saveFolders()
        return .deleted(name: matched, affectedSessionCount: memberIDs.count, mode: mode)
    }

    @discardableResult
    public func moveSession(id: UUID, toFolder rawFolder: String) -> Bool {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return false }
        let clean = SessionFolder.normalizedName(rawFolder)
        let target = clean.isEmpty ? L10n.generalFolder : (allKnownFolderNames().first { $0.caseInsensitiveCompare(clean) == .orderedSame } ?? clean)
        sessions[idx].folder = target
        sessions[idx].updatedAt = Date()
        if !SessionFolder.isProtectedDefaultFolder(target), folderMetadata(for: target) == nil {
            let nextOrder = (folderRecords.map(\.sortOrder).max() ?? -1) + 1
            folderRecords.append(SessionFolder(name: target, sortOrder: nextOrder, updatedAt: Date()))
        }
        syncFoldersArray()
        saveSessions()
        saveFolders()
        return true
    }

    public func reorderFolders(_ orderedNames: [String]) {
        let now = Date()
        var nextRecords: [SessionFolder] = []
        var seen: [String] = []

        func appendOrdered(_ raw: String) {
            let clean = SessionFolder.normalizedName(raw)
            guard !clean.isEmpty else { return }
            guard !seen.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) else { return }
            seen.append(clean)
            let order = nextRecords.count
            if var existing = folderMetadata(for: clean) {
                existing.sortOrder = order
                existing.updatedAt = now
                nextRecords.append(existing)
            } else {
                nextRecords.append(SessionFolder(name: clean, sortOrder: order, updatedAt: now))
            }
        }

        for name in orderedNames {
            appendOrdered(name)
        }
        for existing in folderRecords {
            if !seen.contains(where: { $0.caseInsensitiveCompare(existing.name) == .orderedSame }) {
                appendOrdered(existing.name)
            }
        }

        folderRecords = nextRecords
        syncFoldersArray()
        saveFolders()
    }

    @discardableResult
    public func pruneEmptyFolders() -> Int {
        let populated = Set(sessions.map { Self.normalizedSessionFolder($0).lowercased() })
        let before = folderRecords.count
        folderRecords.removeAll { record in
            !SessionFolder.isProtectedDefaultFolder(record.name) &&
            !populated.contains(record.name.lowercased())
        }
        let removed = before - folderRecords.count
        if removed > 0 {
            syncFoldersArray()
            saveFolders()
        }
        return removed
    }

    public func replaceAllFolderRecords(_ records: [SessionFolder]) {
        self.folderRecords = Self.deduplicatedFolders(records)
        syncFoldersArray()
        saveFolders()
    }

    // MARK: - Trigger Management

    public func addTrigger(_ trigger: Trigger) {
        if let index = triggers.firstIndex(where: { $0.id == trigger.id }) {
            triggers[index] = trigger
        } else {
            triggers.append(trigger)
        }
        saveTriggers()
    }

    public func updateTrigger(_ trigger: Trigger) {
        if let index = triggers.firstIndex(where: { $0.id == trigger.id }) {
            triggers[index] = trigger
            saveTriggers()
        }
    }

    public func deleteTrigger(id: UUID) {
        triggers.removeAll(where: { $0.id == id })
        saveTriggers()
    }

    public func toggleTrigger(id: UUID) {
        guard let index = triggers.firstIndex(where: { $0.id == id }) else { return }
        triggers[index].isEnabled.toggle()
        saveTriggers()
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
            saveTriggers()
        }
        return added
    }

    // MARK: - Session Pin & Connection State

    public func togglePin(sessionID: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[index].isPinned.toggle()
        sessions[index].updatedAt = Date()
        saveSessions()
    }

    public func markConnected(sessionID: UUID, at date: Date = Date()) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[index].lastConnectedAt = date
        saveSessions()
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
        saveTriggers()
    }
}
